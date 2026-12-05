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

    func valid(source: String, freshness: String, now: Int, maxAge: Int) -> Bool {
        schemaVersion == 1 && self.source == source && self.freshness == freshness &&
            accountBinding == "unverified" && receivedAt > 0 && receivedAt <= now + 5 && receivedAt >= now - maxAge
    }
}

enum LocalQuota {
    static let codexLabel = "本机 App Server"
    static let claudeLabel = "本机 · 被动读数"
    private static let clockSkew = 60
    private static let maxClaudeAge = 45 * 60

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

    /// Consider only recent quota-only receipts from the approved passive
    /// source. Compare within the same reset window; do not sum, average or
    /// join files. Disagreement removes that metric from the selected receipt.
    static func claudeCard(from receipts: [LocalQuotaEnvelope], now: Int,
                           metric: ClaudeStatusMetric) -> QuotaCard? {
        let active = receipts.filter { $0.valid(source: "claude-code-statusline", freshness: "unverified",
                                                 now: now, maxAge: maxClaudeAge) }
        let specs: [(String, ClaudeStatusMetric, Int)] = [("weekly", .allModels, 604_800), ("session", .currentSession, 18_000)]
        func samples(_ key: String, maximumAhead: Int) -> [(received: Int, remaining: Double, reset: Int)] {
            active.compactMap { receipt in
                receipt.windows[key]?.value(now: now, maximumAhead: maximumAhead + clockSkew).map {
                    (receipt.receivedAt, $0.remaining, $0.reset)
                }
            }
        }
        func agrees(_ values: [(received: Int, remaining: Double, reset: Int)]) -> Bool {
            guard let first = values.first, values.allSatisfy({ $0.reset == first.reset }),
                  let min = values.map(\.remaining).min(), let max = values.map(\.remaining).max() else { return false }
            return max - min <= 3.000001
        }
        let weeklyAgreement = agrees(samples("weekly", maximumAhead: 604_800))
        let allowed = specs.filter { key, _, seconds in
            let values = samples(key, maximumAhead: seconds)
            if agrees(values) { return true }
            // A single reset window can be consumed quickly across successive
            // receipts. Relax only the session spread, and only if the same
            // receipts also carry agreeing weekly readings. No account is
            // verified here and no readings are joined to manufacture a card.
            guard key == "session", weeklyAgreement, let first = values.first,
                  values.allSatisfy({ $0.reset == first.reset }),
                  active.allSatisfy({ receipt in
                      receipt.windows[key]?.value(now: now, maximumAhead: seconds + clockSkew) == nil ||
                          receipt.windows["weekly"]?.value(now: now, maximumAhead: 604_800 + clockSkew) != nil
                  }) else { return false }
            let ordered = values.sorted { $0.received < $1.received }
            return zip(ordered, ordered.dropFirst()).allSatisfy { earlier, later in
                earlier.received == later.received ? later.remaining == earlier.remaining :
                    later.remaining <= earlier.remaining
            }
        }
        func metrics(_ receipt: LocalQuotaEnvelope) -> [QuotaProgress] {
            allowed.compactMap { key, metric, seconds in
                receipt.windows[key]?.value(now: now, maximumAhead: seconds + clockSkew).map {
                    progress(metric.label, value: $0, receivedAt: receipt.receivedAt)
                }
            }
        }
        let candidates = active.compactMap { receipt -> (LocalQuotaEnvelope, [QuotaProgress])? in
            let progress = metrics(receipt)
            return progress.isEmpty ? nil : (receipt, progress)
        }
        guard let (receipt, progress) = candidates.max(by: { left, right in
            let hasRequested = { (items: [QuotaProgress]) in items.contains { $0.label == metric.label } }
            if hasRequested(left.1) != hasRequested(right.1) { return !hasRequested(left.1) }
            if left.0.receivedAt != right.0.receivedAt { return left.0.receivedAt < right.0.receivedAt }
            return left.1.count < right.1.count
        }) else { return nil }
        return QuotaCard(provider: ChromeTargetKind.claude.providerName, headline: claudeLabel,
                         details: ["接收于 \(Formatters.date(Date(timeIntervalSince1970: Double(receipt.receivedAt))))",
                                   "状态栏被动上报，可能延迟；账号身份与浏览器未核对。"],
                         status: .warning, remainingUSD: nil, statusBarHint: nil, progress: progress,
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
