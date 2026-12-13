import AppKit
import Darwin
import Security

/// Source selection controls subscription quotas, not local token statistics.
enum QuotaReadMode: String, CaseIterable {
    case localOnly, managedLogin, localFirst
    static let key = "quotaReadMode"
    static func load() -> Self {
        let saved = UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .localOnly
        if #available(macOS 14.0, *) { return saved }
        return saved == .managedLogin ? .localOnly : saved
    }
    var title: String {
        switch self {
        case .localFirst: return "本机优先 · Chrome 备用"
        case .managedLogin: return "本机优先 · 登录后自动刷新"
        case .localOnly: return "只读本机"
        }
    }
}

/// This projection is the only payload consumed from the approved HUD tap
/// and the one-shot App Server helper. Receipt time is not server freshness.
struct LocalQuotaEnvelope: Decodable {
    struct Window: Decodable, Equatable {
        let status: String
        let usedPercent: Double?
        let remainingPercent: Double?
        let resetsAt: Int?

        func value(now: Int, maximumAhead: Int) -> (remaining: Double, reset: Int)? {
            guard status == "available", let usedPercent, let remainingPercent, let resetsAt,
                  (0...100).contains(usedPercent), (0...100).contains(remainingPercent),
                  abs(usedPercent + remainingPercent - 100) < 0.00001,
                  resetsAt > now, resetsAt - now <= maximumAhead else { return nil }
            return (remainingPercent, resetsAt)
        }
    }
    let schemaVersion: Int
    let source: String
    let receivedAt: Int
    let freshness: String
    let accountBinding: String
    let windows: [String: Window]
    let codexCreditsBalance: String?

    /// 基础合法性（不含年龄上限）：版本、来源、新鲜度声明与账号绑定声明逐字匹配，
    /// 接收时间为正且不晚于 `now + 5`（允许 5 秒时钟抖动，拒绝来自"未来"的伪造/错钟快照）。
    /// v1.1.1 起 Claude 被动通道只用本方法，年龄由各窗口自己的重置周期约束（见 `LocalQuota.claudeCard`）。
    func validReceipt(source: String, freshness: String, now: Int) -> Bool {
        schemaVersion == 1 && self.source == source && self.freshness == freshness &&
            accountBinding == "unverified" && receivedAt > 0 && receivedAt <= now + 5
    }

    /// 基础合法性 + 固定年龄上限。Codex App Server 是一次性查询回包，仍要求 90 秒内。
    func valid(source: String, freshness: String, now: Int, maxAge: Int) -> Bool {
        validReceipt(source: source, freshness: freshness, now: now) && receivedAt >= now - maxAge
    }
}

enum LocalQuota {
    static let codexLabel = "本机 App Server"
    static let claudeLabel = "本机 · 被动读数"
    private static let clockSkew = 60
    /// v1.1.1：45 分钟不再是"整卡死线"，只用来圈定"近期活跃"样本做跨账号冲突检测。
    /// 读数本身的保鲜期改由各窗口 `resetsAt` 决定（未跨过重置点即仍属当前周期）。
    private static let recentActivityWindow = 45 * 60
    /// 两个剩余百分比相差小于该值视为相等（JSON 浮点往返误差）。
    private static let percentEpsilon = 0.00001

    /// Only the requested provider can fall back, and a fallback replaces its
    /// card wholesale. Fields from two accounts or sources are never pooled.
    static func browserTargets(mode: QuotaReadMode, codex: QuotaCard?, claude: QuotaCard?,
                               metric: ClaudeStatusMetric, chromeEnabled: Bool) -> Set<ChromeTargetKind> {
        guard chromeEnabled && mode == .localFirst else { return [] }
        return missingTargets(codex: codex, claude: claude, metric: metric)
    }

    static func missingTargets(codex: QuotaCard?, claude: QuotaCard?, metric: ClaudeStatusMetric) -> Set<ChromeTargetKind> {
        var needed = Set<ChromeTargetKind>()
        if codex == nil { needed.insert(.codex) }
        // Fable is also needed for the detail picker, even before the user
        // selects it. The passive Claude Code receipt does not report it.
        let labels = Set(claude?.progress.map(\.label) ?? [])
        if !labels.contains(metric.label) || !labels.contains(ClaudeStatusMetric.fable.label) { needed.insert(.claude) }
        return needed
    }

    static func chooseCards(codex: QuotaCard?, claude: QuotaCard?, web: [QuotaCard],
                            targets: Set<ChromeTargetKind>, metric: ClaudeStatusMetric) -> [QuotaCard] {
        ChromeTargetKind.allCases.map { kind in
            let isCodex = kind == .codex
            let local = isCodex ? codex : claude
            let label = isCodex ? CodexStatusMetric.weekly.label : metric.label
            if targets.contains(kind), let browser = web.first(where: { $0.provider == kind.providerName }) {
                if browser.confirmedAt != nil && browser.progress.contains(where: { $0.label == label }) {
                    let localLabels = Set(local?.progress.map(\.label) ?? [])
                    let webLabels = Set(browser.progress.map(\.label))
                    // Replace the whole card, never combining two account
                    // views. Keep a usable local selection unless the web
                    // strictly adds coverage without dropping local metrics.
                    if !localLabels.contains(label) || localLabels.isStrictSubset(of: webLabels) { return browser }
                }
                if local == nil { return browser }
            }
            return local ?? QuotaCard(provider: kind.providerName,
                                      headline: isCodex ? "本机额度未读到" : "没有近期 Claude Code 上报",
                                      details: [], status: .unavailable, remainingUSD: nil, statusBarHint: nil,
                                      quotaSourceLabel: "本机 · 未读取")
        }
    }

    static func codexCard(from data: Data, now: Int) -> QuotaCard? {
        guard let envelope = try? JSONDecoder().decode(LocalQuotaEnvelope.self, from: data),
              envelope.valid(source: "codex-app-server", freshness: "query-response", now: now, maxAge: 90) else { return nil }
        let weekly = envelope.windows["weekly"]?.value(now: now, maximumAhead: 604_800 + clockSkew)
        let balance = envelope.codexCreditsBalance.flatMap { value -> Decimal? in
            guard value.range(of: #"\A[0-9]{1,18}(?:\.[0-9]{1,10})?\z"#, options: .regularExpression) != nil else { return nil }
            return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
        }
        let metric = weekly.map { progress(CodexStatusMetric.weekly.label, value: $0, receivedAt: envelope.receivedAt) }
        guard metric != nil || balance != nil else { return nil }
        return QuotaCard(provider: ChromeTargetKind.codex.providerName, headline: codexLabel,
                         details: ["使用 Codex 当前的本机登录。"], status: .ok,
                         remainingUSD: nil, statusBarHint: metric?.valueText, progress: metric.map { [$0] } ?? [],
                         quotaSourceLabel: codexLabel, codexCreditsBalance: balance)
    }

    // MARK: - Claude 被动通道（Claude Code 状态栏上报）

    /// 被动通道支持的窗口：快照键、对应的 Claude 指标、窗口最长周期（秒）。
    /// `weekly` 是 7 天滚动周期（604_800 秒），`session` 是 5 小时会话周期（18_000 秒）。
    private static let passiveSpecs: [(key: String, metric: ClaudeStatusMetric, period: Int)] = [
        ("weekly", .allModels, 604_800), ("session", .currentSession, 18_000)
    ]

    /// 从 Claude Code 状态栏被动快照中选出**单份**最可信的快照，整份输出其有效指标。
    ///
    /// ## v1.1.1 根因（真实故障现场）
    /// Claude Code 终端每次重绘底部 TUI 状态栏（切焦点、调窗口大小）都会触发 `statusline-tap.mjs`，
    /// 并把**当前时刻**盖成 `receivedAt`；但闲置未发消息的旧终端重绘时喂入的是它内存里几小时前的旧
    /// `rate_limits`。例如旧窗口上报 `weekly = 80%`、`70%`，活跃窗口上报 `weekly = 68%`，三者
    /// `resetsAt` 完全相同。旧版本在这里：
    /// - (a) 硬设 `maxClaudeAge = 45 * 60`：停手 45 分钟，即使 `resetsAt > now` 尚未跨过重置点，
    ///   也整卡清零显示 `—`；
    /// - (b) 要求 45 分钟内所有快照 `max - min <= 3%` 且按 `receivedAt` 严格不增：闲置旧窗口晚一步
    ///   重绘出 `80%`，或多窗口 45 分钟内真实消耗超过 3 个点时，`weekly` 被直接否决剔除，浮条显示 `—`。
    ///
    /// ## 新契约
    /// 1. **按窗口重置周期保鲜**（取代 45 分钟硬死线）：快照只需基础合法（`validReceipt`）；每个窗口
    ///    在 `resetsAt > now`（未跨过重置点）且 `receivedAt >= resetsAt - 周期 - clockSkew`（快照产生
    ///    于当前这个周期内）时有效。跨过重置点立即失效，绝不把旧周期剩余值冒充新周期。
    /// 2. **跨账号串号保护**：近 45 分钟内活跃的有效 `weekly` 样本若出现两个及以上不同且未过期的
    ///    `resetsAt`（本机同时开着两个不同重置周期的账号会话），拒绝生成被动卡片。完全没有 `weekly`
    ///    样本时，对 `session` 做同样的保守检测。更早的快照只采纳"最新 `receivedAt` 所属周期"。
    /// 3. **同周期单调消耗真值**：同一 `resetsAt` 周期内真实剩余额度单调不增。较小的剩余百分比代表
    ///    更晚的服务端消耗进度；较大的只是闲置终端重绘的旧内存缓存。因此不设 3% 上限、不因反升自杀，
    ///    而是选"剩余更少"的那份快照。
    /// 4. **绝不跨快照拼凑字段**：选出单份快照后只输出它自己的有效指标，不会把 A 的 `weekly` 与
    ///    B 的 `session` 拼成一张卡。
    ///
    /// 排序优先级（`isBetter`）：①含用户当前请求指标；②同一 `resetsAt` 下请求指标（不在被动支持集
    /// 时依次按 `weekly`、`session`）剩余更少；③剩余相等时 `receivedAt` 更新；④再相等时有效指标更多；
    /// ⑤仍相等（同秒、同数量）时按另一窗口剩余更少做确定性兜底，保证结果与文件枚举顺序无关。
    static func claudeCard(from receipts: [LocalQuotaEnvelope], now: Int,
                           metric: ClaudeStatusMetric) -> QuotaCard? {
        let valid = receipts.filter { $0.validReceipt(source: "claude-code-statusline", freshness: "unverified", now: now) }

        /// 单个窗口的有效读数：未跨过重置点、且快照产生于当前周期之内（不超过一个周期跨度）。
        func reading(_ receipt: LocalQuotaEnvelope, _ key: String, period: Int) -> (remaining: Double, reset: Int)? {
            guard let value = receipt.windows[key]?.value(now: now, maximumAhead: period + clockSkew),
                  receipt.receivedAt >= value.reset - period - clockSkew else { return nil }
            return value
        }
        func period(of key: String) -> Int { passiveSpecs.first { $0.key == key }?.period ?? 0 }

        /// 以 `anchorKey` 为锚确定唯一可信周期，返回属于该周期的快照；检测到跨账号冲突时返回 nil。
        func anchored(by anchorKey: String) -> [LocalQuotaEnvelope]? {
            let seconds = period(of: anchorKey)
            let samples = valid.compactMap { receipt in
                reading(receipt, anchorKey, period: seconds).map { (receipt: receipt, reset: $0.reset) }
            }
            guard !samples.isEmpty else { return [] }
            // 近 45 分钟活跃样本内出现两个以上不同的未过期重置时刻 → 两个账号同时在用，拒绝混号。
            let recentResets = Set(samples.filter { $0.receipt.receivedAt >= now - recentActivityWindow }.map(\.reset))
            guard recentResets.count <= 1 else { return nil }
            // 只采纳最新 receivedAt 所属的周期；更老快照留下的其它周期一律剔除。
            guard let newest = samples.max(by: { $0.receipt.receivedAt < $1.receipt.receivedAt }) else { return [] }
            return samples.filter { $0.reset == newest.reset }.map(\.receipt)
        }

        // 有 weekly 样本时以 weekly 为锚：缺 weekly 的快照无法证明属于同一账号周期，不参与候选。
        // 完全没有 weekly 样本时，才退到以 session 为锚做同样的冲突检测与周期选择。
        guard let weeklyAnchored = anchored(by: "weekly") else { return nil }
        let pool: [LocalQuotaEnvelope]
        if !weeklyAnchored.isEmpty {
            pool = weeklyAnchored
        } else {
            guard let sessionAnchored = anchored(by: "session") else { return nil }
            pool = sessionAnchored
        }

        /// 单份快照自己的有效指标（只来自这一份快照，绝不跨快照拼凑）。
        typealias Candidate = (receipt: LocalQuotaEnvelope, values: [String: (remaining: Double, reset: Int)])
        var candidates: [Candidate] = []
        for receipt in pool {
            var values: [String: (remaining: Double, reset: Int)] = [:]
            for spec in passiveSpecs {
                if let value = reading(receipt, spec.key, period: spec.period) { values[spec.key] = value }
            }
            if !values.isEmpty { candidates.append((receipt: receipt, values: values)) }
        }

        let requestedKey = passiveSpecs.first { $0.metric == metric }?.key
        // 第②步比较的指标：请求指标在被动支持集里就只比它；否则依次按 weekly、session。
        let compareKeys = requestedKey.map { [$0] } ?? passiveSpecs.map(\.key)
        // 第⑤步确定性兜底：其余窗口（请求指标之外的）剩余更少者优先。
        let tieBreakKeys = passiveSpecs.map(\.key).filter { !compareKeys.contains($0) }

        /// 比较同一 `resetsAt` 下两份快照某窗口的剩余：返回 true/false 表示 left 是否更好，nil 表示无法区分。
        func deeper(_ left: Candidate, _ right: Candidate, keys: [String]) -> Bool? {
            for key in keys {
                guard let a = left.values[key], let b = right.values[key], a.reset == b.reset,
                      abs(a.remaining - b.remaining) >= percentEpsilon else { continue }
                return a.remaining < b.remaining
            }
            return nil
        }
        func isBetter(_ left: Candidate, _ right: Candidate) -> Bool {
            if let requestedKey {
                let l = left.values[requestedKey] != nil, r = right.values[requestedKey] != nil
                if l != r { return l }
            }
            if let decided = deeper(left, right, keys: compareKeys) { return decided }
            if left.receipt.receivedAt != right.receipt.receivedAt { return left.receipt.receivedAt > right.receipt.receivedAt }
            if left.values.count != right.values.count { return left.values.count > right.values.count }
            return deeper(left, right, keys: tieBreakKeys) ?? false
        }
        guard let best = candidates.reduce(nil as Candidate?, { current, next in
            guard let current else { return next }
            return isBetter(next, current) ? next : current
        }) else { return nil }

        let receipt = best.receipt
        // 显式使用 Self.progress 并避免局部变量同名，兼容 GitHub Actions 旧版 Swift 编译器名称解析。
        let items = passiveSpecs.compactMap { spec in
            best.values[spec.key].map { Self.progress(spec.metric.label, value: $0, receivedAt: receipt.receivedAt) }
        }
        return QuotaCard(provider: ChromeTargetKind.claude.providerName, headline: claudeLabel,
                         details: ["接收于 \(Formatters.date(Date(timeIntervalSince1970: Double(receipt.receivedAt))))",
                                   "状态栏被动上报，可能延迟；账号身份与浏览器未核对。"],
                         status: .warning, remainingUSD: nil, statusBarHint: nil, progress: items,
                         note: "收到上报不代表刚从服务端更新；账号未核验", quotaSourceLabel: claudeLabel)
    }

    private static func progress(_ label: String, value: (remaining: Double, reset: Int),
                                 receivedAt: Int) -> QuotaProgress {
        let reset = Date(timeIntervalSince1970: Double(value.reset))
        let receipt = Date(timeIntervalSince1970: Double(receivedAt))
        return QuotaProgress(label: label, percent: value.remaining, valueText: "\(Formatters.percentCompact(value.remaining))%",
                             detail: "\(Formatters.date(reset)) 重置 · \(Formatters.clock(receipt)) 接收",
                             displayResetAt: reset, displayReceivedAt: receipt)
    }

    static func readClaude(metric: ClaudeStatusMetric) -> QuotaCard? {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AIQuotaBar", isDirectory: true)
        // The existing experiment was explicitly enabled by the user. Do
        // not read settings or install a wrapper for a new user automatically.
        for name in ["ClaudeStatusline", "NoBrowserTrial-20261202"] {
            let parent = root.appendingPathComponent(name, isDirectory: true)
            let folder = parent.appendingPathComponent("snapshots", isDirectory: true)
            guard privateDirectory(parent), privateDirectory(folder),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path), names.count <= 256 else { continue }
            let receipts = names.filter(isSnapshotName).sorted().compactMap {
                readSnapshot(folder.appendingPathComponent($0))
            }
            if !receipts.isEmpty { return claudeCard(from: receipts, now: unixNow(), metric: metric) }
        }
        return nil
    }

    /// 双通道入口（collector、一键检测、`--local-quota-diagnostics` 共用）：
    /// 开关关闭时只读被动通道，**不触碰凭据与网络**；开启时同时取主动卡片与被动卡片并择优融合。
    /// `enabled` / `client` / `passive` 可注入，供离线自测使用；注入 `passive` 时完全不读真实快照目录。
    static func readClaudeCombined(metric: ClaudeStatusMetric, force: Bool = false,
                                   enabled: Bool = ClaudeOAuthQuota.isEnabled(),
                                   client: ClaudeOAuthQuotaClient = .shared,
                                   passive: (() -> QuotaCard?)? = nil) async -> QuotaCard? {
        let passiveCard: QuotaCard? = if let passive { passive() } else { readClaude(metric: metric) }
        guard enabled else { return passiveCard }
        let active = await client.card(force: force)
        return mergeClaudeCards(active: active, passive: passiveCard, metric: metric)
    }

    /// 双通道择优：**整卡**二选一，绝不把主动卡片与被动卡片的指标拼在一起。
    /// - 只有一方非 nil：直接返回该方。
    /// - 比较指标：用户关注的 `All models` / `Current session`（关注 Claude Design / Fable 等被动通道
    ///   不支持的指标时按 `All models`）；该指标两边都没有时退到另一个被动支持指标。
    /// - 主动重置点比被动晚 60 秒以上：主动已进入新周期、被动终端还没说话 → 整卡用主动。
    /// - 被动重置点比主动晚 60 秒以上：被动更新 → 整卡用被动。
    /// - 同一周期（相差 ≤ 60 秒）：被动剩余更少（`passive + 0.0001 < active`，终端刚刚消耗）→ 被动；
    ///   否则主动（服务端确认读数）。
    /// - 无法比较（缺指标或缺重置时刻）：优先含关注指标的一方，仍无法区分时用主动。
    static func mergeClaudeCards(active: QuotaCard?, passive: QuotaCard?, metric: ClaudeStatusMetric) -> QuotaCard? {
        guard let active else { return passive }
        guard let passive else { return active }
        let focus = metric == .currentSession ? ClaudeStatusMetric.currentSession.label : ClaudeStatusMetric.allModels.label
        let other = focus == ClaudeStatusMetric.allModels.label ? ClaudeStatusMetric.currentSession.label : ClaudeStatusMetric.allModels.label
        func value(_ card: QuotaCard, _ label: String) -> QuotaProgress? { card.progress.first { $0.label == label } }
        guard let label = [focus, other].first(where: { value(active, $0) != nil && value(passive, $0) != nil }),
              let a = value(active, label), let p = value(passive, label),
              let activeReset = a.displayResetAt, let passiveReset = p.displayResetAt else {
            if value(active, focus) == nil && value(passive, focus) != nil { return passive }
            return active
        }
        if activeReset.timeIntervalSince(passiveReset) > 60 { return active }
        if passiveReset.timeIntervalSince(activeReset) > 60 { return passive }
        return p.percent + 0.0001 < a.percent ? passive : active
    }

    private static func privateDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_uid == getuid() && info.st_mode & 0o170000 == 0o040000 &&
            info.st_mode & 0o077 == 0
    }

    private static func isSnapshotName(_ name: String) -> Bool {
        guard name.hasSuffix(".json") else { return false }
        let hex = name.dropLast(5).utf8
        return hex.count == 64 && hex.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func readSnapshot(_ url: URL) -> LocalQuotaEnvelope? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & 0o170000 == 0o100000, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 4096,
              let data = try? handle.read(upToCount: 4097), data.count <= 4096 else { return nil }
        return try? JSONDecoder().decode(LocalQuotaEnvelope.self, from: data)
    }

    /// Reuse the independently verified one-shot transport in the preview.
    /// The official client manages its own login; no token goes to AIQuotaBar.
    static func readCodex() -> QuotaCard? {
        guard let host = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex"),
              let helper = Bundle.main.resourceURL?.appendingPathComponent("Scripts/codex-local-quota.mjs"),
              FileManager.default.fileExists(atPath: helper.path),
              let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: {
                  FileManager.default.isExecutableFile(atPath: $0)
              }) else { return nil }
        let cli = host.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex").resolvingSymlinksInPath()
        guard cli.path.hasPrefix(host.resolvingSymlinksInPath().path + "/"), signedCodex(cli) else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let environment = ["HOME": home, "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"]
        guard let output = try? Shell.run(node, arguments: [helper.path, cli.path], timeout: 22, environment: environment) else { return nil }
        return codexCard(from: Data(output.utf8), now: unixNow())
    }

    private static func signedCodex(_ url: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let expression = #"identifier "codex" and anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2""#
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func unixNow() -> Int { Int(Date().timeIntervalSince1970) }
}
