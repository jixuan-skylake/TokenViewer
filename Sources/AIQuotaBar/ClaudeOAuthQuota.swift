import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - Claude 订阅额度 · 可选的后台主动刷新（v1.1.1）
//
// ## 为什么需要它
// 被动通道（`LocalQuota.claudeCard`）只能等 Claude Code 终端重绘状态栏时才拿到 `rate_limits`；
// 用户停手时读数不会前进，跨过重置点后也拿不到新周期的数值。本文件提供一条**默认关闭、由用户在
// 设置里手动勾选**的主动通道：复用 Claude Code 已存放在本机的登录凭据，定期向 Claude 官方用量端点
// 查询一次 5 小时会话与 7 天周额度。
//
// ## 开源参考与取舍（按 AGENTS.md 要求记录）
// - 参考：Pulse（https://github.com/qunqin24/Pulse，Apache-2.0）提交
//   `ecf6d475a7e32872a9a606aed527da01e4510a31` 的 `Sources/Pulse/Providers/ClaudeCodeUsageService.swift`。
//   实际数据路径：先读登录钥匙串 `Claude Code-credentials`（它用 `/usr/bin/security find-generic-password -w`
//   子进程），失败退到 `~/.claude/.credentials.json`；取 `claudeAiOauth.accessToken`，`expiresAt`（毫秒）过期即放弃；
//   `GET https://api.anthropic.com/api/oauth/usage`，请求头 `anthropic-beta: oauth-2025-04-20`；
//   解析顶层 `five_hour` / `seven_day` 的 `utilization`（0–100 已用百分比）与 `resets_at`（ISO-8601）。
//   429 时它只标记"受限"，没有节流缓存；钥匙串读超时后暂停 30 分钟。
// - 取舍：**独立实现**，不复制 Pulse 代码。沿用同一端点、请求头与凭据查找顺序这些"事实"，
//   改动点：①钥匙串用原生 `SecItemCopyMatching`（零子进程），拒绝/出错后做 30 分钟内存退避，后台刷新期间不再弹窗；用户主动开启开关或点「一键检测并接入」时
//   先重置退避、立即可重试（R1）；
//   ②支持 `CLAUDE_CONFIG_DIR` 的服务名后缀（对标 Claude Code 2.x 与 claude-hud 旧版实现：规范化路径的
//   SHA-256 前 8 位十六进制）；③凭据文件按 `O_NOFOLLOW` 只读打开并校验属主/类型/大小；④5 分钟节流、
//   429 指数退避与 `lastGood` 兜底；⑤非官方 `ANTHROPIC_BASE_URL` 直接跳过；⑥拒绝 HTTP 重定向，防止
//   `Authorization` 头被带到别的源。
// - 边界：该端点不是公开文档接口，可能无预告变更——因此被动通道保留不删，主动通道失败时自动回落。
//
// ## 隐私与安全铁律
// - 访问令牌只作为 `resolve()` 内的局部变量写进本次请求的 `Authorization: Bearer …` 头，函数返回即释放；
//   绝不存进任何结构体/actor 属性、磁盘文件、UserDefaults、日志、诊断输出或错误描述。
// - actor 里只缓存解析后的百分比与重置时刻（`ClaudeOAuthQuota.Window`），不含任何凭据。
// - 自测全部通过依赖注入的凭据加载器、传输闭包与可控时钟完成，不触碰真实钥匙串、真实 `~/.claude` 与网络。

enum ClaudeOAuthQuota {
    /// 用户偏好键：默认 false，只有用户在「额度来源」里勾选后才启用。
    static let enabledKey = "claudeOAuthQuotaEnabled"
    /// 卡片来源标签（内部稳定标识）；界面上由 `QuotaDisplay.source` 映射为 `source.claudeActive` 双语词条。
    static let sourceLabel = "本机 · 自动刷新"
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// 常规后台刷新的缓存期：成功后 300 秒内不再联网。
    static let cacheTTL: TimeInterval = 300
    /// 用户刚打开开关或点「一键检测并接入」时允许的最小刷新间隔；也是任意两次联网之间的硬下限。
    static let forcedTTL: TimeInterval = 30
    /// 网络错误、5xx、非 200 应答或凭据不可用时的退避。
    static let errorBackoff: TimeInterval = 30
    /// 429 且没有 `Retry-After` 时的指数退避台阶（第 4 次起封顶 300 秒）。
    static let rateLimitSteps: [TimeInterval] = [60, 120, 240, 300]
    /// `Retry-After` 的采纳范围：至少 30 秒（防止 0 秒导致连续请求），至多 1 小时（防止异常值永久停用）。
    static let retryAfterRange: ClosedRange<TimeInterval> = 30...3600
    /// 钥匙串被拒绝或出错后的内存退避：30 分钟内后台刷新绝不再次访问钥匙串。
    /// R1（Gemini 4 Carbon 终审）：原 60 秒短于 5 分钟自动刷新周期，等于每轮刷新都可能再弹一次系统确认框；
    /// 改为 1800 秒后，只有用户主动操作（`resetKeychainBackoff()`）才会提前重试。
    static let keychainBackoff: TimeInterval = 1800
    /// 应答体与凭据数据的体积上限。
    static let maxBytes = 64 * 1024
    private static let clockSkew: TimeInterval = 60

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: enabledKey) }

    // MARK: 自定义端点保护

    /// 用户若通过 `ANTHROPIC_BASE_URL` / `ANTHROPIC_API_BASE_URL` 把 Claude Code 指向第三方网关，
    /// 本机凭据未必属于 Anthropic 官方账号，此时不向官方用量端点发请求。空值视为未设置；
    /// 无法解析的值按"非官方"处理（保守跳过）。
    static func officialEndpointAllowed(environment: [String: String]) -> Bool {
        for name in ["ANTHROPIC_BASE_URL", "ANTHROPIC_API_BASE_URL"] {
            let raw = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !raw.isEmpty else { continue }
            guard let parts = URLComponents(string: raw),
                  parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "api.anthropic.com",
                  parts.port == nil || parts.port == 443 else { return false }
        }
        return true
    }

    // MARK: 凭据位置

    /// Claude Code 的配置目录：`CLAUDE_CONFIG_DIR` 非空时取其规范化路径（展开 `~`、去掉 `.`/`..` 与末尾斜杠，
    /// 不解析符号链接，与 Node `path.resolve` 一致），否则为 `~/.claude`。
    static func configDirectory(environment: [String: String], home: URL) -> URL {
        let defaultDirectory = home.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL
        guard let raw = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return defaultDirectory }
        let expanded = raw == "~" ? home.path : (raw.hasPrefix("~/") ? home.path + raw.dropFirst(1) : raw)
        let absolute = expanded.hasPrefix("/") ? expanded : home.path + "/" + expanded
        return URL(fileURLWithPath: absolute, isDirectory: true).standardizedFileURL
    }

    /// 钥匙串服务名候选（按顺序尝试）：默认目录只用 `Claude Code-credentials`；自定义目录先试
    /// `Claude Code-credentials-<SHA-256(规范化路径) 前 8 位十六进制>`，再回退默认名。
    static func keychainServices(environment: [String: String], home: URL) -> [String] {
        let base = "Claude Code-credentials"
        let normalized = trimmedPath(configDirectory(environment: environment, home: home))
        guard normalized != trimmedPath(home.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL) else {
            return [base]
        }
        let digest = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
        return ["\(base)-\(digest.prefix(8))", base]
    }

    private static func trimmedPath(_ url: URL) -> String {
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    // MARK: 凭据解析

    /// 从 Claude Code 凭据 JSON 中取出可用的访问令牌；返回值只能当作局部变量使用。
    /// 拒绝：体积超限、缺 `claudeAiOauth.accessToken`、令牌为空或含空白/控制字符、
    /// `expiresAt`（Unix 毫秒）已到期或格式不对、`subscriptionType == "api"`（API 计费账号没有订阅额度）。
    static func accessToken(fromCredentialData data: Data, nowMs: Double) -> String? {
        guard data.count <= maxBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty,
              token.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F &&
                  !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        if let type = oauth["subscriptionType"] as? String, type.lowercased() == "api" { return nil }
        if let raw = oauth["expiresAt"], !(raw is NSNull) {
            guard let expiresAt = (raw as? NSNumber)?.doubleValue, expiresAt.isFinite, expiresAt > nowMs else { return nil }
        }
        return token
    }

    // MARK: 应答解析

    /// 解析后的单个额度窗口：只含展示所需的百分比与时刻，不含任何凭据。
    struct Window: Equatable {
        let label: String
        let remaining: Double
        let resetsAt: Date
    }

    /// 解析用量端点应答。`five_hour` → `Current session`（重置点需在 `now` 之后且不超过 5 小时 + 60 秒），
    /// `seven_day` → `All models`（不超过 7 天 + 60 秒）。剩余 = `clamp(100 - utilization, 0, 100)`。
    /// 体积超限或不是 JSON 对象返回 nil；单个窗口不合格（缺字段、`resets_at` 为 null、已过期）只丢弃该窗口。
    static func windows(from data: Data, now: Date) -> [Window]? {
        guard data.count <= maxBytes, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let specs: [(key: String, metric: ClaudeStatusMetric, period: TimeInterval)] = [
            ("seven_day", .allModels, 604_800), ("five_hour", .currentSession, 18_000)
        ]
        return specs.compactMap { spec in
            guard let node = root[spec.key] as? [String: Any],
                  let utilization = (node["utilization"] as? NSNumber)?.doubleValue, utilization.isFinite,
                  let text = node["resets_at"] as? String, let reset = parseDate(text),
                  reset > now, reset.timeIntervalSince(now) <= spec.period + clockSkew else { return nil }
            return Window(label: spec.metric.label, remaining: max(0, min(100, 100 - utilization)), resetsAt: reset)
        }
    }

    /// ISO-8601 解析：先去掉任意位数的小数秒（服务端常给 6 位微秒，`ISO8601DateFormatter` 对其支持不稳定），
    /// 再按带时区的互联网时间格式解析。
    static func parseDate(_ text: String) -> Date? {
        let trimmed = text.replacingOccurrences(of: #"\.[0-9]+(?=(Z|z|[+-][0-9]{2}:?[0-9]{2})$)"#, with: "",
                                                options: .regularExpression)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: trimmed)
    }

    /// `Retry-After` 支持秒数与 HTTP 日期两种写法；结果夹在 `retryAfterRange` 内。无法解析返回 nil。
    static func retryAfter(_ value: String?, now: Date) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        let seconds: TimeInterval
        if let number = TimeInterval(value), number.isFinite {
            seconds = number
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            guard let date = formatter.date(from: value) else { return nil }
            seconds = date.timeIntervalSince(now)
        }
        return min(retryAfterRange.upperBound, max(retryAfterRange.lowerBound, seconds))
    }

    // MARK: 卡片

    /// 由缓存窗口生成卡片；已跨过重置点的窗口先剔除，全部过期时返回 nil（绝不把旧周期当新周期）。
    /// `reused == false`：本轮/缓存期内的确认读数（`.ok` + `confirmedAt`）；
    /// `reused == true`：退避或请求失败时沿用的上次成功值（`.warning` + `reusedAt`，界面显示"沿用 HH:mm"）。
    static func card(windows: [Window], fetchedAt: Date, now: Date, reused: Bool) -> QuotaCard? {
        let live = windows.filter { $0.resetsAt > now }
        guard !live.isEmpty else { return nil }
        let progress = live.map { window in
            QuotaProgress(label: window.label, percent: window.remaining,
                          valueText: "\(Formatters.percentCompact(window.remaining))%",
                          detail: "\(Formatters.date(window.resetsAt)) 重置 · \(Formatters.clock(fetchedAt)) 读取",
                          displayResetAt: window.resetsAt, displayReceivedAt: fetchedAt)
        }
        return QuotaCard(provider: ChromeTargetKind.claude.providerName, headline: sourceLabel,
                         details: ["读取于 \(Formatters.date(fetchedAt))", "使用 Claude Code 在本机的登录，后台定期刷新。"],
                         status: reused ? .warning : .ok, remainingUSD: nil, statusBarHint: nil, progress: progress,
                         confirmedAt: reused ? nil : fetchedAt, reusedAt: reused ? fetchedAt : nil,
                         note: reused ? "暂未刷新，显示 \(Formatters.clock(fetchedAt)) 的读数" : nil,
                         quotaSourceLabel: sourceLabel)
    }

    /// 生产请求：只带 Claude Code 自身使用的最小请求头。`token` 来自调用方局部变量，本函数不保留它。
    static func makeRequest(token: String) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-code/2.1", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    // MARK: 生产依赖

    /// 无痕会话：10 秒超时、不存 Cookie、不用 URL 缓存、不用凭据存储。
    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// 拒绝一切 HTTP 重定向：避免 `Authorization` 头被带到官方端点以外的源。
    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session = URLSession(configuration: sessionConfiguration(), delegate: NoRedirect(), delegateQueue: nil)

    /// 生产传输：流式读取并在超过 64 KB 时立即中止，防止异常大应答占用内存。
    static let productionTransport: ClaudeOAuthQuotaClient.Transport = { request in
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxBytes { throw URLError(.dataLengthExceedsMaximum) }
        }
        return (data, http)
    }

    /// 钥匙串查询结果。只区分"找到 / 不存在 / 其它失败"，失败原因不带入任何界面文字。
    enum KeychainResult {
        case found(Data)
        case notFound
        case failed(OSStatus)
    }

    /// 原生只读查询：限定通用密码类、服务名、只取一条数据。用户拒绝（`errSecAuthFailed` /
    /// `errSecUserCanceled` / `errSecInteractionNotAllowed`）与其它错误统一归为 `.failed`，由调用方退避。
    static func readKeychain(service: String) -> KeychainResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, data.count <= maxBytes else { return .failed(errSecDecode) }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
    }

    /// 凭据文件回退：`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` 只读打开（拒绝符号链接），
    /// 要求属主为当前用户、普通文件、大小 1…64 KB。
    static func readCredentialFile(_ url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & 0o170000 == 0o100000, info.st_uid == getuid(),
              info.st_size > 0, info.st_size <= maxBytes,
              let data = try? handle.read(upToCount: maxBytes + 1), data.count <= maxBytes else { return nil }
        return data
    }
}

// MARK: - 凭据来源（钥匙串优先 + 文件回退 + 30 分钟失败退避，用户主动操作可重置）

/// 只保存"钥匙串暂停到何时"这一个时间戳，不保存任何凭据。用锁保护，可被多个刷新任务共享。
final class ClaudeCredentialSource: @unchecked Sendable {
    typealias KeychainReader = (String) -> ClaudeOAuthQuota.KeychainResult
    typealias FileReader = (URL) -> Data?

    private let environment: () -> [String: String]
    private let home: URL
    private let keychain: KeychainReader
    private let file: FileReader
    private let lock = NSLock()
    private var keychainPausedUntil: Date?

    init(environment: @escaping () -> [String: String] = { ProcessInfo.processInfo.environment },
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         keychain: @escaping KeychainReader = ClaudeOAuthQuota.readKeychain(service:),
         file: @escaping FileReader = ClaudeOAuthQuota.readCredentialFile(_:)) {
        self.environment = environment
        self.home = home
        self.keychain = keychain
        self.file = file
    }

    /// 返回本次可用的访问令牌（调用方只能当局部变量用）。
    /// - 钥匙串找到数据：以它为准（过期 / `api` 类型即返回 nil，不再混用文件里的另一份凭据）。
    /// - 所有候选服务名都 `errSecItemNotFound`：安静回退凭据文件，不记退避。
    /// - 被拒绝或其它错误：记录 30 分钟退避并回退凭据文件；退避期内完全不访问钥匙串。
    func accessToken(now: Date) -> String? {
        let variables = environment()
        let nowMs = now.timeIntervalSince1970 * 1000
        let paused = lock.withLock { keychainPausedUntil.map { now < $0 } ?? false }
        if !paused {
            search: for service in ClaudeOAuthQuota.keychainServices(environment: variables, home: home) {
                switch keychain(service) {
                case let .found(data):
                    return ClaudeOAuthQuota.accessToken(fromCredentialData: data, nowMs: nowMs)
                case .notFound:
                    continue search
                case .failed:
                    lock.withLock { keychainPausedUntil = now.addingTimeInterval(ClaudeOAuthQuota.keychainBackoff) }
                    break search
                }
            }
        }
        let path = ClaudeOAuthQuota.configDirectory(environment: variables, home: home).appendingPathComponent(".credentials.json")
        return file(path).flatMap { ClaudeOAuthQuota.accessToken(fromCredentialData: $0, nowMs: nowMs) }
    }

    /// 用户主动操作（勾选开启 / 一键检测并接入）时调用：清除钥匙串暂停，下一次读取立即可以再问一次系统。
    /// 后台自动刷新从不调用它，因此拒绝后的 30 分钟内后台不会再弹窗。
    func resetKeychainBackoff() {
        lock.withLock { keychainPausedUntil = nil }
    }
}

// MARK: - 串行化的刷新状态机

/// 用 actor 串行化：5 分钟节流缓存、429 指数退避、错误退避与 `lastGood` 兜底。
/// 状态里只有解析后的窗口与时间戳，令牌永不进入 actor 存储。
actor ClaudeOAuthQuotaClient {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    struct Dependencies {
        var isEnabled: @Sendable () -> Bool
        var environment: @Sendable () -> [String: String]
        /// 凭据加载器：返回本次令牌或 nil。只在开关开启、端点为官方、且确实需要联网时才被调用。
        var accessToken: @Sendable (Date) -> String?
        var transport: Transport
        var now: @Sendable () -> Date
        /// 清除凭据来源的钥匙串暂停（生产里转给 `ClaudeCredentialSource.resetKeychainBackoff()`）。
        var resetKeychainBackoff: @Sendable () -> Void

        static let production: Dependencies = {
            let credentials = ClaudeCredentialSource()
            return Dependencies(isEnabled: { ClaudeOAuthQuota.isEnabled() },
                                environment: { ProcessInfo.processInfo.environment },
                                accessToken: { credentials.accessToken(now: $0) },
                                transport: ClaudeOAuthQuota.productionTransport,
                                now: { Date() },
                                resetKeychainBackoff: { credentials.resetKeychainBackoff() })
        }()
    }

    static let shared = ClaudeOAuthQuotaClient(dependencies: .production)

    private let dependencies: Dependencies
    private var lastGood: (windows: [ClaudeOAuthQuota.Window], fetchedAt: Date)?
    private var lastRequestAt: Date?
    /// 429、网络错误、5xx、坏应答的退避：用户主动操作也不能清除，防止反复点击绕过服务端限流。
    private var backoffUntil: Date?
    /// 凭据不可用（钥匙串拒绝、凭据过期、文件缺失）后的 30 秒重试间隔；与上面的网络退避分开，
    /// 这样 `resetKeychainBackoff()` 只放开凭据这一道闸。
    private var credentialRetryAt: Date?
    private var rateLimitStreak = 0
    private var inFlight: Task<QuotaCard?, Never>?

    init(dependencies: Dependencies) { self.dependencies = dependencies }

    /// 取主动通道卡片。开关关闭时清空缓存并返回 nil，且**不读凭据、不联网**。
    /// `force == true`（刚打开开关 / 一键检测）把缓存期缩到 30 秒；退避期一律遵守。
    /// 并发调用共享同一个进行中的请求，避免 actor 重入时重复联网。
    func card(force: Bool = false) async -> QuotaCard? {
        guard dependencies.isEnabled() else {
            clearCache()
            return nil
        }
        if let inFlight { return await inFlight.value }
        let task = Task { await self.resolve(force: force) }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }

    /// 关闭开关时调用：清掉内存中的读数缓存。退避与"上次联网时刻"保留，防止反复开关绕过节流。
    func clearCache() {
        lastGood = nil
    }

    /// 用户主动开启开关或点「一键检测并接入」时调用（R1）：清除钥匙串 30 分钟暂停与凭据 30 秒重试间隔，
    /// 让这次主动操作立即可以重新读取凭据。429 / 网络退避与"两次联网至少间隔 30 秒"的下限保持不变。
    func resetKeychainBackoff() {
        credentialRetryAt = nil
        dependencies.resetKeychainBackoff()
    }

    private func resolve(force: Bool) async -> QuotaCard? {
        let now = dependencies.now()
        guard ClaudeOAuthQuota.officialEndpointAllowed(environment: dependencies.environment()) else { return nil }
        let ttl = force ? ClaudeOAuthQuota.forcedTTL : ClaudeOAuthQuota.cacheTTL
        if let good = lastGood, now.timeIntervalSince(good.fetchedAt) < ttl,
           let card = ClaudeOAuthQuota.card(windows: good.windows, fetchedAt: good.fetchedAt, now: now, reused: false) {
            return card
        }
        if let until = backoffUntil, now < until { return reused(now: now) }
        if let last = lastRequestAt, now.timeIntervalSince(last) < ClaudeOAuthQuota.forcedTTL { return reused(now: now) }
        if let retry = credentialRetryAt, now < retry { return reused(now: now) }
        // 令牌只活在这个局部常量里：拼进本次请求后随函数返回一起释放。
        guard let token = dependencies.accessToken(now) else {
            credentialRetryAt = now.addingTimeInterval(ClaudeOAuthQuota.errorBackoff)
            return reused(now: now)
        }
        credentialRetryAt = nil
        lastRequestAt = now
        let outcome: (data: Data, response: HTTPURLResponse)?
        do { outcome = try await dependencies.transport(ClaudeOAuthQuota.makeRequest(token: token)) } catch { outcome = nil }
        let after = dependencies.now()
        guard let outcome else {
            backoffUntil = after.addingTimeInterval(ClaudeOAuthQuota.errorBackoff)
            return reused(now: after)
        }
        switch outcome.response.statusCode {
        case 200:
            guard let windows = ClaudeOAuthQuota.windows(from: outcome.data, now: after), !windows.isEmpty else {
                backoffUntil = after.addingTimeInterval(ClaudeOAuthQuota.errorBackoff)
                return reused(now: after)
            }
            lastGood = (windows, after)
            rateLimitStreak = 0
            backoffUntil = nil
            return ClaudeOAuthQuota.card(windows: windows, fetchedAt: after, now: after, reused: false)
        case 429:
            let steps = ClaudeOAuthQuota.rateLimitSteps
            let delay = ClaudeOAuthQuota.retryAfter(outcome.response.value(forHTTPHeaderField: "Retry-After"), now: after)
                ?? steps[min(rateLimitStreak, steps.count - 1)]
            rateLimitStreak += 1
            backoffUntil = after.addingTimeInterval(delay)
            return reused(now: after)
        default:
            backoffUntil = after.addingTimeInterval(ClaudeOAuthQuota.errorBackoff)
            return reused(now: after)
        }
    }

    /// 退避或失败期间的兜底：上次成功值里仍未跨过重置点的窗口降级为 `.warning` 沿用，绝不闪回 `—`。
    private func reused(now: Date) -> QuotaCard? {
        guard let good = lastGood else { return nil }
        return ClaudeOAuthQuota.card(windows: good.windows, fetchedAt: good.fetchedAt, now: now, reused: true)
    }
}
