import AppKit

/// v1.1.0「Gemini + Claude 双核」状态栏与 Antigravity Gemini 4 分组识别的离线合成自测。
///
/// 职责边界：只用内存中构造的合成卡片与合成 CLI JSON，经由生产代码路径
/// （`AntigravityCLIQuota.parse`、`Snapshot.statusTitle/statusMood/twoRowValues`、
/// `AppDelegate.makeSplitStatusImage`、`QuotaDisplay`、`StatusDisplayMode.menuTitle(using:)`）断言结果。
/// 不启动 CLI 子进程、不访问网络、不读 Keychain / `.env` / 真实账户，也不读写真实 `UserDefaults`。
/// 双语断言显式构造英文与简体中文 `AppLocalization`（读取已打包 app 内的两份词表），
/// 因此在 `make test` 的 en 与 zh-Hans 两个 `--self-test` 进程里都得到相同的结论。
enum GeminiStatusSelfTests {
    @MainActor static func run(_ reporter: TestReporter) {
        testGeminiFamily(reporter)
        testDualStatusModes(reporter)
        testLowestWithGemini(reporter)
        testBilingual(reporter)
    }

    // MARK: - 合成数据

    /// 合成的 `agy usage --json` 输出：三个 Gemini 4 档位 + 一个 Claude/GPT 组。
    /// 比例都选二进制可精确表示的值，使 `valueText` 恒为整数或一位小数，断言不受浮点尾数影响。
    /// Gemini 家族中最紧的是 Hydrogen 每周 50%；Claude/GPT 组的五小时 0% 用来证明不会被借用。
    static let ultraUsage = """
    {"status":"SUCCESS","num_turns":0,"conversation_id":"","command":{"name":"usage","data":{"groups":[
      {"name":"Gemini 4 Carbon","buckets":[
          {"id":"carbon-5h","window":"5h","remaining_fraction":0.875,"reset_time":"2026-12-08T07:00:00Z"},
          {"id":"carbon-week","window":"weekly","remaining_fraction":0.625,"reset_time":"2026-12-13T00:00:00Z"}]},
      {"name":"Gemini 4 Neon","buckets":[{"id":"neon-5h","window":"5h","remaining_fraction":0.75}]},
      {"name":"Gemini 4 Hydrogen","buckets":[
          {"id":"hydrogen-week","window":"weekly","remaining_fraction":0.5,"reset_time":"2026-12-13T00:00:00.250Z"}]},
      {"name":"Claude and GPT models","buckets":[{"id":"claude-5h","window":"5h","remaining_fraction":0}]}
    ]}}}
    """

    static func card(_ provider: String, _ label: String, _ percent: Double, status: StatusLevel = .ok) -> QuotaCard {
        QuotaCard(provider: provider, headline: "Synthetic", details: [], status: status, remainingUSD: nil,
                  statusBarHint: nil, progress: [.init(label: label, percent: percent, valueText: "\(percent)%", detail: nil)])
    }

    static func claude(_ percent: Double) -> QuotaCard {
        card(QuotaRailProvider.claude.key, ClaudeStatusMetric.allModels.label, percent)
    }

    static func codex(_ percent: Double) -> QuotaCard {
        card(QuotaRailProvider.codex.key, CodexStatusMetric.weekly.label, percent)
    }

    static func gemini(_ label: String, _ percent: Double) -> QuotaCard {
        card(AntigravityQuota.cardKey, label, percent)
    }

    static func title(_ cards: [QuotaCard], _ mode: StatusDisplayMode) -> String {
        Snapshot(updatedAt: Date(), cards: cards).statusTitle(mode: mode, codexMetric: .weekly, claudeMetric: .allModels)
    }

    static func mood(_ cards: [QuotaCard], _ mode: StatusDisplayMode) -> QuotaMood {
        Snapshot(updatedAt: Date(), cards: cards).statusMood(mode: mode, codexMetric: .weekly, claudeMetric: .allModels)
    }

    // MARK: - 分组识别

    private static func testGeminiFamily(_ reporter: TestReporter) {
        reporter.group("v1.1.0 · Antigravity Gemini 4 分组识别（保留原始 label）")
        typealias Family = AntigravityGeminiFamily
        reporter.equal("识别 Carbon / Neon / Hydrogen 三个档位（大小写与空白不敏感、版本号可选）",
                       ["Gemini 4 Carbon", "gemini  4  NEON", "Gemini Hydrogen", "Gemini 4.5 Neon"].map(Family.tier(groupTitle:)),
                       [.carbon, .neon, .hydrogen, .neon])
        reporter.check("档位词后另有文字或整组标题都不是档位",
                       Family.tier(groupTitle: "Gemini 4 Carbon Credits") == nil && Family.tier(groupTitle: "Gemini Models") == nil)
        reporter.check("Gemini Models / Gemini 模型 / 折叠后的 Gemini / 其他 Gemini 组名都属于 Gemini 家族",
                       ["Gemini Models", "Gemini 模型", "Gemini", "Gemini 4 Argon", "Gemini 4 Carbon"]
                           .allSatisfy(Family.contains(groupTitle:)))
        reporter.check("Claude/GPT、Antigravity Claude 与无关组名不属于 Gemini 家族",
                       !["Claude/GPT", "Claude and GPT models", "Claude Opus 5.5", "Future group", "Geminix", ""]
                           .contains(where: Family.contains(groupTitle:)))
        reporter.check("只认解析层产出的五小时 / 每周窗口，其他形状不归属",
                       Family.contains(metricLabel: "Gemini 4 Carbon · 五小时")
                       && !Family.contains(metricLabel: "Gemini 4 Carbon · 每月")
                       && !Family.contains(metricLabel: "Gemini 4 Carbon"))

        let parsed = AntigravityCLIQuota.parse(Data(ultraUsage.utf8))
        reporter.equal("CLI 原样保留 Gemini 4 档位组名，Claude/GPT 组仍折叠为既有名称",
                       parsed?.progress.map(\.label),
                       ["Gemini 4 Carbon · 五小时", "Gemini 4 Carbon · 每周", "Gemini 4 Neon · 五小时",
                        "Gemini 4 Hydrogen · 每周", "Claude/GPT · 五小时"])
        reporter.equal("诊断标注追加在原始标签之后，非 Gemini 为空",
                       parsed?.progress.map { Family.diagnosticTag(metricLabel: $0.label) },
                       [" [Gemini · Carbon]", " [Gemini · Carbon]", " [Gemini · Neon]", " [Gemini · Hydrogen]", ""])
        let legacy = AntigravityCLIQuota.parse(Data("""
        {"status":"SUCCESS","num_turns":0,"conversation_id":"","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[{"id":"w","window":"weekly","remaining_fraction":0.25}]}]}}}
        """.utf8))
        reporter.check("旧版 Gemini Models 整组仍折叠为 Gemini 且被认作 Gemini（旧偏好不失配）",
                       legacy?.progress.map(\.label) == ["Gemini · 每周"]
                       && legacy.map { Snapshot(updatedAt: Date(), cards: [$0]).geminiStatusProgress?.label } == "Gemini · 每周")
    }

    // MARK: - 双核 G/C 与只显示 Gemini

    @MainActor private static func testDualStatusModes(_ reporter: TestReporter) {
        reporter.group("v1.1.0 · 状态栏 Dual G/C 渲染与只显示 Gemini")
        guard let antigravity = AntigravityCLIQuota.parse(Data(ultraUsage.utf8)) else {
            reporter.check("合成 Ultra 5x CLI 输出可解析", false)
            return
        }
        let cards = [claude(72), codex(68), antigravity]
        let snapshot = Snapshot(updatedAt: Date(), cards: cards)
        reporter.equal("Gemini 取家族内未舍入最低的一项，不借 Claude/GPT 组的 0%",
                       snapshot.geminiStatusProgress?.label, "Gemini 4 Hydrogen · 每周")
        reporter.equal("双行 G/C 标题：G=Gemini，C=Claude", title(cards, .geminiClaudeSplit), "G 50% · C 72%")
        reporter.equal("只显示 Gemini", title(cards, .antigravity), "G 50%")
        reporter.equal("旧双行 A/C 不受 Gemini 影响", title(cards, .split), "A 72% · C 68%")
        let rows = snapshot.twoRowValues(mode: .geminiClaudeSplit, codexMetric: .weekly, claudeMetric: .allModels)
        reporter.check("G/C 双行图片的上下行依次为 Gemini、Claude",
                       rows?.map(\.prefix) == ["G", "C"] && rows?.map(\.value) == ["50%", "72%"])
        let legacyRows = snapshot.twoRowValues(mode: .split, codexMetric: .weekly, claudeMetric: .allModels)
        reporter.check("A/C 双行图片保持 Claude、Codex 顺序",
                       legacyRows?.map(\.prefix) == ["A", "C"] && legacyRows?.map(\.value) == ["72%", "68%"])
        reporter.check("单行档位不走双行图片",
                       [.lowest, .claude, .antigravity, .codex].allSatisfy {
                           snapshot.twoRowValues(mode: $0, codexMetric: .weekly, claudeMetric: .allModels) == nil
                       })
        reporter.check("只有两档使用双行图片", StatusDisplayMode.allCases.filter(\.isTwoRow) == [.split, .geminiClaudeSplit])
        reporter.check("固定显示 Gemini 的只有 G/C 与只显示 Gemini 两档",
                       StatusDisplayMode.allCases.filter(\.showsGemini) == [.geminiClaudeSplit, .antigravity])

        let image = AppDelegate.makeSplitStatusImage(mood: .steady, rows: rows ?? [])
        let missing = AppDelegate.makeSplitStatusImage(mood: .unknown, rows: [("G", nil), ("C", nil)])
        let wide = AppDelegate.makeSplitStatusImage(mood: .steady, rows: [("G", "14,779.25 cr"), ("C", "72%")])
        reporter.check("双行图片高度固定 22pt、最小宽度 63pt（含缺值 --）",
                       image.size == NSSize(width: 63, height: 22) && missing.size == NSSize(width: 63, height: 22))
        reporter.check("任一行更宽时图片按较宽一行加宽（不裁掉第一行）", wide.size.width > 63)
        reporter.check("双行图片可实际绘制出位图", image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)

        reporter.equal("G/C 情绪取两者较低（50% → 正常）", mood(cards, .geminiClaudeSplit), .steady)
        reporter.equal("只显示 Gemini 的情绪只看 Gemini", mood([claude(5), antigravity], .antigravity), .steady)

        let noGemini = [claude(72), codex(68)]
        reporter.equal("未读到 Gemini 时 G 行显示 --，不显示 0%", title(noGemini, .geminiClaudeSplit), "G -- · C 72%")
        reporter.equal("未读到 Gemini 时只显示 Gemini 退回 AI", title(noGemini, .antigravity), "AI")
        reporter.equal("未读到 Gemini 且有错误卡片时显示 AI !",
                       title(noGemini + [card("Claude 网页额度", "Current session", 10, status: .error)], .antigravity), "AI !")
        reporter.equal("未读到 Gemini 时只显示 Gemini 的情绪为未知", mood(noGemini, .antigravity), .unknown)
        let onlyClaudeGroup = [claude(72), gemini("Claude/GPT · 五小时", 0)]
        reporter.equal("Antigravity 只有 Claude/GPT 组时 G 仍为 --（不借组）",
                       title(onlyClaudeGroup, .geminiClaudeSplit), "G -- · C 72%")
        let previous = AntigravityQuota.previous(antigravity)
        reporter.equal("刷新失败沿用上次读数时 Gemini 仍可显示且不触发 AI !",
                       title([claude(72), previous], .antigravity), "G 50%")
    }

    // MARK: - 最低额度含 Gemini

    private static func testLowestWithGemini(_ reporter: TestReporter) {
        reporter.group("v1.1.0 · 最低额度纳入 Gemini 原始百分比（0% 与正数舍入平局）")
        let geminiZero = gemini("Gemini 4 Carbon · 五小时", 0)
        let geminiTiny = gemini("Gemini 4 Carbon · 五小时", 0.4)
        reporter.equal("Gemini 0% 对 Claude 0.4%（都显示 0%）：原始值更低的 Gemini 胜出",
                       title([claude(0.4), codex(68), geminiZero], .lowest), "AI G 0%")
        reporter.equal("Gemini 0.4% 对 Claude 0%：Claude 胜出",
                       title([claude(0), codex(68), geminiTiny], .lowest), "AI A 0%")
        reporter.equal("原始值完全相等时按 A → C → G 固定顺序取第一项",
                       title([claude(0), codex(68), geminiZero], .lowest), "AI A 0%")
        reporter.equal("Gemini 更充足时不抢占最低项", title([claude(72), codex(68), gemini("Gemini · 每周", 100)], .lowest),
                       "AI C 68%")
        reporter.equal("没有 Antigravity 卡片时与旧版逐字相同", title([claude(0.4), codex(68)], .lowest), "AI A 0%")
        reporter.equal("只有 Gemini 时最低额度也能显示", title([geminiTiny], .lowest), "AI G 0%")
        reporter.equal("最低额度的情绪纳入 Gemini 0%", mood([claude(72), codex(68), geminiZero], .lowest), .urgent)
        reporter.equal("Claude/GPT 组的 0% 不参与最低额度",
                       title([claude(72), codex(68), gemini("Claude/GPT · 五小时", 0)], .lowest), "AI C 68%")
    }

    // MARK: - 中英双语

    private static func testBilingual(_ reporter: TestReporter) {
        reporter.group("v1.1.0 · 中英双语切换（新增档位与 Gemini 进度文案）")
        let en = AppLocalization(language: .english)
        let zh = AppLocalization(language: .simplifiedChinese)
        reporter.equal("英文档位名", [StatusDisplayMode.geminiClaudeSplit, .antigravity].map { $0.menuTitle(using: en) },
                       ["Dual G/C (Gemini/Claude)", "Gemini Only"])
        reporter.equal("中文档位名", [StatusDisplayMode.geminiClaudeSplit, .antigravity].map { $0.menuTitle(using: zh) },
                       ["双行 G/C (Gemini/Claude)", "只显示 Gemini"])
        reporter.check("每个档位在两种语言下都有已打包的唯一文案（不回落为词表键）",
                       [en, zh].allSatisfy { display in
                           let titles = StatusDisplayMode.allCases.map { $0.menuTitle(using: display) }
                           return Set(titles).count == titles.count && !titles.contains { $0.hasPrefix("menu.") }
                       })
        reporter.check("持久化值：新旧档位都可从 rawValue 还原，未知值不还原（load 回退 .split）",
                       ["split", "geminiClaudeSplit", "lowest", "claude", "antigravity", "codex"]
                           .allSatisfy { StatusDisplayMode(rawValue: $0) != nil }
                       && StatusDisplayMode(rawValue: "bogus") == nil)
        reporter.equal("英文窗口后缀翻译，组名保持官方原文",
                       ["Gemini 4 Carbon · 五小时", "Gemini 4 Hydrogen · 每周"].map { QuotaDisplay.metric($0, using: en) },
                       ["Gemini 4 Carbon · 5 hours", "Gemini 4 Hydrogen · Weekly"])
        reporter.equal("中文窗口后缀", QuotaDisplay.metric("Gemini 4 Hydrogen · 每周", using: zh), "Gemini 4 Hydrogen · 每周")

        guard let hydrogen = AntigravityCLIQuota.parse(Data(ultraUsage.utf8))
                .flatMap({ Snapshot(updatedAt: Date(), cards: [$0]).geminiStatusProgress }),
              let reset = hydrogen.displayResetAt else {
            reporter.check("合成 Hydrogen 读数带结构化重置时刻", false)
            return
        }
        reporter.equal("英文悬停提示：组名 · 窗口 数值 · 重置时刻",
                       QuotaDisplay.geminiStatusDetail(hydrogen, using: en),
                       "Gemini 4 Hydrogen · Weekly 50% · Resets \(QuotaDisplay.date(reset, using: en))")
        reporter.equal("中文悬停提示：组名 · 窗口 数值 · 重置时刻",
                       QuotaDisplay.geminiStatusDetail(hydrogen, using: zh),
                       "Gemini 4 Hydrogen · 每周 50% · 重置 \(QuotaDisplay.date(reset, using: zh))")
        reporter.check("两种语言的重置时刻按各自地区格式化",
                       QuotaDisplay.date(reset, using: en) != QuotaDisplay.date(reset, using: zh))
        let desktop = QuotaProgress(label: "Gemini · 五小时", percent: 87, valueText: "87%", detail: "2 小时 18 分钟后刷新")
        reporter.equal("桌面读数无结构化时刻时沿用官方倒计时原文",
                       QuotaDisplay.geminiStatusDetail(desktop, using: en), "Gemini · 5 hours 87% · 2 小时 18 分钟后刷新")
        let bare = QuotaProgress(label: "Gemini · 每周", percent: 40, valueText: "40%", detail: nil)
        reporter.equal("没有任何重置信息时省略整段，不编造时间",
                       QuotaDisplay.geminiStatusDetail(bare, using: zh), "Gemini · 每周 40%")
    }
}
