import AppKit

/// v1.1.0「Antigravity 本机每日 Token 用量趋势」离线合成自测，接入 `--self-test`。
///
/// 职责边界：
/// - 只在本进程自建的 `/private/tmp/tokenviewer-antigravity-selftest-<UUID>`（权限 0700）里
///   造一棵仿真的 brain 目录树，结束时整棵删除。之所以不用 `NSTemporaryDirectory()`：
///   它位于 `/var/folders/...`，而 `/var` 本身是符号链接，`HistoryLocalFiles.openRoot`
///   会按设计拒绝任何带链接的根路径。
/// - 绝不打开真实的 `~/.gemini`、`~/.claude`、`~/.codex`，不联网，不读 Keychain / `.env`。
/// - 所有断言都走生产路径：`HistoryLocalReader.scan` → `HistoryLocalFiles.catalog`（目录剪枝）
///   → `HistoryLocalRecordGate`（词法门）→ `HistoryLocalProjection.decode`（投影）→ 日聚合；
///   界面断言直接构造生产用的 `PenQuotaView` 与 `UsageTrendController`。
/// - 读取器使用冻结时钟（恒为 0），协作截止时间永远不会到，结果与机器快慢无关。
enum AntigravityUsageTrendSelfTests {
    // MARK: - 合成数据

    /// 规范小写会话 UUID。A、B 两个会话都含 `step_index = 1`，用来证明去重键带会话命名空间。
    static let conversationA = "0a1b2c3d-4e5f-4a6b-8c7d-00000000000a"
    static let conversationB = "0a1b2c3d-4e5f-4a6b-8c7d-00000000000b"
    static let conversationC = "0a1b2c3d-4e5f-4a6b-8c7d-00000000000c"
    static let conversationD = "0a1b2c3d-4e5f-4a6b-8c7d-00000000000d"
    /// 大写形式的“非规范”会话目录。必须是一个与 A–D 都不同的 UUID：macOS 默认的 APFS
    /// 大小写不敏感，若直接用 `conversationA.uppercased()` 建目录，实际写进的是 A 自己的
    /// 目录，会把 A 的 transcript 覆盖掉。
    static let conversationUpper = "0A1B2C3D-4E5F-4A6B-8C7D-0000000000EE"
    /// 无关的 `steps/<N>/output.txt` 目录数量，刻意超过 3,000 且远超 2,048 的枚举预算。
    static let irrelevantSteps = 3_072

    private static let iso = ISO8601DateFormatter()
    static let now = iso.date(from: "2026-12-08T12:00:00Z")!
    static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }()
    static let dec07 = calendar.startOfDay(for: iso.date(from: "2026-12-07T12:00:00Z")!)
    static let dec08 = calendar.startOfDay(for: iso.date(from: "2026-12-08T00:00:00Z")!)

    /// 生成一行 Antigravity transcript。`extra` 原样拼到对象末尾，用来放计数字段与模型。
    static func line(_ type: String, step: String, status: String = "DONE",
                     at time: String = "2026-12-07T14:46:32Z", _ extra: String = "") -> String {
        #"{"type":"\#(type)","status":"\#(status)","step_index":\#(step),"created_at":"\#(time)"\#(extra)}"#
    }

    /// 会话 A：cache_read 远大于 input 的真实比例；CHECKPOINT 缺省 model；
    /// 以及必须被安静忽略的 USER_INPUT / GENERIC / 非 DONE / 尚未计费行。
    static let plannerA = line("PLANNER_RESPONSE", step: "1",
                               #","model":"gemini-4-carbon-medium","input_tokens":120,"output_tokens":30,"cache_read_tokens":4800"#)
    static let transcriptA = [
        line("USER_INPUT", step: "0", at: "2026-12-07T14:46:00Z"),
        plannerA,
        plannerA, // 同一会话重复写入同一行：必须幂等，只算一次。
        line("CHECKPOINT", step: "2", at: "2026-12-07T15:00:00Z",
             #","input_tokens":900,"output_tokens":200,"cache_read_tokens":0"#),
        line("PLANNER_RESPONSE", step: "3", status: "RUNNING", at: "2026-12-07T15:01:00Z",
             #","model":"gemini-4-carbon-medium","input_tokens":7,"output_tokens":7"#),
        line("GENERIC", step: "4", at: "2026-12-07T15:02:00Z", #","input_tokens":70000,"output_tokens":1"#),
        line("PLANNER_RESPONSE", step: "5", at: "2026-12-07T15:03:00Z", #","model":"gemini-4-carbon-medium""#)
    ]
    /// 同目录的完整副本：同一 step 1 被改成不同数值，另加一个只在副本里的步骤。
    /// 若读取器误读了它，会立刻表现为 conflictingID 或总量变化。
    static let transcriptFullA = [
        line("PLANNER_RESPONSE", step: "1", #","model":"gemini-4-carbon-medium","input_tokens":999999,"output_tokens":30"#),
        line("PLANNER_RESPONSE", step: "99", #","model":"gemini-4-carbon-medium","input_tokens":5,"output_tokens":5"#)
    ]
    /// 会话 B：同样有 step 1；cache_creation_tokens 计入总量；CHECKPOINT 的 model 显式为 null。
    static let transcriptB = [
        line("PLANNER_RESPONSE", step: "1", at: "2026-12-08T09:00:00Z",
             #","model":"gemini-4-carbon-medium","input_tokens":50,"output_tokens":10,"cache_read_tokens":200,"cache_creation_tokens":40"#),
        line("CHECKPOINT", step: "2", at: "2026-12-08T09:30:00Z",
             #","model":null,"input_tokens":400,"output_tokens":100"#)
    ]
    // 期望值（全部按互斥分量直接相加）：
    // 12-07：carbon 120+30+4800 = 4950；未标注模型 900+200+0 = 1100；合计 6050。
    // 12-08：carbon 50+10+200+40 = 300；未标注模型 400+100 = 500；合计 800。

    // MARK: - 入口

    @MainActor static func run(_ reporter: TestReporter) {
        testPathContract(reporter)
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("tokenviewer-antigravity-selftest-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            reporter.check("Antigravity 趋势：创建隔离临时目录", false, "\(error)")
            return
        }
        defer { try? FileManager.default.removeItem(at: base) }
        do {
            let brain = try makeBrain(in: base)
            testPruning(reporter, brain: brain)
            testIdentity(reporter, brain: brain, base: base)
            testAggregation(reporter, brain: brain, base: base)
        } catch {
            reporter.check("Antigravity 趋势：写入合成 brain 目录", false, "\(error)")
        }
        testPenLayout(reporter)
    }

    // MARK: - 夹具

    private static func write(_ lines: [String], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    private static func transcript(_ root: URL, _ conversation: String, full: Bool = false) -> URL {
        root.appendingPathComponent(conversation, isDirectory: true)
            .appendingPathComponent(".system_generated/logs/" + (full ? "transcript_full.jsonl" : "transcript.jsonl"))
    }

    /// 仿真 brain 根：两个合法会话 + 大量必须被剪掉的无关条目。
    private static func makeBrain(in base: URL) throws -> URL {
        let brain = base.appendingPathComponent("brain", isDirectory: true)
        let fm = FileManager.default
        try write(transcriptA, to: transcript(brain, conversationA))
        try write(transcriptFullA, to: transcript(brain, conversationA, full: true))
        try write(transcriptB, to: transcript(brain, conversationB))
        let sessionA = brain.appendingPathComponent(conversationA, isDirectory: true)
        // 3,072 个 steps/<N>/output.txt：若被遍历，单这一项就是 6,000+ 条目。
        let steps = sessionA.appendingPathComponent(".system_generated/steps", isDirectory: true)
        for index in 0..<irrelevantSteps {
            let dir = steps.appendingPathComponent(String(index), isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("step output\n".utf8).write(to: dir.appendingPathComponent("output.txt"))
        }
        // 无关目录中的 .jsonl、符号链接：被剪掉的目录里出现什么都不应影响覆盖度判断。
        try write([plannerA], to: sessionA.appendingPathComponent("scratch/notes.jsonl"))
        let sandbox = sessionA.appendingPathComponent("browser_sandbox", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: sandbox.appendingPathComponent("link").path, withDestinationPath: "/private/tmp")
        // 层级不对的 transcript、非规范 UUID（大写 / 非 UUID）目录下的 transcript：都不得计入。
        try write([plannerA], to: sessionA.appendingPathComponent("transcript.jsonl"))
        try write([plannerA], to: transcript(brain, conversationUpper))
        try write([plannerA], to: transcript(brain, "tempmediaStorage"))
        return brain
    }

    private static func admission(_ root: URL) -> HistoryLocalAdmission {
        .init(root: root.path, domain: "antigravity-local-brain-transcript-v1", format: .antigravityTranscriptV1)
    }

    /// 单次扫描：冻结时钟保证不会因机器慢而触发 passLimit。
    private static func scan(_ root: URL) -> HistoryLocalResult {
        var reader = HistoryLocalReader()
        return reader.scan(.admitted(admission(root)), now: now, calendar: calendar, clock: { 0 })
    }

    private static func dayTotals(_ result: HistoryLocalResult) -> [Date: Int64] {
        Dictionary(uniqueKeysWithValues: (result.snapshot?.days ?? []).map { ($0.start, $0.observedTokens) })
    }

    private static func modelTotals(_ result: HistoryLocalResult, _ day: Date) -> [String: Int64] {
        let models = result.snapshot?.days.first { $0.start == day }?.models ?? []
        return Dictionary(uniqueKeysWithValues: models.map { ($0.name ?? "(nil)", $0.counts.total) })
    }

    // MARK: - 1. 路径契约与目录剪枝

    private static func testPathContract(_ reporter: TestReporter) {
        reporter.group("v1.1.0 · Antigravity 趋势 · 路径契约（纯函数）")
        let a = conversationA
        reporter.equal("目录准入：仅 <uuid>、<uuid>/.system_generated、<uuid>/.system_generated/logs",
                       [a, a + "/.system_generated", a + "/.system_generated/logs"]
                           .map(HistoryLocalFormat.allowsAntigravityDirectory),
                       [true, true, true])
        reporter.equal("目录拒绝：steps / scratch / browser_sandbox / 第四层 / 空段 / 大写 / 非 UUID",
                       [a + "/.system_generated/steps", a + "/.system_generated/steps/12", a + "/scratch",
                        a + "/browser_sandbox", a + "/.system_generated/logs/deeper", a + "//.system_generated",
                        a + "/", "/" + a, a.uppercased(), "tempmediaStorage", "", String(a.dropLast())]
                           .map(HistoryLocalFormat.allowsAntigravityDirectory),
                       Array(repeating: false, count: 12))
        reporter.equal("文件准入：仅四段原始 transcript.jsonl，返回会话 UUID",
                       HistoryLocalFormat.originalAntigravityConversation(in: a + "/.system_generated/logs/transcript.jsonl"), a)
        reporter.check("文件拒绝：transcript_full、错误层级、大写 UUID、其它文件名",
                       [a + "/.system_generated/logs/transcript_full.jsonl", a + "/transcript.jsonl",
                        a.uppercased() + "/.system_generated/logs/transcript.jsonl",
                        a + "/.system_generated/logs/transcript.jsonl.bak", a + "/.system_generated/logs/other.jsonl",
                        "x/" + a + "/.system_generated/logs/transcript.jsonl"]
                           .allSatisfy { HistoryLocalFormat.originalAntigravityConversation(in: $0) == nil })
        reporter.check("统一 UUID 校验与 Codex rollout 文件名共用（小写规范形才通过）",
                       HistoryLocalFormat.isCanonicalLowercaseUUID(Array(a.utf8)) &&
                       !HistoryLocalFormat.isCanonicalLowercaseUUID(Array(a.uppercased().utf8)) &&
                       HistoryLocalFormat.originalCodexThread(in: "2026/12/03/rollout-2026-12-03T15-00-00-\(a).jsonl") == a)
        reporter.equal("provider 映射到 antigravity，与趋势来源 rawValue 对齐",
                       HistoryLocalFormat.antigravityTranscriptV1.provider.rawValue, UsageTrendSource.antigravity.rawValue)
    }

    private static func testPruning(_ reporter: TestReporter, brain: URL) {
        reporter.group("v1.1.0 · Antigravity 趋势 · 目录剪枝（\(irrelevantSteps) 个无关 steps 输出）")
        let result = scan(brain)
        reporter.check("不触发 enumerationLimited / omittedEntries / admissionRejected",
                       result.issues.isDisjoint(with: [.enumerationLimited, .omittedEntries, .admissionRejected]),
                       "issues=\(result.issues)")
        reporter.check("只枚举通往 transcript 的少量条目（远低于 2,048 预算）",
                       result.directoryEntries > 0 && result.directoryEntries < 64, "entries=\(result.directoryEntries)")
        reporter.equal("完整盘点后状态为 current", result.state, .current)
        reporter.check("transcript_full、scratch、错误层级与非规范目录均未计入（无冲突、总量不变）",
                       !result.issues.contains(.conflictingID) && dayTotals(result) == [dec07: 6050, dec08: 800],
                       "days=\(dayTotals(result))")
    }

    // MARK: - 2. 会话命名空间去重

    private static func testIdentity(_ reporter: TestReporter, brain: URL, base: URL) {
        reporter.group("v1.1.0 · Antigravity 趋势 · 去重键 = 会话 UUID : step_index")
        let both = scan(brain)
        reporter.check("A、B 两个会话各有 step_index = 1，均计入且无 conflictingID",
                       !both.issues.contains(.conflictingID) &&
                       modelTotals(both, dec07)["gemini-4-carbon-medium"] == 4950 &&
                       modelTotals(both, dec08)["gemini-4-carbon-medium"] == 300)
        reporter.check("同一会话重复写入同一行只计一次（幂等）",
                       modelTotals(both, dec07)["gemini-4-carbon-medium"] == 120 + 30 + 4800)
        let tampered = base.appendingPathComponent("tampered", isDirectory: true)
        let projection = HistoryLocalProjection()
        do {
            try write([plannerA, line("PLANNER_RESPONSE", step: "1",
                                       #","model":"gemini-4-carbon-medium","input_tokens":121,"output_tokens":30,"cache_read_tokens":4800"#)],
                      to: transcript(tampered, conversationC))
            let conflict = scan(tampered)
            reporter.check("同会话同 step_index 内容被篡改 → conflictingID，且不显示可疑小计",
                           conflict.issues.contains(.conflictingID) && dayTotals(conflict)[dec07] == nil,
                           "issues=\(conflict.issues) days=\(dayTotals(conflict))")
            let first = try projection.decode(Data(plannerA.utf8), format: .antigravityTranscriptV1, originalThread: conversationA)
            let second = try projection.decode(Data(plannerA.utf8), format: .antigravityTranscriptV1, originalThread: conversationB)
            reporter.check("同一行在不同会话下得到不同身份摘要",
                           first != nil && second != nil && first?.identity != second?.identity)
            reporter.check("缺少会话命名空间时不产生观测",
                           try projection.decode(Data(plannerA.utf8), format: .antigravityTranscriptV1, originalThread: nil) == nil &&
                           projection.decode(Data(plannerA.utf8), format: .antigravityTranscriptV1, originalThread: "") == nil)
        } catch {
            reporter.check("Antigravity 去重夹具", false, "\(error)")
        }
    }

    // MARK: - 3. 记录投影与日聚合

    private static func testAggregation(_ reporter: TestReporter, brain: URL, base: URL) {
        reporter.group("v1.1.0 · Antigravity 趋势 · PLANNER_RESPONSE + CHECKPOINT 日聚合")
        let result = scan(brain)
        reporter.equal("12-07 按模型：carbon 4,950（cache_read > input 直接相加），CHECKPOINT 缺省 model 归入未标注",
                       modelTotals(result, dec07), ["gemini-4-carbon-medium": 4950, "(nil)": 1100])
        reporter.equal("12-08 按模型：cache_creation 计入；CHECKPOINT model 为 null 同样归入未标注",
                       modelTotals(result, dec08), ["gemini-4-carbon-medium": 300, "(nil)": 500])
        reporter.check("非 DONE、GENERIC、USER_INPUT、尚未写入计数的步骤安静忽略（不记 invalidRecord）",
                       !result.issues.contains(.invalidRecord) && result.snapshot?.provider == .antigravity,
                       "issues=\(result.issues)")
        let projection = HistoryLocalProjection()
        let components = try? projection.decode(Data(plannerA.utf8), format: .antigravityTranscriptV1,
                                                originalThread: conversationA)?.event.counts
        reporter.check("分量互斥：input 120 / cacheRead 4800 原样保留，未做 Codex 式相减",
                       components?.input == 120 && components?.output == 30 && components?.cacheRead == 4800 &&
                       components?.cacheWrite == nil && components?.total == 4950)

        // 词法门：顶层计数与 step_index 只接受十进制非负 Int64；其它格式不受影响。
        let rejected = [
            line("PLANNER_RESPONSE", step: "1", #","model":"m","input_tokens":12.5,"output_tokens":1"#),
            line("PLANNER_RESPONSE", step: "2", #","model":"m","input_tokens":-3,"output_tokens":1"#),
            line("PLANNER_RESPONSE", step: "3", #","model":"m","input_tokens":"12","output_tokens":1"#),
            line("PLANNER_RESPONSE", step: "4", #","model":"m","input_tokens":1e3,"output_tokens":1"#),
            line("PLANNER_RESPONSE", step: "-1", #","model":"m","input_tokens":1,"output_tokens":1"#),
            line("PLANNER_RESPONSE", step: "1.5", #","model":"m","input_tokens":1,"output_tokens":1"#),
            line("PLANNER_RESPONSE", step: "6", #","model":"m","input_tokens":9223372036854775808,"output_tokens":1"#),
            line("PLANNER_RESPONSE", step: "7", #","model":"m","output_tokens":1"#), // 有计数却缺 input
            line("PLANNER_RESPONSE", step: "null", #","model":"m","input_tokens":1,"output_tokens":1"#), // 缺 step_index
            line("PLANNER_RESPONSE", step: "8", #","model":" padded ","input_tokens":1,"output_tokens":1"#)
        ]
        reporter.check("词法门与投影拒绝浮点、负数、字符串、指数、溢出、缺必需字段与非法模型名",
                       rejected.allSatisfy { row in
                           (try? projection.decode(Data(row.utf8), format: .antigravityTranscriptV1,
                                                   originalThread: conversationD)) == nil
                       })
        reporter.check("显式 null 计数仍可解析（null 表示缺项，不等于 0 也不算格式错误）",
                       (try? projection.decode(Data(line("CHECKPOINT", step: "9",
                                                         #","input_tokens":5,"output_tokens":6,"cache_read_tokens":null"#).utf8),
                                               format: .antigravityTranscriptV1, originalThread: conversationD))?
                           .event.counts.total == 11)
        let gate = base.appendingPathComponent("gate", isDirectory: true)
        do {
            try write(rejected + [line("PLANNER_RESPONSE", step: "10", at: "2026-12-08T10:00:00Z",
                                       #","model":"m","input_tokens":2,"output_tokens":3"#)],
                      to: transcript(gate, conversationD))
            let gated = scan(gate)
            reporter.check("坏行记 invalidRecord 且只累计合法行",
                           gated.issues.contains(.invalidRecord) && dayTotals(gated) == [dec08: 5],
                           "issues=\(gated.issues) days=\(dayTotals(gated))")
        } catch {
            reporter.check("Antigravity 词法门夹具", false, "\(error)")
        }
    }

    // MARK: - 4. 弹窗“用量”页 3 开关 2 列布局

    @MainActor private static func testPenLayout(_ reporter: TestReporter) {
        reporter.group("v1.1.0 · Antigravity 趋势 · 用量页 3 个来源开关（2 列折行）")
        let domain = "com.local.aiquotabar.selftest.antigravity.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: domain) else {
            reporter.check("隔离偏好域", false)
            return
        }
        defer { defaults.removePersistentDomain(forName: domain) }

        func mount(_ supported: Set<UsageTrendSource>) -> (PenQuotaView, [NSButton], NSView?) {
            let history = UsageHistorySession()
            let trend = UsageTrendController(defaults: defaults, supported: supported) { _, _, _, _ in nil }
            let view = PenQuotaView(snapshot: nil, page: .usage, style: .bars, installed: [],
                                    usageHistory: history, usageTrend: trend)
            let toggles = view.subviews.compactMap { $0 as? NSButton }
            return (view, toggles, view.subviews.first { $0 === history.view })
        }

        let (view, toggles, chart) = mount(Set(UsageTrendSource.allCases))
        reporter.equal("按来源顺序挂载 3 个原生开关", toggles.map(\.title), ["Claude Code", "Codex", "Antigravity"])
        reporter.check("全部开关右缘 ≤ 弹窗宽度 − 20pt 边距",
                       toggles.allSatisfy { $0.frame.minX >= 20 && $0.frame.maxX <= PenQuotaView.width - 20 })
        reporter.check("开关两两不重叠",
                       toggles.indices.allSatisfy { i in
                           toggles.indices.allSatisfy { j in i == j || !toggles[i].frame.intersects(toggles[j].frame) }
                       })
        reporter.equal("第 3 个开关折到第二行左列", toggles.last?.frame.origin, NSPoint(x: 20, y: 71))
        reporter.check("图表位于开关下方且底边 ≤ contentHeight",
                       chart.map { chart in
                           chart.frame.minY >= (toggles.map(\.frame.maxY).max() ?? 0) &&
                           chart.frame.minY == 47 + 52 && chart.frame.maxY <= PenQuotaView.contentHeight
                       } == true && view.frame.height == PenQuotaView.contentHeight,
                       "chart=\(String(describing: chart?.frame))")
        let (_, pair, pairChart) = mount([.claude, .codex])
        reporter.check("两个来源时仍为单行 28pt，与 v1.0.x 像素一致",
                       pair.map(\.frame.minY) == [47, 47] && pairChart?.frame.minY == 47 + 28)

        // 开关标题是产品名，不翻译；无障碍标签走词表，两种语言分别核对已打包文案。
        let en = AppLocalization(language: .english)
        let zh = AppLocalization(language: .simplifiedChinese)
        reporter.equal("英文无障碍标签", en.format("history.agents.optInSource", arguments: ["Antigravity"]),
                       "Read local Antigravity token usage")
        reporter.equal("中文无障碍标签", zh.format("history.agents.optInSource", arguments: ["Antigravity"]),
                       "读取 Antigravity 本机 Token 用量")
        reporter.equal("当前界面语言下的开关无障碍标签",
                       toggles.map { $0.accessibilityLabel() ?? "" },
                       UsageTrendSource.allCases.map { L("history.agents.optInSource", $0.title) })
        reporter.check("Antigravity 默认未勾选，偏好键为 usageTrend.enabled.antigravity",
                       toggles.last?.state == .off && UsageTrendSource.antigravity.preferenceKey == "usageTrend.enabled.antigravity" &&
                       defaults.object(forKey: UsageTrendSource.antigravity.preferenceKey) == nil)
    }
}
