import AppKit
import Security

// MARK: - v1.1.1 Claude 额度双通道可靠性自测（全部离线合成）
//
// 接入 `--self-test`。严守秘密采集锁：
// - 不访问真实钥匙串（凭据来源注入 `keychain` 闭包，生产 `SecItemCopyMatching` 从不在这里被调用）；
// - 不读真实 `~/.claude` 与真实 `Application Support/AIQuotaBar`（`home` 指向合成路径，文件读取用例全部在本进程独立 `0700` 临时目录内自建并在退出时清理）；
// - 不联网（传输层注入闭包，按脚本返回合成应答）；
// - 时钟可控（注入 `now`），覆盖 5 分钟节流、429 退避、30 分钟钥匙串退避（及用户主动重置）与重置点跨越。
enum ClaudeQuotaReliabilitySelfTests {
    @MainActor static func run(_ reporter: TestReporter) {
        testPassiveConvergence(reporter)
        testSnapshotDirectoryRetention(reporter)
        testCredentialSource(reporter)
        testActiveParsing(reporter)
        testActiveClient(reporter)
        testMerge(reporter)
        testSetupPane(reporter)
    }

    // MARK: 工具

    private static let now = 1_796_180_000
    fileprivate static let syntheticToken = "synthetic-token-not-a-secret-0001"

    /// 合成一份状态栏快照（与 `statusline-tap.mjs` 投影同构）。
    private static func receipt(age: Int, at reference: Int = now, weekly: Double? = nil, weeklyReset: Int? = nil,
                                session: Double? = nil, sessionReset: Int? = nil) -> LocalQuotaEnvelope? {
        func window(_ remaining: Double, _ reset: Int) -> [String: Any] {
            ["status": "available", "usedPercent": 100 - remaining, "remainingPercent": remaining, "resetsAt": reset]
        }
        var windows: [String: Any] = [:]
        if let weekly { windows["weekly"] = window(weekly, weeklyReset ?? reference + 86_400) }
        if let session { windows["session"] = window(session, sessionReset ?? reference + 3_600) }
        let document: [String: Any] = [
            "schemaVersion": 1, "source": "claude-code-statusline", "receivedAt": reference - age,
            "freshness": "unverified", "accountBinding": "unverified", "windows": windows
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: document) else { return nil }
        return try? JSONDecoder().decode(LocalQuotaEnvelope.self, from: data)
    }

    private static func values(_ card: QuotaCard?) -> [String] { card?.progress.map { "\($0.label)=\($0.valueText)" } ?? [] }

    /// 在后台执行异步代码并同步等待结果（自测入口是同步的 `@MainActor` 函数；
    /// 用 detached 任务避免在主线程上等待主 actor 造成死锁）。
    private final class Box<T>: @unchecked Sendable { var value: T?; init() {} }
    private static func blocking<T>(_ work: @escaping @Sendable () async -> T) -> T {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached { box.value = await work(); done.signal() }
        done.wait()
        return box.value!
    }

    // MARK: 模块 1：被动通道收敛

    private static func testPassiveConvergence(_ reporter: TestReporter) {
        reporter.group("Claude 被动额度 · 多终端重绘与重置周期保鲜（v1.1.1）")
        let weeklyReset = now + 86_400, sessionReset = now + 3_600
        // 真实故障现场：同一 weekly 周期，活跃窗口 68%，两个闲置终端晚一步重绘出 70% / 80%。
        let field = [
            receipt(age: 1750, weekly: 80, weeklyReset: weeklyReset),
            receipt(age: 300, weekly: 70, weeklyReset: weeklyReset, session: 98, sessionReset: sessionReset),
            receipt(age: 3, weekly: 68, weeklyReset: weeklyReset, session: 97, sessionReset: sessionReset)
        ].compactMap { $0 }
        let fieldCard = LocalQuota.claudeCard(from: field, now: now, metric: .allModels)
        reporter.equal("闲置终端晚重绘旧高值（80%/70% vs 68%）准确选出 68% 与同份会话 97%",
                       values(fieldCard), ["All models=68%", "Current session=97%"])
        reporter.equal("快照枚举顺序不影响结果", values(LocalQuota.claudeCard(from: field.reversed(), now: now, metric: .allModels)),
                       values(fieldCard))
        reporter.equal("关注当前会话时同样选中消耗最深的那份",
                       values(LocalQuota.claudeCard(from: field, now: now, metric: .currentSession)),
                       ["All models=68%", "Current session=97%"])
        reporter.check("被动卡片仍是未核验的提示级读数", fieldCard?.status == .warning && fieldCard?.confirmedAt == nil &&
                       fieldCard?.quotaSourceLabel == LocalQuota.claudeLabel)

        // 停手 3 小时：会话窗口已跨过重置点自动剔除，周窗口未到期仍稳定保留。
        let quietStart = now - 10_800
        let quiet = [receipt(age: 0, at: quietStart, weekly: 68, weeklyReset: quietStart + 86_400,
                             session: 97, sessionReset: quietStart + 3_600)].compactMap { $0 }
        reporter.equal("停手 3 小时（超过 45 分钟）但 resetsAt > now 仍稳定返回 68%",
                       values(LocalQuota.claudeCard(from: quiet, now: now, metric: .allModels)), ["All models=68%"])
        reporter.equal("重置点前 1 秒仍有效", values(LocalQuota.claudeCard(from: quiet, now: quietStart + 86_399, metric: .allModels)),
                       ["All models=68%"])
        reporter.check("一旦 now >= resetsAt 且无新上报立即过期，绝不把旧周期冒充新周期",
                       LocalQuota.claudeCard(from: quiet, now: quietStart + 86_400, metric: .allModels) == nil)
        let tooOld = [receipt(age: 604_800, weekly: 50, weeklyReset: now + 1_000)].compactMap { $0 }
        reporter.check("快照早于当前周期起点（超过一个周期跨度）不被采纳",
                       LocalQuota.claudeCard(from: tooOld, now: now, metric: .allModels) == nil)

        // 跨账号串号保护。
        let twoAccounts = [receipt(age: 30, weekly: 91, weeklyReset: now + 86_400),
                           receipt(age: 20, weekly: 40, weeklyReset: now + 600)].compactMap { $0 }
        reporter.check("近 45 分钟出现两个不同的未过期周重置点（两个账号）拒绝生成被动卡片",
                       LocalQuota.claudeCard(from: twoAccounts, now: now, metric: .allModels) == nil)
        let olderCycle = [receipt(age: 7_200, weekly: 30, weeklyReset: now + 600),
                          receipt(age: 60, weekly: 72, weeklyReset: now + 86_400)].compactMap { $0 }
        reporter.equal("超过 45 分钟的旧快照留下的其它周期不冲突，只采纳最新快照所属周期",
                       values(LocalQuota.claudeCard(from: olderCycle, now: now, metric: .allModels)), ["All models=72%"])
        let expiredCycle = [receipt(age: 120, weekly: 10, weeklyReset: now - 5),
                            receipt(age: 60, weekly: 99, weeklyReset: now + 604_000)].compactMap { $0 }
        reporter.equal("已跨过重置点的旧周期快照自然过滤，不与新周期冲突",
                       values(LocalQuota.claudeCard(from: expiredCycle, now: now, metric: .allModels)), ["All models=99%"])
        let sessionOnlyConflict = [receipt(age: 30, session: 90, sessionReset: now + 3_600),
                                   receipt(age: 20, session: 40, sessionReset: now + 900)].compactMap { $0 }
        reporter.check("只有会话样本且近期出现多个不同会话重置点时保守拒绝",
                       LocalQuota.claudeCard(from: sessionOnlyConflict, now: now, metric: .currentSession) == nil)
        let sessionOnly = [receipt(age: 30, session: 90), receipt(age: 20, session: 85)].compactMap { $0 }
        reporter.equal("只有会话样本且周期一致时选消耗更深的一份",
                       values(LocalQuota.claudeCard(from: sessionOnly, now: now, metric: .currentSession)), ["Current session=85%"])

        // 不拼凑：任务单给出的三组排序示例。
        reporter.equal("90% 双指标 vs 91% 单指标：选剩余更少的 90% 整份",
                       values(LocalQuota.claudeCard(from: [receipt(age: 30, weekly: 90, session: 80), receipt(age: 15, weekly: 91)]
                           .compactMap { $0 }, now: now, metric: .allModels)),
                       ["All models=90%", "Current session=80%"])
        reporter.equal("最新 91% 缺会话 vs 旧 92%+会话：选最新且绝不拼接旧会话",
                       values(LocalQuota.claudeCard(from: [receipt(age: 30, weekly: 92, session: 90), receipt(age: 10, weekly: 91)]
                           .compactMap { $0 }, now: now, metric: .allModels)),
                       ["All models=91%"])
        reporter.equal("同为 91% 时 receivedAt 更新的单指标快照胜出",
                       values(LocalQuota.claudeCard(from: [receipt(age: 20, weekly: 91, session: 68), receipt(age: 10, weekly: 91)]
                           .compactMap { $0 }, now: now, metric: .allModels)),
                       ["All models=91%"])
        reporter.check("未来接收时间仍被丢弃", LocalQuota.claudeCard(from: [receipt(age: -60, weekly: 91)].compactMap { $0 },
                                                         now: now, metric: .allModels) == nil)
    }

    // MARK: 模块 1b：快照目录抗膨胀与有界读取（v1.1.2）

    /// 离线文件系统回归测试：在独立的 `0700` 临时目录下验证 `LocalQuota.readClaude` / `readClaudeSnapshots`
    /// 面对 >256 份历史累积会话快照、Top-K 修改时间截取、有界目录枚举、安全权限门禁与多目录回退时的精确行为。
    private static func testSnapshotDirectoryRetention(_ reporter: TestReporter) {
        reporter.group("Claude 被动额度 · 快照目录超 256 抗膨胀与有界 Top-K 读取（v1.1.2）")
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tv-v112-snapshots-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }

        func makePrivateDir(_ url: URL, mode: Int = 0o700) -> Bool {
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
                return chmod(url.path, mode_t(mode)) == 0
            } catch {
                return false
            }
        }
        func hexName(_ index: Int) -> String { String(format: "%064x.json", index) }
        func writeSnapshot(in folder: URL, name: String, receivedAt: Int, weekly: Double, weeklyReset: Int,
                           session: Double? = nil, sessionReset: Int? = nil, mtime: Int, mode: mode_t = 0o600) {
            var windows: [String: Any] = [
                "weekly": ["status": "available", "usedPercent": 100 - weekly, "remainingPercent": weekly, "resetsAt": weeklyReset]
            ]
            if let session {
                windows["session"] = ["status": "available", "usedPercent": 100 - session,
                                      "remainingPercent": session, "resetsAt": sessionReset ?? (receivedAt + 3_600)]
            }
            let doc: [String: Any] = [
                "schemaVersion": 1, "source": "claude-code-statusline", "receivedAt": receivedAt,
                "freshness": "unverified", "accountBinding": "unverified", "windows": windows
            ]
            let fileURL = folder.appendingPathComponent(name)
            guard let data = try? JSONSerialization.data(withJSONObject: doc) else { return }
            try? data.write(to: fileURL)
            _ = chmod(fileURL.path, mode)
            var times = [timespec(tv_sec: mtime, tv_nsec: 0), timespec(tv_sec: mtime, tv_nsec: 0)]
            _ = utimensat(AT_FDCWD, fileURL.path, &times, AT_SYMLINK_NOFOLLOW)
        }

        let trialSnapshots = base
            .appendingPathComponent("NoBrowserTrial-20261202", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
        guard makePrivateDir(base),
              makePrivateDir(base.appendingPathComponent("NoBrowserTrial-20261202", isDirectory: true)),
              makePrivateDir(trialSnapshots) else {
            return reporter.check("创建合成 0700 快照目录成功", false)
        }

        // 1) 真实故障回归：320 个 10 天前早已跨过周重置点的旧会话快照（320 > 256）+ 1 个最新有效快照。
        let oldTime = now - 10 * 86_400
        for idx in 1...320 {
            writeSnapshot(in: trialSnapshots, name: hexName(idx), receivedAt: oldTime + idx,
                          weekly: 50, weeklyReset: oldTime + 7 * 86_400, mtime: oldTime + idx)
        }
        writeSnapshot(in: trialSnapshots, name: hexName(9_999), receivedAt: now - 15,
                      weekly: 73, weeklyReset: now + 86_400, session: 94, sessionReset: now + 3_600, mtime: now - 15)

        let recovered = LocalQuota.readClaude(metric: .allModels, root: base, now: now)
        reporter.equal("累积 321 份快照（>256）不再整目录熔断，准确读出最新 73% / 94%",
                       values(recovered), ["All models=73%", "Current session=94%"])

        // 2) 安全门禁不退化（每条负例均携带合法且剩余更深的 JSON 载荷，确保去掉任一门禁都会导致断言失败）：
        //    过宽权限文件（0644）、符号链接（指向合法 9% 快照）、超 4KB 文件（合法 8% 快照 + 5000 尾部空格）、非 64 位小写 hex 文件名均被忽略。
        writeSnapshot(in: trialSnapshots, name: hexName(10_001), receivedAt: now - 5,
                      weekly: 12, weeklyReset: now + 86_400, mtime: now - 5, mode: 0o644)
        let outsideDir = base.appendingPathComponent("outside-private", isDirectory: true)
        _ = makePrivateDir(outsideDir)
        writeSnapshot(in: outsideDir, name: "target.json", receivedAt: now - 4,
                      weekly: 9, weeklyReset: now + 86_400, mtime: now - 4, mode: 0o600)
        let symlinkURL = trialSnapshots.appendingPathComponent(hexName(10_002))
        try? fm.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideDir.appendingPathComponent("target.json"))
        var linkTimes = [timespec(tv_sec: now - 4, tv_nsec: 0), timespec(tv_sec: now - 4, tv_nsec: 0)]
        _ = utimensat(AT_FDCWD, symlinkURL.path, &linkTimes, AT_SYMLINK_NOFOLLOW)

        let oversizedDoc: [String: Any] = [
            "schemaVersion": 1, "source": "claude-code-statusline", "receivedAt": now - 3,
            "freshness": "unverified", "accountBinding": "unverified",
            "windows": ["weekly": ["status": "available", "usedPercent": 92.0, "remainingPercent": 8.0, "resetsAt": now + 86_400]]
        ]
        if var oversizedData = try? JSONSerialization.data(withJSONObject: oversizedDoc) {
            oversizedData.append(Data(repeating: 0x20, count: 5_000))
            let oversized = trialSnapshots.appendingPathComponent(hexName(10_003))
            try? oversizedData.write(to: oversized)
            _ = chmod(oversized.path, 0o600)
            var overTimes = [timespec(tv_sec: now - 3, tv_nsec: 0), timespec(tv_sec: now - 3, tv_nsec: 0)]
            _ = utimensat(AT_FDCWD, oversized.path, &overTimes, AT_SYMLINK_NOFOLLOW)
        }
        writeSnapshot(in: trialSnapshots, name: "ABCDEF" + String(repeating: "0", count: 58) + ".json",
                      receivedAt: now - 2, weekly: 11, weeklyReset: now + 86_400, mtime: now - 2)
        writeSnapshot(in: trialSnapshots, name: ".temporary.tmp",
                      receivedAt: now - 1, weekly: 10, weeklyReset: now + 86_400, mtime: now - 1)
        reporter.equal("0644/符号链接(9%)/超 4KB(8%)/非小写 64-hex 文件均被拒绝，不影响合法读数",
                       values(LocalQuota.readClaude(metric: .allModels, root: base, now: now)),
                       ["All models=73%", "Current session=94%"])

        // 3) Top-K 按 mtime 降序截取：maxRead=3 时只解码最新 3 份，老 mtime 即使写着更低百分比也不进入 Top-3。
        let topKDir = base.appendingPathComponent("topk-snapshots", isDirectory: true)
        _ = makePrivateDir(topKDir)
        let commonReset = now + 86_400
        // mtime 较老的一份（排第 5），故意写极低剩余 20%，验证不会进入 Top-3。
        writeSnapshot(in: topKDir, name: hexName(1), receivedAt: now - 500, weekly: 20, weeklyReset: commonReset, mtime: now - 500)
        writeSnapshot(in: topKDir, name: hexName(2), receivedAt: now - 400, weekly: 25, weeklyReset: commonReset, mtime: now - 400)
        // 最新 3 份：剩余分别为 80%、61%、75% → Top-3 内应选出消耗最深的 61%。
        writeSnapshot(in: topKDir, name: hexName(3), receivedAt: now - 300, weekly: 80, weeklyReset: commonReset, mtime: now - 300)
        writeSnapshot(in: topKDir, name: hexName(4), receivedAt: now - 200, weekly: 61, weeklyReset: commonReset, mtime: now - 200)
        writeSnapshot(in: topKDir, name: hexName(5), receivedAt: now - 100, weekly: 75, weeklyReset: commonReset, mtime: now - 100)
        let top3 = LocalQuota.readClaudeSnapshots(in: topKDir, maxRead: 3, maxEntries: 100)
        reporter.equal("maxRead=3 精确只解码 mtime 最新的 3 份合法快照", top3.count, 3)
        reporter.equal("Top-3 快照交由 claudeCard 选出其中最深的 61%（不混入第 4/5 名）",
                       values(LocalQuota.claudeCard(from: top3, now: now, metric: .allModels)), ["All models=61%"])

        // 4) 有界枚举护栏：maxEntries=2 时扫满 2 个非 ./.. 项即停止，不会整目录清空崩溃（该目录仅含 5 个合法文件，必扫出 2 份）。
        let bounded = LocalQuota.readClaudeSnapshots(in: topKDir, maxRead: 10, maxEntries: 2)
        reporter.equal("达到 maxEntries=2 扫描上界时精确有界停止并返回已扫的 2 份候选", bounded.count, 2)

        // 5) 多候选目录回退与双账号冲突不绕过：
        //    a) ClaudeStatusline 仅有已过期快照时，自动回退读出 NoBrowserTrial-20261202 的有效快照；
        //    b) ClaudeStatusline 存在近 45 分钟双账号未过期冲突时，必须直接返回 nil，绝不回退读取后备目录绕过防串号保护。
        let primaryParent = base.appendingPathComponent("ClaudeStatusline", isDirectory: true)
        let primaryDir = primaryParent.appendingPathComponent("snapshots", isDirectory: true)
        _ = makePrivateDir(primaryParent)
        _ = makePrivateDir(primaryDir)
        writeSnapshot(in: primaryDir, name: hexName(8_888), receivedAt: oldTime,
                      weekly: 15, weeklyReset: oldTime + 86_400, mtime: oldTime)
        reporter.equal("前一候选目录仅含过期快照时不短路，自动回退读出下一目录有效快照",
                       values(LocalQuota.readClaude(metric: .allModels, root: base, now: now)),
                       ["All models=73%", "Current session=94%"])

        writeSnapshot(in: primaryDir, name: hexName(8_889), receivedAt: now - 30,
                      weekly: 90, weeklyReset: now + 86_400, mtime: now - 30)
        writeSnapshot(in: primaryDir, name: hexName(8_890), receivedAt: now - 20,
                      weekly: 40, weeklyReset: now + 3_600, mtime: now - 20)
        reporter.check("前一候选目录发生双账号未过期冲突时直接返回 nil，不被后备目录有效快照绕过",
                       LocalQuota.readClaude(metric: .allModels, root: base, now: now) == nil)

        // 移走第一目录冲突快照，恢复仅含过期快照后，验证父目录与子目录权限门禁。
        try? fm.removeItem(at: primaryDir.appendingPathComponent(hexName(8_889)))
        try? fm.removeItem(at: primaryDir.appendingPathComponent(hexName(8_890)))

        // 6) 父目录或 snapshots 子目录权限过宽（0755）时拒绝读取。
        let trialParent = base.appendingPathComponent("NoBrowserTrial-20261202", isDirectory: true)
        _ = chmod(trialParent.path, 0o755)
        reporter.check("父目录权限含组/他用户位（0755）时拒绝读取",
                       LocalQuota.readClaude(metric: .allModels, root: base, now: now) == nil)
        _ = chmod(trialParent.path, 0o700)
        _ = chmod(trialSnapshots.path, 0o755)
        reporter.check("snapshots 目录权限含组/他用户位（0755）时整目录拒绝读取",
                       LocalQuota.readClaude(metric: .allModels, root: base, now: now) == nil)
    }

    // MARK: 模块 2：凭据来源

    private static func credential(_ fields: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["claudeAiOauth": fields])) ?? Data()
    }

    private static func testCredentialSource(_ reporter: TestReporter) {
        reporter.group("Claude 后台刷新 · 凭据解析与钥匙串退避（合成桩）")
        let home = URL(fileURLWithPath: "/Users/synthetic", isDirectory: true)
        let nowDate = Date(timeIntervalSince1970: TimeInterval(now))
        let nowMs = nowDate.timeIntervalSince1970 * 1000

        reporter.equal("默认目录只用 Claude Code-credentials",
                       ClaudeOAuthQuota.keychainServices(environment: [:], home: home), ["Claude Code-credentials"])
        reporter.equal("CLAUDE_CONFIG_DIR 指向默认目录（带末尾斜杠）仍用默认服务名",
                       ClaudeOAuthQuota.keychainServices(environment: ["CLAUDE_CONFIG_DIR": "/Users/synthetic/.claude/"], home: home),
                       ["Claude Code-credentials"])
        // 期望值由 `printf '%s' /Users/synthetic/.claude-work | shasum -a 256` 独立算出，不依赖被测实现。
        reporter.equal("自定义目录取规范化路径 SHA-256 前 8 位，再回退默认名",
                       ClaudeOAuthQuota.keychainServices(environment: ["CLAUDE_CONFIG_DIR": "/Users/synthetic/./.claude-work/"], home: home),
                       ["Claude Code-credentials-d7632c86", "Claude Code-credentials"])
        reporter.equal("~ 开头的自定义目录按主目录展开",
                       ClaudeOAuthQuota.configDirectory(environment: ["CLAUDE_CONFIG_DIR": "~/.claude-work"], home: home).path,
                       "/Users/synthetic/.claude-work")

        // 有效期 1 天：后面的文件回退用例为避开 30 分钟钥匙串退避，时钟会走到 4000 秒以后。
        let valid = credential(["accessToken": syntheticToken, "expiresAt": nowMs + 86_400_000, "subscriptionType": "max"])
        reporter.equal("有效凭据取出令牌", ClaudeOAuthQuota.accessToken(fromCredentialData: valid, nowMs: nowMs), syntheticToken)
        reporter.check("过期 expiresAt 自动跳过", ClaudeOAuthQuota.accessToken(
            fromCredentialData: credential(["accessToken": syntheticToken, "expiresAt": nowMs - 1]), nowMs: nowMs) == nil)
        reporter.check("api 计费类型自动跳过", ClaudeOAuthQuota.accessToken(
            fromCredentialData: credential(["accessToken": syntheticToken, "subscriptionType": "api"]), nowMs: nowMs) == nil)
        reporter.check("含换行或为空的令牌拒绝", ClaudeOAuthQuota.accessToken(
            fromCredentialData: credential(["accessToken": "abc\ndef"]), nowMs: nowMs) == nil &&
            ClaudeOAuthQuota.accessToken(fromCredentialData: credential(["accessToken": ""]), nowMs: nowMs) == nil)
        reporter.check("expiresAt 不是数字时拒绝", ClaudeOAuthQuota.accessToken(
            fromCredentialData: credential(["accessToken": syntheticToken, "expiresAt": "soon"]), nowMs: nowMs) == nil)

        // 钥匙串被拒绝：30 分钟内后台不再访问（R1：原 60 秒短于 5 分钟自动刷新周期），期间只走文件回退。
        var keychainCalls = 0
        var filePaths: [String] = []
        var keychainAnswer = ClaudeOAuthQuota.KeychainResult.failed(errSecAuthFailed)
        var fileAnswer: Data? = nil
        let source = ClaudeCredentialSource(environment: { [:] }, home: home,
                                            keychain: { _ in keychainCalls += 1; return keychainAnswer },
                                            file: { filePaths.append($0.path); return fileAnswer })
        reporter.equal("钥匙串退避时长为 30 分钟", ClaudeOAuthQuota.keychainBackoff, 1800)
        reporter.check("钥匙串拒绝且无文件时返回 nil", source.accessToken(now: nowDate) == nil)
        // 模拟两轮 5 分钟自动刷新，以及退避结束前 1 秒。
        _ = source.accessToken(now: nowDate.addingTimeInterval(300))
        _ = source.accessToken(now: nowDate.addingTimeInterval(1_799))
        reporter.equal("拒绝后 30 分钟内后台刷新不重复读取钥匙串（不反复弹系统确认框）", keychainCalls, 1)
        reporter.equal("退避期间仍可回退凭据文件", filePaths, Array(repeating: "/Users/synthetic/.claude/.credentials.json", count: 3))
        _ = source.accessToken(now: nowDate.addingTimeInterval(1_801))
        reporter.equal("30 分钟后才再次尝试钥匙串", keychainCalls, 2)
        // 第 2 次又被拒绝，退避重新计到 1801 + 1800 秒；用户主动操作重置后应立即可重试。
        _ = source.accessToken(now: nowDate.addingTimeInterval(1_900))
        let pausedAgain = keychainCalls
        source.resetKeychainBackoff()
        _ = source.accessToken(now: nowDate.addingTimeInterval(1_901))
        reporter.check("用户主动重置退避后立即重试钥匙串", pausedAgain == 2 && keychainCalls == 3)

        keychainCalls = 0
        keychainAnswer = .notFound
        fileAnswer = valid
        source.resetKeychainBackoff()
        let fallback = source.accessToken(now: nowDate.addingTimeInterval(4_000))
        _ = source.accessToken(now: nowDate.addingTimeInterval(4_001))
        reporter.check("钥匙串条目不存在时安静回退文件，且不记退避", fallback == syntheticToken && keychainCalls == 2)

        keychainAnswer = .found(credential(["accessToken": syntheticToken, "expiresAt": nowMs - 1]))
        reporter.check("钥匙串里的凭据已过期时不改用文件里的另一份", source.accessToken(now: nowDate.addingTimeInterval(4_100)) == nil)

        // 真实文件读取只在本进程临时目录里自建合成文件，验证 O_NOFOLLOW 与属主/类型检查。
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("TV111-cred-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(".credentials.json")
        let link = folder.appendingPathComponent("link.json")
        try? valid.write(to: file)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        reporter.check("凭据文件按只读方式读取普通文件", ClaudeOAuthQuota.readCredentialFile(file) == valid)
        reporter.check("凭据文件拒绝符号链接", ClaudeOAuthQuota.readCredentialFile(link) == nil)
        reporter.check("凭据文件拒绝目录", ClaudeOAuthQuota.readCredentialFile(folder) == nil)
    }

    // MARK: 模块 2：应答解析

    fileprivate static func usage(session: Any? = 3.0, sessionReset: Any? = nil, weekly: Any? = 32.0, weeklyReset: Any? = nil,
                                  at reference: Date) -> Data {
        let iso = ISO8601DateFormatter()
        var root: [String: Any] = [:]
        if let session {
            // 会话重置时刻故意写成 6 位微秒 + 显式时区，覆盖服务端常见格式。
            root["five_hour"] = ["utilization": session,
                                 "resets_at": sessionReset ?? iso.string(from: reference.addingTimeInterval(3_600))
                                    .replacingOccurrences(of: "Z", with: ".123456+00:00")]
        }
        if let weekly {
            root["seven_day"] = ["utilization": weekly, "resets_at": weeklyReset ?? iso.string(from: reference.addingTimeInterval(86_400))]
        }
        return (try? JSONSerialization.data(withJSONObject: root)) ?? Data()
    }

    private static func testActiveParsing(_ reporter: TestReporter) {
        reporter.group("Claude 后台刷新 · 应答解析与请求构造")
        let at = Date(timeIntervalSince1970: TimeInterval(now))
        let parsed = ClaudeOAuthQuota.windows(from: usage(at: at), now: at)
        reporter.equal("seven_day / five_hour 映射为 All models / Current session（含 6 位小数秒时间）",
                       parsed?.map { "\($0.label)=\($0.remaining)" }, ["All models=68.0", "Current session=97.0"])
        reporter.equal("resets_at 为 null 的窗口只丢弃该窗口",
                       ClaudeOAuthQuota.windows(from: usage(sessionReset: NSNull(), at: at), now: at)?.map(\.label), ["All models"])
        reporter.equal("utilization 超过 100 夹到剩余 0%",
                       ClaudeOAuthQuota.windows(from: usage(session: 120.0, at: at), now: at)?.last?.remaining, 0)
        reporter.equal("会话重置点超过 5 小时 + 60 秒视为异常并丢弃",
                       ClaudeOAuthQuota.windows(from: usage(sessionReset: ISO8601DateFormatter().string(from: at.addingTimeInterval(18_100)), at: at),
                                                now: at)?.map(\.label), ["All models"])
        reporter.check("非 JSON 应答返回 nil", ClaudeOAuthQuota.windows(from: Data("<html>".utf8), now: at) == nil)
        reporter.check("超过 64 KB 的应答返回 nil",
                       ClaudeOAuthQuota.windows(from: Data(repeating: 0x20, count: ClaudeOAuthQuota.maxBytes + 1), now: at) == nil)
        reporter.equal("Retry-After 秒数", ClaudeOAuthQuota.retryAfter("120", now: at), 120)
        reporter.equal("Retry-After HTTP 日期", ClaudeOAuthQuota.retryAfter("Sun, 13 Dec 2026 12:02:00 GMT",
                                                                         now: ISO8601DateFormatter().date(from: "2026-12-13T12:00:00Z")!), 120)
        reporter.equal("Retry-After 0 秒夹到 30 秒下限", ClaudeOAuthQuota.retryAfter("0", now: at), 30)

        let request = ClaudeOAuthQuota.makeRequest(token: syntheticToken)
        reporter.check("请求固定为官方用量端点 GET", request.url?.absoluteString == "https://api.anthropic.com/api/oauth/usage" &&
                       request.httpMethod == "GET" && request.httpShouldHandleCookies == false)
        reporter.check("请求头与 Claude Code 一致", request.value(forHTTPHeaderField: "Authorization") == "Bearer \(syntheticToken)" &&
                       request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20" &&
                       request.value(forHTTPHeaderField: "User-Agent") == "claude-code/2.1" &&
                       request.value(forHTTPHeaderField: "Accept") == "application/json")
        let configuration = ClaudeOAuthQuota.sessionConfiguration()
        reporter.check("无痕会话：10 秒超时、不存 Cookie、无缓存、无凭据存储",
                       configuration.timeoutIntervalForRequest == 10 && !configuration.httpShouldSetCookies &&
                       configuration.urlCache == nil && configuration.urlCredentialStorage == nil && configuration.httpCookieStorage == nil)
        // 只构造任务对象、从不 resume，因此不会产生任何网络活动。
        var redirected: URLRequest? = URLRequest(url: URL(string: "https://example.invalid")!)
        let idleTask = URLSession(configuration: .ephemeral).dataTask(with: URL(string: "https://example.invalid")!)
        ClaudeOAuthQuota.NoRedirect().urlSession(URLSession.shared, task: idleTask,
                                                 willPerformHTTPRedirection: HTTPURLResponse(), newRequest: request) { redirected = $0 }
        reporter.check("拒绝 HTTP 重定向，令牌不会被带到其它源", redirected == nil)

        reporter.check("官方端点或未设置时允许", ClaudeOAuthQuota.officialEndpointAllowed(environment: [:]) &&
                       ClaudeOAuthQuota.officialEndpointAllowed(environment: ["ANTHROPIC_BASE_URL": "https://api.anthropic.com"]) &&
                       ClaudeOAuthQuota.officialEndpointAllowed(environment: ["ANTHROPIC_BASE_URL": "  "]))
        reporter.check("第三方网关、非 HTTPS、非标准端口一律跳过",
                       !ClaudeOAuthQuota.officialEndpointAllowed(environment: ["ANTHROPIC_BASE_URL": "https://gateway.example.com"]) &&
                       !ClaudeOAuthQuota.officialEndpointAllowed(environment: ["ANTHROPIC_API_BASE_URL": "http://api.anthropic.com"]) &&
                       !ClaudeOAuthQuota.officialEndpointAllowed(environment: ["ANTHROPIC_BASE_URL": "https://api.anthropic.com:8443"]))
    }

    // MARK: 模块 2：状态机（节流 / 退避 / lastGood）

    /// 可控时钟 + 计数桩。所有状态用锁保护（传输闭包在 actor 之外的执行器上运行）。
    fileprivate final class Harness: @unchecked Sendable {
        private let lock = NSLock()
        private var clock: Date
        private var replies: [Result<(Int, [String: String], Data), URLError>] = []
        private var reads = 0
        private var resets = 0
        private var sent: [URLRequest] = []
        private var flags: (enabled: Bool, environment: [String: String], token: String?) =
            (true, [:], ClaudeQuotaReliabilitySelfTests.syntheticToken)

        init(now: Date) { clock = now }
        var now: Date { lock.withLock { clock } }
        var tokenReads: Int { lock.withLock { reads } }
        var keychainResets: Int { lock.withLock { resets } }
        var requests: [URLRequest] { lock.withLock { sent } }
        var enabled: Bool {
            get { lock.withLock { flags.enabled } }
            set { lock.withLock { flags.enabled = newValue } }
        }
        var environment: [String: String] {
            get { lock.withLock { flags.environment } }
            set { lock.withLock { flags.environment = newValue } }
        }
        var token: String? {
            get { lock.withLock { flags.token } }
            set { lock.withLock { flags.token = newValue } }
        }
        func advance(_ seconds: TimeInterval) { lock.withLock { clock = clock.addingTimeInterval(seconds) } }
        func queue(_ status: Int, headers: [String: String] = [:], body: Data = Data()) {
            lock.withLock { replies.append(.success((status, headers, body))) }
        }
        func queueFailure() { lock.withLock { replies.append(.failure(URLError(.timedOut))) } }

        func dependencies() -> ClaudeOAuthQuotaClient.Dependencies {
            .init(isEnabled: { self.enabled }, environment: { self.environment },
                  accessToken: { _ in
                      self.lock.withLock { self.reads += 1 }
                      return self.token
                  },
                  transport: { request in
                      let reply: Result<(Int, [String: String], Data), URLError> = self.lock.withLock {
                          self.sent.append(request)
                          return self.replies.isEmpty ? .failure(URLError(.notConnectedToInternet)) : self.replies.removeFirst()
                      }
                      let (status, headers, body) = try reply.get()
                      return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
                  },
                  now: { self.now },
                  resetKeychainBackoff: { self.lock.withLock { self.resets += 1 } })
        }
    }

    private static func testActiveClient(_ reporter: TestReporter) {
        reporter.group("Claude 后台刷新 · 开关、5 分钟节流、429 退避与 lastGood 兜底（离线）")
        let start = Date(timeIntervalSince1970: TimeInterval(now))

        // 开关关闭：0 次凭据读取、0 次网络调用；组合入口直接返回被动卡片。
        let off = Harness(now: start)
        off.enabled = false
        let offClient = ClaudeOAuthQuotaClient(dependencies: off.dependencies())
        let passive = LocalQuota.claudeCard(from: [receipt(age: 5, weekly: 70)].compactMap { $0 }, now: now, metric: .allModels)
        let offCard = blocking { await offClient.card(force: true) }
        let offCombined = blocking { await LocalQuota.readClaudeCombined(metric: .allModels, force: true, enabled: false,
                                                                          client: offClient, passive: { passive }) }
        reporter.check("开关关闭时 0 次凭据读取与 0 次网络调用", offCard == nil && off.tokenReads == 0 && off.requests.isEmpty)
        reporter.equal("开关关闭时组合入口只返回被动读数", offCombined?.quotaSourceLabel, LocalQuota.claudeLabel)

        // 开启：解析五小时/七天窗口，生成确认读数。
        let h = Harness(now: start)
        let client = ClaudeOAuthQuotaClient(dependencies: h.dependencies())
        h.queue(200, body: usage(at: start))
        let first = blocking { await client.card(force: true) }
        reporter.equal("开关开启后解析 five_hour / seven_day", values(first), ["All models=68%", "Current session=97%"])
        reporter.check("主动读数是已确认的本机自动刷新卡片", first?.status == .ok && first?.confirmedAt == h.now &&
                       first?.reusedAt == nil && first?.quotaSourceLabel == ClaudeOAuthQuota.sourceLabel &&
                       first?.provider == ChromeTargetKind.claude.providerName)
        reporter.equal("首次刷新恰好 1 次凭据读取与 1 次网络请求", [h.tokenReads, h.requests.count], [1, 1])

        h.advance(299)
        let cached = blocking { await client.card() }
        reporter.equal("5 分钟 TTL 内重复刷新 0 次额外网络请求", h.requests.count, 1)
        reporter.equal("TTL 内凭据也不再读取", h.tokenReads, 1)
        reporter.check("TTL 内返回缓存的确认读数", cached?.status == .ok && values(cached) == values(first))

        // 429 + Retry-After：退避期内保留未过期的 lastGood，降级为 .warning 并带 reusedAt。
        h.advance(2)
        h.queue(429, headers: ["Retry-After": "120"])
        let limited = blocking { await client.card() }
        reporter.check("429 时返回沿用的 lastGood（不闪回 —）", limited?.status == .warning && limited?.reusedAt == start &&
                       limited?.confirmedAt == nil && values(limited) == values(first))
        reporter.equal("沿用读数在界面上显示上次读取时间", limited.flatMap(QuotaDisplay.source),
                       L("source.previousAt", QuotaDisplay.date(start, timeOnly: true)))
        h.advance(60)
        _ = blocking { await client.card(force: true) }
        reporter.equal("Retry-After 退避期间即使强制刷新也不联网", h.requests.count, 2)
        h.advance(61)
        h.queue(429)
        _ = blocking { await client.card() }
        reporter.equal("退避结束后才再次请求", h.requests.count, 3)
        // 连续 429 共用一个计数：第 1 次带 Retry-After，第 2 次无头 → 台阶[1] = 120 秒，第 3 次 → 240 秒。
        h.advance(119)
        _ = blocking { await client.card() }
        reporter.equal("连续第 2 次 429（无 Retry-After）后 120 秒内不请求", h.requests.count, 3)
        h.advance(2)
        h.queue(429)
        _ = blocking { await client.card() }
        reporter.equal("120 秒后再次请求", h.requests.count, 4)
        h.advance(239)
        _ = blocking { await client.card() }
        reporter.equal("连续第 3 次 429 后按指数退避 240 秒内不请求", h.requests.count, 4)

        // 会话窗口跨过重置点后，沿用值只保留仍未过期的周窗口。
        h.advance(3_600)
        h.queueFailure()
        let partial = blocking { await client.card() }
        reporter.equal("网络失败时 lastGood 剔除已过重置点的会话窗口", values(partial), ["All models=68%"])
        h.advance(10)
        _ = blocking { await client.card() }
        reporter.equal("网络错误后 30 秒退避", h.requests.count, 5)
        h.advance(21)
        h.queue(200, body: usage(session: 10.0, weekly: 40.0, at: h.now))
        let recovered = blocking { await client.card() }
        reporter.check("恢复后返回新的确认读数", recovered?.status == .ok && values(recovered) == ["All models=60%", "Current session=90%"])

        // 关闭开关：立即清除缓存；再次打开后也不绕过 30 秒联网下限。
        h.enabled = false
        reporter.check("关闭开关立即返回 nil", blocking { await client.card() } == nil)
        h.enabled = true
        let reopened = blocking { await client.card(force: true) }
        reporter.check("关闭后缓存已清空，30 秒内重新打开不再联网", reopened == nil && h.requests.count == 6)

        // 令牌绝不进入卡片或 actor 存储。
        let texts = [first, limited, recovered].compactMap { $0 }.flatMap { card in
            [card.headline, card.note ?? ""] + card.details + card.progress.map { $0.detail ?? "" }
        }
        reporter.check("卡片文字不含任何令牌", !texts.contains { $0.contains(syntheticToken) })
        reporter.check("刷新状态机的存储属性里没有令牌",
                       !String(reflecting: Mirror(reflecting: client).children.map(\.value)).contains(syntheticToken))

        // 非官方端点、凭据不可用。
        let gateway = Harness(now: start)
        gateway.environment = ["ANTHROPIC_BASE_URL": "https://gateway.example.com"]
        let gatewayClient = ClaudeOAuthQuotaClient(dependencies: gateway.dependencies())
        reporter.check("非官方 ANTHROPIC_BASE_URL 自动跳过（不读凭据、不联网）",
                       blocking { await gatewayClient.card(force: true) } == nil && gateway.tokenReads == 0 && gateway.requests.isEmpty)
        let expired = Harness(now: start)
        expired.token = nil
        let expiredClient = ClaudeOAuthQuotaClient(dependencies: expired.dependencies())
        reporter.check("凭据过期或为 api 类型（加载器返回 nil）时不联网",
                       blocking { await expiredClient.card(force: true) } == nil && expired.tokenReads == 1 && expired.requests.isEmpty)

        // R1：凭据不可用（例如用户拒绝钥匙串）后，30 秒内后台不再读凭据；用户主动开启 / 一键检测时
        // 调 resetKeychainBackoff()，同时放开凭据来源的钥匙串暂停与客户端的凭据重试间隔，立即重试。
        let denied = Harness(now: start)
        denied.token = nil
        let deniedClient = ClaudeOAuthQuotaClient(dependencies: denied.dependencies())
        _ = blocking { await deniedClient.card(force: true) }
        denied.advance(10)
        _ = blocking { await deniedClient.card(force: true) }
        let readsWhileBlocked = denied.tokenReads
        blocking { await deniedClient.resetKeychainBackoff() }
        denied.token = syntheticToken
        denied.queue(200, body: usage(at: denied.now))
        let retried = blocking { await deniedClient.card(force: true) }
        reporter.equal("凭据不可用后 30 秒内后台不重复读取凭据", readsWhileBlocked, 1)
        reporter.check("用户主动重置后立即重读凭据并取得读数",
                       denied.keychainResets == 1 && denied.tokenReads == 2 && denied.requests.count == 1 && retried?.status == .ok)

        // 重置只放开凭据这一道闸：429 退避与联网下限不受影响，反复点击不能绕过服务端限流。
        let throttled = Harness(now: start)
        throttled.queue(429, headers: ["Retry-After": "600"])
        let throttledClient = ClaudeOAuthQuotaClient(dependencies: throttled.dependencies())
        _ = blocking { await throttledClient.card(force: true) }
        throttled.advance(60)
        blocking { await throttledClient.resetKeychainBackoff() }
        _ = blocking { await throttledClient.card(force: true) }
        reporter.check("重置钥匙串退避不会放开 429 退避", throttled.requests.count == 1 && throttled.tokenReads == 1)

        // 并发刷新共享同一个进行中的请求。
        let burst = Harness(now: start)
        burst.queue(200, body: usage(at: start))
        let burstClient = ClaudeOAuthQuotaClient(dependencies: burst.dependencies())
        let burstCount = blocking { () -> Int in
            async let a = burstClient.card()
            async let b = burstClient.card()
            async let c = burstClient.card()
            return [await a, await b, await c].compactMap { $0 }.count
        }
        reporter.check("三个并发刷新只联网一次且都拿到读数", burst.requests.count == 1 && burstCount == 3)

        // 全新客户端的首次无头 429：从 60 秒台阶开始；没有 lastGood 时如实返回 nil（不伪造读数）。
        let ladder = Harness(now: start)
        ladder.queue(429)
        let ladderClient = ClaudeOAuthQuotaClient(dependencies: ladder.dependencies())
        let firstLimited = blocking { await ladderClient.card(force: true) }
        ladder.advance(59)
        _ = blocking { await ladderClient.card(force: true) }
        let within = ladder.requests.count
        ladder.advance(2)
        ladder.queue(200, body: usage(at: ladder.now))
        let afterLadder = blocking { await ladderClient.card() }
        reporter.check("首次无头 429 退避 60 秒，且没有上次成功值时不伪造读数",
                       firstLimited == nil && within == 1 && ladder.requests.count == 2 && afterLadder?.status == .ok)
    }

    // MARK: 双通道融合

    private static func card(_ label: String, remaining: Double, reset: Int, active: Bool) -> QuotaCard {
        let progress = QuotaProgress(label: label, percent: remaining, valueText: "\(Int(remaining))%", detail: nil,
                                     displayResetAt: Date(timeIntervalSince1970: TimeInterval(reset)))
        return QuotaCard(provider: ChromeTargetKind.claude.providerName, headline: "", details: [],
                         status: active ? .ok : .warning, remainingUSD: nil, statusBarHint: nil, progress: [progress],
                         quotaSourceLabel: active ? ClaudeOAuthQuota.sourceLabel : LocalQuota.claudeLabel)
    }

    private static func testMerge(_ reporter: TestReporter) {
        reporter.group("Claude 双通道择优融合")
        let all = ClaudeStatusMetric.allModels.label
        let weekReset = now + 86_400
        let active70 = card(all, remaining: 70, reset: weekReset, active: true)
        let passive68 = card(all, remaining: 68, reset: weekReset + 30, active: false)
        reporter.equal("同周期被动消耗更深（68% vs 主动 3 分钟前缓存 70%）选 68%",
                       LocalQuota.mergeClaudeCards(active: active70, passive: passive68, metric: .allModels)?.progress.first?.valueText, "68%")
        let passive72 = card(all, remaining: 72, reset: weekReset, active: false)
        reporter.equal("同周期主动更低或相等时采用主动确认读数",
                       LocalQuota.mergeClaudeCards(active: active70, passive: passive72, metric: .allModels)?.quotaSourceLabel,
                       ClaudeOAuthQuota.sourceLabel)
        let fresh = card(all, remaining: 100, reset: now + 604_000, active: true)
        let oldCycle = card(all, remaining: 5, reset: now + 120, active: false)
        reporter.equal("跨重置点后主动拉回新周期 100%，旧被动停在旧周期时选主动",
                       LocalQuota.mergeClaudeCards(active: fresh, passive: oldCycle, metric: .allModels)?.progress.first?.valueText, "100%")
        reporter.equal("旧被动已过期（nil）时直接用主动",
                       LocalQuota.mergeClaudeCards(active: fresh, passive: nil, metric: .allModels)?.progress.first?.valueText, "100%")
        reporter.equal("被动处于更新的周期时整卡采用被动",
                       LocalQuota.mergeClaudeCards(active: oldCycle, passive: passive68, metric: .allModels)?.quotaSourceLabel,
                       LocalQuota.claudeLabel)
        reporter.check("两边都没有时返回 nil", LocalQuota.mergeClaudeCards(active: nil, passive: nil, metric: .allModels) == nil)
        let session = ClaudeStatusMetric.currentSession.label
        let activeSession = card(session, remaining: 90, reset: now + 3_600, active: true)
        reporter.equal("缺少共同指标时优先含关注指标的一方",
                       LocalQuota.mergeClaudeCards(active: activeSession, passive: passive68, metric: .allModels)?.quotaSourceLabel,
                       LocalQuota.claudeLabel)
        let merged = LocalQuota.mergeClaudeCards(active: active70, passive: passive68, metric: .allModels)
        reporter.equal("融合按整卡二选一，绝不拼接两边指标", merged?.progress.count, 1)

        // 端到端：组合入口 + 注入的离线客户端。
        let h = Harness(now: Date(timeIntervalSince1970: TimeInterval(now)))
        h.queue(200, body: usage(session: 1.0, weekly: 30.0, at: h.now))
        let client = ClaudeOAuthQuotaClient(dependencies: h.dependencies())
        let passive = LocalQuota.claudeCard(from: [receipt(age: 5, weekly: 68, session: 97)].compactMap { $0 }, now: now, metric: .allModels)
        let combined = blocking { await LocalQuota.readClaudeCombined(metric: .allModels, force: true, enabled: true,
                                                                       client: client, passive: { passive }) }
        reporter.equal("开关开启时组合入口在同周期内选出消耗更深的被动 68%", values(combined), ["All models=68%", "Current session=97%"])
        reporter.equal("组合入口确实取过一次主动读数", h.requests.count, 1)
    }

    // MARK: 设置页

    @MainActor private static func testSetupPane(_ reporter: TestReporter) {
        reporter.group("Claude 后台刷新 · 设置页开关与文案")
        let host = QuotaSettingsWindow(size: NSSize(width: 560, height: 660))
        var changes: [Bool] = []
        let setup = QuotaSetupWindow(host: host, verify: {}, openAccessibility: {},
                                     claudeBackgroundEnabled: false, setClaudeBackground: { changes.append($0) })
        host.selectTab(QuotaSetupWindow.tabTitle)
        setup.update(snapshot: nil, checking: false, installed: [.antigravity], trusted: false)
        guard let content = host.window?.contentView else { return reporter.check("设置窗口存在", false) }
        content.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let views = descendants(content)
        let controls = views.compactMap { $0 as? NSButton }
        let toggle = setup.claudeBackground
        reporter.check("额度来源页有后台刷新复选框且默认关闭",
                       toggle?.title == L("setup.claudeBackground") && toggle?.state == .off && controls.contains { $0 === toggle })
        reporter.check("560×660 窗口内所有文字与控件完整可见（当前界面语言）",
                       views.filter { ($0 is NSTextField || $0 is NSButton) && !$0.isHiddenOrHasHiddenAncestor }.allSatisfy {
                           content.bounds.contains(content.convert($0.bounds, from: $0))
                       })
        reporter.check("没有含“网页 / 登录”的按钮或开关", !controls.contains { $0.title.contains("网页") || $0.title.contains("登录") })
        toggle?.performClick(nil)
        toggle?.performClick(nil)
        reporter.equal("勾选与取消分别回调开启与关闭", changes, [true, false])

        let keys = ["setup.claudeBackground", "setup.localHint", "source.claudeActive"]
        let banned = ["OAuth", "API", "JSON", "Keychain", "429", "token", "Token"]
        for language in [AppLanguage.english, .simplifiedChinese] {
            let catalog = AppLocalization(language: language)
            let copy = keys.map { catalog.text($0) }
            reporter.check("\(language.rawValue) 新文案已收录且不泄漏技术术语",
                           zip(keys, copy).allSatisfy { $0 != $1 } && copy.allSatisfy { text in !banned.contains { text.contains($0) } })
            reporter.check("\(language.rawValue) 开关标题不含“网页 / 登录”、不含 Emoji",
                           !copy[0].contains("网页") && !copy[0].contains("登录") &&
                           !copy[0].unicodeScalars.contains { $0.properties.isEmojiPresentation })
        }
        reporter.equal("中文开关标题", AppLocalization(language: .simplifiedChinese).text("setup.claudeBackground"), "后台主动刷新 Claude 额度")
        reporter.equal("英文开关标题", AppLocalization(language: .english).text("setup.claudeBackground"), "Refresh Claude quota in the background")
        reporter.equal("中文来源标签", AppLocalization(language: .simplifiedChinese).text("source.claudeActive"), "本机 · 自动刷新")
        reporter.equal("英文来源标签", AppLocalization(language: .english).text("source.claudeActive"), "Local · Auto-refresh")
        let active = ClaudeOAuthQuota.card(windows: [.init(label: "All models", remaining: 68, resetsAt: Date().addingTimeInterval(3_600))],
                                           fetchedAt: Date(), now: Date(), reused: false)
        reporter.equal("主动卡片来源显示为本机自动刷新", active.flatMap(QuotaDisplay.source), L("source.claudeActive"))
        reporter.equal("设置页把主动读数标为已读到的来源",
                       QuotaSetupWindow.quotaStatus(for: QuotaRailProvider.claude.key, in: active.map { Snapshot(updatedAt: Date(), cards: [$0]) }),
                       L("source.claudeActive"))
    }
}
