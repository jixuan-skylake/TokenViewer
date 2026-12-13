import AppKit
import ApplicationServices
import Darwin
import Foundation
import Security

let appName = "TokenViewer"
// Visible branding can change; keep the original disk and lock namespace so
// this build upgrades the existing installation instead of creating a second.
private let storageName = "AIQuotaBar"
/// 0.2.14 / build 16：Chrome 读取改为按已验证 PID 定址的原生 Apple Events（ChromeInstances.swift / ChromeAppleEvents.swift / ChromeQuotaReader.swift）。
/// 0.2.15 / build 17：只做 Codex 额度页地址适配（`BrowserUsageTargets`）——默认地址改为 `/settings/usage?tab=overview`，
/// 旧的 `/codex/cloud/settings/analytics` 继续兼容；实例定址、逐事件身份、预算、稳定 ID、解析口径与节能行为都未改动。
/// 0.2.16 / build 18：只做 Claude 新中文用量页的解析兼容——`BrowserUsageParser` 的 Claude 口径与
/// `ChromePageScripts` 的 Claude 就绪探针改为同一条有界正则：新增前缀式「已使用 0%」，新中文标题「本周」
/// 精确映射既有内部标识 `All models`（用户已选的 allModels 档不受影响），「本周 Fable」是另一个栏目、
/// 不冒充总周额度。Codex 口径、实例定址、逐事件身份、预算、稳定 ID、节能行为与签名均未改动。
/// 　├ 正式整改 1/3（2026-10-11 独立审查）：标题到百分比之间取消「任意说明行 + 已知标题黑名单」，
/// 　│ 改成「空白 + 完整字面量白名单（已知说明 / 已知重置）」的定长槽位。修掉前导空白回溯绕过边界
/// 　│ （含 ICU/JSC 两端分叉）与任意说明行吞掉非法字段 / 未知标题两个洞；详见 `BrowserUsageParser`
/// 　│ 里的「Claude 用量契约」注释与 dist/CLAUDE-USAGE-R1-RESULT-20261011.md。版本号不变。
/// 0.2.17 / build 19：只修 Codex 中文倒计时**字段内部**的空白——2026-10-11 截图写成「6天15小时 后重置」，
/// 单位与「后重置」之间多了一处空白，0.2.16 要求两者相连，于是周额度字段两端一起失配（解析为空 + 探针 0）。
/// 现在数字 ↔ 单位 ↔「后重置」之间允许归一化空白（含 DOM 换行），字面量与数字位数不变；展示用重置压成单行。
/// Claude 口径、周额度其余判据、网址契约、实例定址、预算与节能行为均未改动。
/// 0.2.18 / build 20：只做 Claude 2026-10-26 新布局的局部兼容 + 一处错指标修复。
/// 　├ 解析 / 就绪两端（仍共用同一条正则与同一套归一化）只登记三处新写法：总周额度全称标题
/// 　│ 「每周限额 · 所有模型」（仍映射内部 `All models`，只放宽「·」分隔符两侧的空白）、中文复合倒计时
/// 　│ 「1小时 37 分钟后重置」（天 → 小时 → 分钟的合法降序，放宽只在词元边界）、星期简称「周一」；
/// 　│ 外加「标题之后」一个可选的图标白名单：首项 `U+E02A` 是 Root 真实页面实测的字符
/// 　│ （正式整改 1/3，初稿缺它导致真实页上总周额度只有标题没有数值），其余四个箭头是有限兼容。
/// 　│ 未登记的正文 / 字符一律 fail closed。
/// 　└ `Snapshot.claudeHint` 取消 `?? card.statusBarHint` 回退：选中的 Claude 指标无值时返回 nil、
/// 　  双行 A/C 模式显示 `--`（只显示 Claude / 最低额度两档维持既有的 `AI` / `AI !`），
/// 　  不再把别的指标的数当成它。Codex 的口径与回退行为一个字符都没改；
/// 　  网址契约、实例定址、逐事件身份、预算、稳定 ID、reload / 就绪等待与节能行为均未改动。
/// 0.2.19 / build 21：新增真实展开态图标 U+E027，保留 U+E02A；字段边界与缺值行为不变。
/// 0.2.20 / build 22：兼容 2026-12-02 实测周标题图标 U+F003，其余字段与权限不变。
let appVersion = "1.1.1"
private let keychainService = "AIQuotaBar"

struct AppConfig: Codable {
    struct MonthlyBudgetsUSD: Codable {
        var openAI: Double?
        var anthropic: Double?
    }

    struct Paths: Codable {
        var codexStateSQLite: String
        var claudeApplicationSupport: String
        var claudeProjects: String?
    }

    struct Sources: Codable {
        var openAICosts: Bool
        var anthropicCosts: Bool
        var codexLocalUsage: Bool
        var claudeDesktopPresence: Bool
        var chromeBrowserUsage: Bool?
        var claudeCodeLocalUsage: Bool?
    }

    var refreshIntervalSeconds: Double
    var monthlyBudgetsUSD: MonthlyBudgetsUSD
    var paths: Paths
    var sources: Sources
    var browserReloadBeforeRead: Bool?
    var browserReloadWaitSeconds: Double?
    var browserReloadTimeoutSeconds: Double?

    static let defaultValue = AppConfig(
        refreshIntervalSeconds: 300,
        monthlyBudgetsUSD: MonthlyBudgetsUSD(openAI: nil, anthropic: nil),
        paths: Paths(
            codexStateSQLite: "~/.codex/state_5.sqlite",
            claudeApplicationSupport: "~/Library/Application Support/Claude",
            claudeProjects: "~/.claude/projects"
        ),
        sources: Sources(
            openAICosts: false,
            anthropicCosts: false,
            codexLocalUsage: true,
            claudeDesktopPresence: false,
            chromeBrowserUsage: true,
            claudeCodeLocalUsage: true
        ),
        browserReloadBeforeRead: true,
        browserReloadWaitSeconds: 2,
        browserReloadTimeoutSeconds: 30
    )
}

enum StatusLevel: String, Codable {
    case ok
    case warning
    case unavailable
    case error

    var menuPrefix: String {
        switch self {
        case .ok: return "[OK]"
        case .warning: return "[WARN]"
        case .unavailable: return "[SETUP]"
        case .error: return "[ERR]"
        }
    }
}

struct QuotaProgress {
    let label: String
    let percent: Double
    let valueText: String
    let detail: String?
    // Typed dates for presentation only; detail retains source/CLI text.
    let displayResetAt: Date?
    let displayReceivedAt: Date?

    init(label: String, percent: Double, valueText: String, detail: String?,
         displayResetAt: Date? = nil, displayReceivedAt: Date? = nil) {
        self.label = label
        self.percent = percent
        self.valueText = valueText
        self.detail = detail
        self.displayResetAt = displayResetAt
        self.displayReceivedAt = displayReceivedAt
    }

    var clampedPercent: Double {
        min(100, max(0, percent))
    }
}

struct QuotaCard {
    let provider: String
    let headline: String
    let details: [String]
    let status: StatusLevel
    let remainingUSD: Double?
    let statusBarHint: String?

    let progress: [QuotaProgress]
    /// 只有满足新鲜值契约（reload 成功 + 就绪确认 + 读取成功 + 解析到额度）的网页卡片才有值；
    /// AppDelegate 的沿用逻辑只信任它，reload 失败 / 未就绪 / 看门狗 / 身份失效 / 权限失败的卡片永远为 nil。
    let confirmedAt: Date?
    /// Timestamp of a previously confirmed web result reused after a refresh
    /// failed. A new passive local receipt is never marked as reused.
    let reusedAt: Date?
    /// 面板在标题下方额外显示的一行（沿用上次成功值时说明本次失败原因，避免被进度条吞掉）。
    let note: String?
    /// Local subscription sources never seed or reuse webpage history.
    let quotaSourceLabel: String?
    /// A reported Codex credit balance, not dollars or a rate-limit percent.
    let codexCreditsBalance: Decimal?
    // Presentation provenance only; never used for collection or matching.
    let displayWallet: (receipt: DSHWalletReceipt, minutes: Int)?
    let displayKimiFailure: KimiCodeFailure?

    var codexCreditsText: String? {
        codexCreditsBalance.map { $0.formatted(.number.precision(.fractionLength(0...10))) + " Credits" }
    }

    /// Presentation only: unknown quota and positive quota rounded to zero
    /// must not switch units. Keep the original weekly metric for comparisons.
    var codexCreditsTakeover: Decimal? {
        guard provider == QuotaRailProvider.codex.key,
              progress.first(where: { $0.label == CodexStatusMetric.weekly.label })?.percent == 0,
              let balance = codexCreditsBalance, balance > 0 else { return nil }
        return balance
    }

    var codexSupplementalCreditsText: String? {
        codexCreditsTakeover == nil ? codexCreditsText : nil
    }

    var codexCompactCreditsText: String? {
        codexCreditsTakeover.map { balance in
            if balance < Decimal(sign: .plus, exponent: -2, significand: 1) { return "<0.01" }
            if balance >= 999_000_000_000_000 { return "999T+" }
            return balance.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))
                .locale(Locale(identifier: "en_US_POSIX")))
        }
    }

    var displayProvider: String {
        quotaSourceLabel != nil ? provider.replacingOccurrences(of: " 网页额度", with: " 订阅额度") : provider
    }

    init(
        provider: String,
        headline: String,
        details: [String],
        status: StatusLevel,
        remainingUSD: Double?,
        statusBarHint: String?,
        progress: [QuotaProgress] = [],
        confirmedAt: Date? = nil,
        reusedAt: Date? = nil,
        note: String? = nil,
        quotaSourceLabel: String? = nil,
        codexCreditsBalance: Decimal? = nil,
        displayWallet: (receipt: DSHWalletReceipt, minutes: Int)? = nil,
        displayKimiFailure: KimiCodeFailure? = nil
    ) {
        self.provider = provider
        self.headline = headline
        self.details = details
        self.status = status
        self.remainingUSD = remainingUSD
        self.statusBarHint = statusBarHint
        self.progress = progress
        self.confirmedAt = confirmedAt
        self.reusedAt = reusedAt
        self.note = note
        self.quotaSourceLabel = quotaSourceLabel
        self.codexCreditsBalance = codexCreditsBalance
        self.displayWallet = displayWallet
        self.displayKimiFailure = displayKimiFailure
    }
}

enum QuotaMood: Equatable {
    case happy
    case steady
    case worried
    case urgent
    case unknown

    static func from(remainingPercents: [Double], hasError: Bool) -> QuotaMood {
        if hasError {
            return .urgent
        }
        guard let lowest = remainingPercents.min() else {
            return .unknown
        }
        if lowest < 15 {
            return .urgent
        }
        if lowest < 40 {
            return .worried
        }
        if lowest < 70 {
            return .steady
        }
        return .happy
    }

    var accessibilityLabel: String {
        switch self {
        case .happy: return "额度充足"
        case .steady: return "额度正常"
        case .worried: return "额度偏低"
        case .urgent: return "额度紧张"
        case .unknown: return "额度未知"
        }
    }

    // Keep the diagnostic label intact; only the status item uses this copy.
    var displayAccessibilityLabel: String {
        switch self {
        case .happy: return L("mood.happy")
        case .steady: return L("mood.steady")
        case .worried: return L("mood.worried")
        case .urgent: return L("mood.urgent")
        case .unknown: return L("mood.unknown")
        }
    }
}

/// 菜单栏状态项的显示档位。
///
/// 持久化：`rawValue` 原样写入 `UserDefaults` 的 `statusDisplayMode`，因此**不得改名**既有 case；
/// 读到未知或缺失的值时回退 `.split`，旧配置与降级回旧版本时都不会崩溃或丢失其他偏好。
/// `allCases` 的顺序就是设置窗口下拉菜单的顺序，与持久化无关。
///
/// 档位语义（状态栏字母前缀不随界面语言变化）：
/// - `.split`：双行 `A`（Claude）/ `C`（Codex），保留以兼容旧配置，仍是未保存偏好时的默认值。
/// - `.geminiClaudeSplit`（v1.1.0）：双行 `G`（Antigravity Gemini · Ultra 5x）/ `C`（Claude · Max 20x）。
///   注意此档里的 `C` 指 **Claude**，与 `.split` 中指 Codex 的 `C` 不同，这是任务单指定的 “G/C” 叫法。
/// - `.lowest`：在 Claude、Codex，以及**已读到的** Gemini 中取未舍入剩余百分比最低的一项。
/// - `.claude` / `.antigravity`（v1.1.0）/ `.codex`：只显示单一来源。
enum StatusDisplayMode: String, CaseIterable {
    case split
    case geminiClaudeSplit
    case lowest
    case claude
    case antigravity
    case codex

    private static let defaultsKey = "statusDisplayMode"

    static func load() -> StatusDisplayMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = StatusDisplayMode(rawValue: raw) else {
            return .split
        }
        return mode
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }

    /// 是否用双行图片绘制（而非单行文字标题）。
    var isTwoRow: Bool { self == .split || self == .geminiClaudeSplit }

    /// 本档是否固定显示 Gemini 一栏；状态项据此把 Gemini 组名、窗口与重置时刻写进悬停提示。
    /// `.lowest` 不在此列：它只在 Gemini 恰好是最低项时附上明细（见 `applyStatusDisplay`）。
    var showsGemini: Bool { self == .geminiClaudeSplit || self == .antigravity }

    var menuTitle: String { menuTitle(using: .current) }

    /// 设置窗口下拉菜单中的档位名。显式传入 `AppLocalization`，自测可在同一进程里
    /// 同时断言英文与简体中文文案，而不依赖进程启动时选定的语言。
    func menuTitle(using display: AppLocalization) -> String {
        switch self {
        case .split: return display.text("menu.split")
        case .geminiClaudeSplit: return display.text("menu.geminiClaudeSplit")
        case .lowest: return display.text("menu.lowest")
        case .claude: return display.text("menu.claude")
        case .antigravity: return display.text("menu.antigravity")
        case .codex: return display.text("menu.codex")
        }
    }
}

enum CodexStatusMetric: String, CaseIterable {
    case weekly

    private static let defaultsKey = "codexStatusMetric"

    static func load() -> CodexStatusMetric {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let metric = CodexStatusMetric(rawValue: raw) else {
            return .weekly
        }
        return metric
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }

    var label: String {
        switch self {
        case .weekly: return "每周使用限额"
        }
    }

    var menuTitle: String {
        switch self {
        case .weekly: return "Codex: 每周使用限额"
        }
    }
}

enum ClaudeStatusMetric: String, CaseIterable {
    case currentSession
    case allModels
    case claudeDesign
    case fable

    private static let defaultsKey = "claudeStatusMetric"

    static func load() -> ClaudeStatusMetric {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let metric = ClaudeStatusMetric(rawValue: raw) else {
            return .allModels
        }
        return metric
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }

    var label: String {
        switch self {
        case .currentSession: return "Current session"
        case .allModels: return "All models"
        case .claudeDesign: return "Claude Design"
        case .fable: return "Fable"
        }
    }

    var menuTitle: String {
        switch self {
        case .currentSession: return L("metric.menuClaude", L("metric.current"))
        case .allModels: return L("metric.menuClaude", L("metric.all"))
        case .claudeDesign: return L("metric.menuClaude", "Claude Design")
        case .fable: return L("metric.menuFable")
        }
    }
}

struct Snapshot {
    let updatedAt: Date
    let cards: [QuotaCard]
    /// 浏览器实例诊断行（候选 PID、选择结果、阶段错误、事件计数）：只进 CLI 输出，菜单面板不显示。
    var diagnosticsLines: [String] = []

    var statusTitle: String {
        statusTitle(mode: .split, codexMetric: .weekly, claudeMetric: .allModels)
    }

    func codexHint(metric: CodexStatusMetric) -> String? {
        hint(provider: "Codex 网页额度", label: metric.label)
            ?? cards.first { $0.provider == "Codex 网页额度" }?.statusBarHint
    }

    var codexCard: QuotaCard? { cards.first { $0.provider == QuotaRailProvider.codex.key } }

    func codexDisplayHint(metric: CodexStatusMetric, compact: Bool = false) -> String? {
        if let card = codexCard, card.codexCreditsTakeover != nil {
            return compact ? card.codexCompactCreditsText.map { $0 + " cr" } : card.codexCreditsText
        }
        return codexHint(metric: metric)
    }

    /// 0.2.18：状态栏的 Claude 档位只认**被选中的那一个指标**。这一栏没有数值就返回 nil。
    /// nil 的呈现按各档既有的 UI 行为：**双行 A/C** 档显示 `--`（`makeSplitStatusImage` 里的
    /// `claude ?? "--"`）；「只显示 Claude」与「最低额度」两档维持原样，退回 `AI`（有错误卡片时 `AI !`）。
    /// 原先的回退 `?? card.statusBarHint` 已删除：那是「所有指标里最低的剩余」，
    /// 选了 All models 而这一栏缺值时会把 Current session 的数显示出来 —— 一个看着正常的错指标。
    /// Codex 只有 weekly 一个档位（解析器产出的标签恒等于它，回退实际取不到），那边本轮不动。
    func claudeHint(metric: ClaudeStatusMetric) -> String? {
        hint(provider: "Claude 网页额度", label: metric.label)
    }

    /// v1.1.0：状态栏使用的 Antigravity Gemini 读数。
    ///
    /// 输入：本 snapshot 中的 Antigravity 卡片（`AntigravityQuota.cardKey`，可能是 CLI 读数、桌面读数，
    /// 或刷新失败后由 `AntigravityQuota.previous` 生成的“上次读取”卡片）。
    /// 规则：只取 `AntigravityGeminiFamily` 认定为 Gemini 家族的五小时 / 每周窗口，选**未舍入**
    /// 剩余百分比最低的一条——它就是当前真正卡住 Gemini 使用的那一项（五小时与每周取更紧者；
    /// Carbon / Neon / Hydrogen 多组同时存在时取最紧的一组）。数值相等时保留来源顺序中的第一条。
    /// 输出：被选中的原始 `QuotaProgress`（`label` 保持官方组名，便于悬停提示与诊断对照）。
    /// 回退：没有 Antigravity 卡片、或卡片里没有任何 Gemini 读数时返回 nil；调用方显示 `--`
    /// 或退回 `AI`，绝不把“未读到”显示成 0%，也不借用 Claude/GPT 组的数值。
    var geminiStatusProgress: QuotaProgress? {
        guard let card = cards.first(where: { $0.provider == AntigravityQuota.cardKey }) else { return nil }
        return card.progress
            .filter { AntigravityGeminiFamily.contains(metricLabel: $0.label) }
            .min { $0.clampedPercent < $1.clampedPercent }
    }

    /// Gemini 在状态栏上的文字，口径与 Claude / Codex 的 `hint` 一致：未舍入值四舍五入成整数百分比。
    var geminiHint: String? {
        geminiStatusProgress.map { "\(Int($0.clampedPercent.rounded()))%" }
    }

    /// 双行档位的上下两行（字母前缀, 数值）。缺值的一行由绘制方显示 `--`。
    /// `.split` 为 A(Claude)/C(Codex)；`.geminiClaudeSplit` 为 G(Gemini)/C(Claude)；单行档位返回 nil。
    func twoRowValues(mode: StatusDisplayMode, codexMetric: CodexStatusMetric,
                      claudeMetric: ClaudeStatusMetric) -> [(prefix: String, value: String?)]? {
        switch mode {
        case .split:
            return [("A", claudeHint(metric: claudeMetric)), ("C", codexDisplayHint(metric: codexMetric, compact: true))]
        case .geminiClaudeSplit:
            return [("G", geminiHint), ("C", claudeHint(metric: claudeMetric))]
        case .lowest, .claude, .antigravity, .codex:
            return nil
        }
    }

    func statusTitle(mode: StatusDisplayMode, codexMetric: CodexStatusMetric, claudeMetric: ClaudeStatusMetric) -> String {
        let codexHint = codexDisplayHint(metric: codexMetric)
        let claudeHint = claudeHint(metric: claudeMetric)

        switch mode {
        case .split:
            let claude = claudeHint ?? "--"
            let codex = codexHint ?? "--"
            return "A \(claude) · C \(codex)"
        case .geminiClaudeSplit:
            // 与 `.split` 相同：某一行缺值显示 `--`，不因另一行有值而隐藏，也不回退 `AI`。
            return "G \(geminiHint ?? "--") · C \(claudeHint ?? "--")"
        case .lowest:
            if let lowest = lowestHint(codexMetric: codexMetric, claudeMetric: claudeMetric) {
                return "AI \(lowest)"
            }
        case .claude:
            if let claudeHint {
                return "A \(claudeHint)"
            }
        case .antigravity:
            // 与 `.claude` 相同：没有 Gemini 读数时退回下方的 `AI` / `AI !`。
            if let geminiHint {
                return "G \(geminiHint)"
            }
        case .codex:
            if let codexHint {
                return "C \(codexHint)"
            }
        }

        if cards.contains(where: { $0.status == .error }) {
            return "AI !"
        }

        return "AI"
    }

    func statusMood(mode: StatusDisplayMode, codexMetric: CodexStatusMetric, claudeMetric: ClaudeStatusMetric) -> QuotaMood {
        let codexValue = Self.percentValue(from: codexHint(metric: codexMetric))
        let claudeValue = Self.percentValue(from: claudeHint(metric: claudeMetric))
        // 情绪图标与状态栏上显示的整数一致，因此 Gemini 也用舍入后的 hint，而非原始百分比。
        let geminiValue = Self.percentValue(from: geminiHint)
        let values: [Double]

        switch mode {
        case .split:
            values = [claudeValue, codexValue].compactMap { $0 }
        case .geminiClaudeSplit:
            values = [geminiValue, claudeValue].compactMap { $0 }
        case .lowest:
            // 最低额度档的标题已纳入 Gemini，情绪也必须纳入，否则会出现“G 0%”配笑脸。
            values = [claudeValue, codexValue, geminiValue].compactMap { $0 }
        case .claude:
            values = [claudeValue].compactMap { $0 }
        case .antigravity:
            values = [geminiValue].compactMap { $0 }
        case .codex:
            values = [codexValue].compactMap { $0 }
        }

        return QuotaMood.from(
            remainingPercents: values,
            hasError: cards.contains(where: { $0.status == .error })
        )
    }

    /// 最低额度档：比较**未舍入**的剩余百分比，返回 `前缀 数值`（如 `G 0%`）。
    ///
    /// v1.1.0 起 Antigravity Gemini 作为“可选”参与者加入：只有本 snapshot 确实带有 Gemini 读数时才参与；
    /// 没有 Antigravity 卡片（未安装、未读取、读取失败且无上次值）时，结果与旧版本逐字相同。
    /// 舍入平局边界：Gemini 0% 与 Claude 0.4% 在状态栏上都显示 “0%”，按原始值 Gemini 更低，
    /// 因此显示 `G 0%`；反之 Gemini 0.4% 对 Claude 0% 显示 `A 0%`。原始值完全相等时按
    /// A（Claude）→ C（Codex）→ G（Gemini）的固定顺序取第一项，结果稳定可复现。
    private func lowestHint(codexMetric: CodexStatusMetric, claudeMetric: ClaudeStatusMetric) -> String? {
        let claudeCard = cards.first { $0.provider == QuotaRailProvider.claude.key }
        let claudePercent = claudeCard?.progress.first { $0.label == claudeMetric.label }?.clampedPercent
        let codexPercent = codexCard?.progress.first { $0.label == codexMetric.label }?.clampedPercent
        // Compare subscription percentages before display rounding. Credits
        // change the winning Codex label, never the units of this comparison.
        let values = [
            ("A", claudeHint(metric: claudeMetric), claudePercent),
            ("C", codexHint(metric: codexMetric), codexPercent),
            ("G", geminiHint, geminiStatusProgress?.clampedPercent)
        ].compactMap { label, hint, percent -> (String, String, Double)? in
            guard let hint, let value = percent ?? Self.percentValue(from: hint) else { return nil }
            return (label, hint, value)
        }
        guard let lowest = values.min(by: { $0.2 < $1.2 }) else { return nil }
        let value = lowest.0 == "C" ? codexDisplayHint(metric: codexMetric) ?? lowest.1 : lowest.1
        return "\(lowest.0) \(value)"
    }

    private func hint(provider: String, label: String) -> String? {
        guard let card = cards.first(where: { $0.provider == provider }),
              let progress = card.progress.first(where: { $0.label == label }) else {
            return nil
        }
        return "\(Int(progress.clampedPercent.rounded()))%"
    }

    private static func percentValue(from hint: String?) -> Double? {
        guard let hint else { return nil }
        let cleaned = hint.replacingOccurrences(of: "%", with: "")
        return Double(cleaned.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

enum Formatters {
    static let integer: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    static let oneDecimal: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    static let menuDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter
    }()

    static func integer(_ value: Int64) -> String {
        integer.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func money(_ value: Double) -> String {
        "$" + String(format: "%.2f", value)
    }

    static func compactMoney(_ value: Double) -> String {
        if abs(value) >= 1000 {
            return "$" + String(format: "%.1fK", value / 1000)
        }
        if abs(value) >= 100 {
            return "$" + String(format: "%.0f", value)
        }
        return "$" + String(format: "%.2f", value)
    }

    static func compactNumber(_ value: Int64) -> String {
        if abs(value) >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        }
        if abs(value) >= 1_000 {
            return String(format: "%.0fK", Double(value) / 1_000)
        }
        return "\(value)"
    }

    static func percent(_ value: Double) -> String {
        oneDecimal.string(from: NSNumber(value: value)) ?? String(format: "%.1f", value)
    }

    static func percentCompact(_ value: Double) -> String {
        if value.rounded() == value {
            return "\(Int(value))"
        }
        return percent(value)
    }

    static let menuClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()

    static func date(_ date: Date) -> String {
        menuDate.string(from: date)
    }

    static func clock(_ date: Date) -> String {
        menuClock.string(from: date)
    }

    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

enum VisualizationStyle: String, CaseIterable {
    case bars
    case rings
    case segments
    case ruler

    private static let defaultsKey = "visualizationStyle"

    static func load() -> VisualizationStyle {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let style = VisualizationStyle(rawValue: raw) else {
            return .bars
        }
        return style
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }

    var menuTitle: String {
        switch self {
        case .bars: return L("menu.bars")
        case .rings: return L("menu.rings")
        case .segments: return L("menu.segments")
        case .ruler: return L("menu.ruler")
        }
    }
}

enum RefreshCadence: String, CaseIterable {
    case oneMinute
    case threeMinutes
    case fiveMinutes
    case tenMinutes

    private static let defaultsKey = "refreshCadence"

    /// 0.2.13 起默认 5 分钟（原 3 分钟）。已经保存过 1/3/5/10 分钟选择的用户不受影响。
    static func load() -> RefreshCadence {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let cadence = RefreshCadence(rawValue: raw) else {
            return .fiveMinutes
        }
        return cadence
    }

    static var hasStoredPreference: Bool {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey) else { return false }
        return RefreshCadence(rawValue: raw) != nil
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }

    var seconds: TimeInterval {
        switch self {
        case .oneMinute: return 60
        case .threeMinutes: return 180
        case .fiveMinutes: return 300
        case .tenMinutes: return 600
        }
    }

    var menuTitle: String {
        switch self {
        case .oneMinute: return L("menu.one")
        case .threeMinutes: return L("menu.three")
        case .fiveMinutes: return L("menu.five")
        case .tenMinutes: return L("menu.ten")
        }
    }
}

/// 节能模式：默认开启。开启时低电量模式下自动刷新至少 10 分钟一次，
/// 系统睡眠 / 屏幕关闭期间暂停自动刷新，唤醒后只在真正过期时补一次。
enum PowerSavingSetting {
    private static let defaultsKey = "powerSavingEnabled"

    /// 默认 true；只有用户显式关闭过才是 false。
    static func load() -> Bool {
        guard UserDefaults.standard.object(forKey: defaultsKey) != nil else { return true }
        return UserDefaults.standard.bool(forKey: defaultsKey)
    }

    static func save(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: defaultsKey)
    }

    /// 低电量模式下自动刷新的最小间隔。
    static let lowPowerMinimumInterval: TimeInterval = 600
}

/// 自动刷新的纯策略：不依赖 AppKit / 计时器 / 真实时间，可确定性测试。
struct RefreshSchedulerPolicy: Equatable {
    /// 定时器最短延迟，避免手动刷新后立刻又被自动刷新顶上。
    static let minimumDelay: TimeInterval = 15

    var baseInterval: TimeInterval
    var powerSavingEnabled: Bool
    var lowPowerModeEnabled: Bool
    var systemAsleep: Bool
    var screensAsleep: Bool

    init(
        baseInterval: TimeInterval,
        powerSavingEnabled: Bool,
        lowPowerModeEnabled: Bool = false,
        systemAsleep: Bool = false,
        screensAsleep: Bool = false
    ) {
        self.baseInterval = baseInterval
        self.powerSavingEnabled = powerSavingEnabled
        self.lowPowerModeEnabled = lowPowerModeEnabled
        self.systemAsleep = systemAsleep
        self.screensAsleep = screensAsleep
    }

    /// 实际生效间隔：节能模式 + 低电量模式时至少 10 分钟（取较大值，不叠加）。
    var effectiveInterval: TimeInterval {
        guard powerSavingEnabled, lowPowerModeEnabled else { return baseInterval }
        return max(baseInterval, PowerSavingSetting.lowPowerMinimumInterval)
    }

    var isLowPowerRelaxed: Bool {
        effectiveInterval > baseInterval
    }

    /// 自动刷新被暂停的原因；nil 表示正常运行。手动刷新不受此限制。
    var pauseReason: String? {
        guard powerSavingEnabled else { return nil }
        if systemAsleep { return "系统睡眠" }
        if screensAsleep { return "屏幕关闭" }
        return nil
    }

    enum Decision: Equatable {
        case paused
        /// 已过期，应该立刻刷新一次。
        case fire
        /// 还没到期，等这么久之后再判断（用于唤醒后不扎堆补刷）。
        case wait(TimeInterval)
    }

    /// 定时器触发 / 系统唤醒时的统一判定，基于「上一次刷新开始时间」。
    func decide(now: Date, lastRefreshStartedAt: Date?) -> Decision {
        if pauseReason != nil { return .paused }
        guard let lastRefreshStartedAt else { return .fire }
        let remaining = effectiveInterval - now.timeIntervalSince(lastRefreshStartedAt)
        if remaining <= 0 { return .fire }
        return .wait(max(Self.minimumDelay, remaining))
    }

    /// 下一次自动刷新的延迟；nil 表示当前应当停表。
    /// 手动刷新会更新 lastRefreshStartedAt，因此自动定时器会自然顺延一个完整间隔。
    func nextDelay(now: Date, lastRefreshStartedAt: Date?) -> TimeInterval? {
        if pauseReason != nil { return nil }
        guard let lastRefreshStartedAt else { return max(Self.minimumDelay, effectiveInterval) }
        let remaining = effectiveInterval - now.timeIntervalSince(lastRefreshStartedAt)
        return max(Self.minimumDelay, remaining)
    }
}

enum RefreshTrigger {
    /// 用户点「立即刷新」：最高优先级，立即重新抓取网页。
    case manual
    /// 定时器 / 唤醒补刷：utility 优先级。
    case automatic
}

enum PathTools {
    static func expandTilde(_ path: String) -> String {
        if path == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if path.hasPrefix("~/") {
            let suffix = String(path.dropFirst(2))
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(suffix).path
        }
        return path
    }
}

enum BrowserUsageTargets {
    /// 0.2.15：Codex 默认地址改为用户给的完整地址，菜单「Codex 网页额度」入口与卡片链接都用它。
    static let codexUsageURL = "https://chatgpt.com/settings/usage?tab=overview"
    /// 0.2.14 及以前的 Codex 地址：仍然识别（已经开着的旧标签照样能读），但不再作为默认打开地址。
    static let codexLegacyUsageURL = "https://chatgpt.com/codex/cloud/settings/analytics"
    static let claudeUsageURL = "https://claude.ai/new#settings/usage"

    private static let codexUsagePath = "/settings/usage"
    private static let codexLegacyUsagePath = "/codex/cloud/settings/analytics"
    /// 新地址唯一接受的 tab 值；query 值按 RFC 3986 是大小写敏感的，所以这里精确比较（`Overview` 不接受）。
    private static let codexOverviewTab = "overview"

    /// 严格网址契约（0.2.14 R1 建立，0.2.15 扩到 Codex 新地址）：用 URLComponents 校验 scheme 必须是 https、
    /// 不能带用户信息或端口、host 与 path 精确匹配（允许尾斜杠）；嵌在其它主机 / 路径 / query 里的字样一律拒绝。
    /// Claude 新地址 `/new` 还要求 fragment 精确为 `settings/usage`（允许真实的 `/new?redirect=…#settings/usage`），
    /// 旧地址 `/settings/usage` 仍接受。
    /// 目标识别与操作前的 URL 复核（ChromeTargetKind.kind(for:)）共用这两个函数。
    static func isCodexUsageURL(_ url: String?) -> Bool {
        guard let components = strictComponents(url, host: "chatgpt.com") else { return false }
        switch normalizedPath(components.path) {
        case codexUsagePath:
            // 新地址：path 之外还要过 tab 策略，避免把非 overview 子页当额度页去 reload / 读取。
            return acceptsCodexOverviewTab(components)
        case codexLegacyUsagePath:
            // 旧 Codex Cloud analytics 地址：沿用 0.2.14 语义，query 完全不参与匹配
            // （该页的 `?tab=weekly` 是它自己的合法值，不能套用新地址的 overview 策略）。
            return true
        default:
            return false
        }
    }

    static func isClaudeUsageURL(_ url: String?) -> Bool {
        guard let components = strictComponents(url, host: "claude.ai") else { return false }
        let path = normalizedPath(components.path)
        if path == "/settings/usage" {
            return true
        }
        if path == "/new" {
            return normalizedFragment(components.fragment) == "settings/usage"
        }
        return false
    }

    /// Codex 新地址 `/settings/usage` 的 tab 策略（0.2.15，唯一的新判据）：
    /// - 没有 tab 参数（含 `?` 这种空 query）→ 接受：该页默认停在 overview；
    /// - 恰好一个 tab 参数且值精确为 `overview` → 接受；
    /// - 其它 tab 值、空值（`?tab=`）、无值（`?tab`）、以及出现多次的 tab（即使都是 overview）→ 拒绝：
    ///   此时无法确定页面当前停在哪个子页，宁可本轮不读，也不刷新非 overview 页面；
    /// - 其它查询参数（`utm_source`、`ref` 之类）一律忽略，不影响判定；
    ///   fragment 同样不参与判定（与旧地址接受 `#top` 一致，站点用 query 而不是 fragment 选 tab）。
    /// 参数名取 `queryItems` 的解码结果并按大小写不敏感比较，`?%74ab=billing`、`?TAB=billing` 这类混淆名也会被拒绝；
    /// 参数值取解码结果精确比较，所以等价编码 `?tab=over%76iew` 接受，`?tab=overview%20`（尾部空格）拒绝。
    private static func acceptsCodexOverviewTab(_ components: URLComponents) -> Bool {
        guard let items = components.queryItems, !items.isEmpty else { return true }
        let tabItems = items.filter { $0.name.lowercased() == "tab" }
        if tabItems.isEmpty { return true }
        guard tabItems.count == 1, let value = tabItems[0].value else { return false }
        return value == codexOverviewTab
    }

    private static func strictComponents(_ url: String?, host: String) -> URLComponents? {
        guard let url, let components = URLComponents(string: url) else { return nil }
        guard components.scheme?.lowercased() == "https" else { return nil }
        guard components.user == nil, components.password == nil, components.port == nil else { return nil }
        guard components.host?.lowercased() == host else { return nil }
        return components
    }

    private static func normalizedPath(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func normalizedFragment(_ fragment: String?) -> String? {
        guard let fragment else { return nil }
        return fragment.hasSuffix("/") ? String(fragment.dropLast()) : fragment
    }
}

final class ConfigStore {
    let configURL: URL
    let applicationSupportURL: URL

    init() {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(storageName, isDirectory: true)
        applicationSupportURL = support

        if let override = ProcessInfo.processInfo.environment["AIQUOTABAR_CONFIG"], !override.isEmpty {
            configURL = URL(fileURLWithPath: PathTools.expandTilde(override))
        } else {
            configURL = support.appendingPathComponent("config.json")
        }
    }

    func loadOrCreate() -> AppConfig {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: applicationSupportURL, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: configURL.path) {
                try write(AppConfig.defaultValue)
            }

            let data = try Data(contentsOf: configURL)
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            try? write(AppConfig.defaultValue)
            return AppConfig.defaultValue
        }
    }

    func write(_ config: AppConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try FileManager.default.createDirectory(at: applicationSupportURL, withIntermediateDirectories: true)
        try data.write(to: configURL, options: [.atomic])
    }

    func openConfigFile() {
        _ = loadOrCreate()
        NSWorkspace.shared.open(configURL)
    }
}

enum KeychainStore {
    static func readSecret(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: kCFBooleanTrue as Any
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func secret(account: String) -> String? {
        if let fromKeychain = readSecret(account: account), !fromKeychain.isEmpty {
            return fromKeychain
        }
        let environment = ProcessInfo.processInfo.environment
        if let fromEnvironment = environment[account], !fromEnvironment.isEmpty {
            return fromEnvironment
        }
        return nil
    }
}

enum Shell {
    struct ShellError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 并发排空 stdout/stderr，再等待子进程退出。
    /// 旧实现先 waitUntilExit() 再读管道，输出超过管道缓冲(64KB)时子进程会阻塞在 write，父进程阻塞在 wait，形成死锁。
    /// `timeout` 为可选看门狗（一次性 asyncAfter，不是轮询），超时后 SIGTERM 子进程，避免刷新任务永久挂起。
    static func run(_ executable: String, arguments: [String], timeout: TimeInterval? = nil,
                    environment: [String: String]? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()

        // 两个读取线程在 waitUntilExit 之前启动并持续排空管道。
        let group = DispatchGroup()
        let drainQueue = DispatchQueue(label: "com.local.aiquotabar.shell.drain", attributes: .concurrent)
        var outData = Data()
        var errData = Data()
        group.enter()
        drainQueue.async {
            outData = stdout.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        drainQueue.async {
            errData = stderr.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let timedOut = TimeoutFlag()
        var watchdog: DispatchWorkItem?
        if let timeout, timeout > 0 {
            let item = DispatchWorkItem {
                guard process.isRunning else { return }
                timedOut.set()
                process.terminate()
            }
            watchdog = item
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: item)
        }

        process.waitUntilExit()
        watchdog?.cancel()
        group.wait()

        let output = String(data: outData, encoding: .utf8) ?? ""
        let errorOutput = String(data: errData, encoding: .utf8) ?? ""

        if timedOut.value {
            throw ShellError(message: "命令超时(\(Int(timeout ?? 0))s)已终止: \(executable)")
        }

        guard process.terminationStatus == 0 else {
            let message = errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ShellError(message: message.isEmpty ? "命令退出码 \(process.terminationStatus)" : message)
        }

        return output
    }

    fileprivate final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func set() {
            lock.lock(); flag = true; lock.unlock()
        }
        var value: Bool {
            lock.lock(); defer { lock.unlock() }
            return flag
        }
    }
}

enum HTTPClient {
    struct HTTPError: Error, LocalizedError {
        let statusCode: Int
        let body: String

        var errorDescription: String? {
            if body.isEmpty {
                return "HTTP \(statusCode)"
            }
            return "HTTP \(statusCode): \(body.prefix(160))"
        }
    }

    static func json(url: URL, headers: [String: String]) async throws -> Any {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("\(appName)/\(appVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw HTTPError(statusCode: http.statusCode, body: body)
        }
        return try JSONSerialization.jsonObject(with: data)
    }
}

enum JSONTools {
    static func double(_ value: Any?) -> Double? {
        if let value = value as? Double {
            return value
        }
        if let value = value as? Int {
            return Double(value)
        }
        if let value = value as? Int64 {
            return Double(value)
        }
        if let value = value as? NSNumber {
            return value.doubleValue
        }
        if let value = value as? String {
            return Double(value)
        }
        return nil
    }

    static func resultArrays(in bucket: [String: Any]) -> [[String: Any]] {
        if let results = bucket["results"] as? [[String: Any]] {
            return results
        }
        if let results = bucket["result"] as? [[String: Any]] {
            return results
        }
        if let result = bucket["result"] as? [String: Any] {
            return [result]
        }
        return []
    }
}

enum DateTools {
    static func monthRange() -> (start: Date, end: Date) {
        let calendar = Calendar.current
        let now = Date()
        let components = calendar.dateComponents([.year, .month], from: now)
        let start = calendar.date(from: components) ?? now
        return (start, now)
    }

    static func startOfTodayMilliseconds() -> Int64 {
        let start = Calendar.current.startOfDay(for: Date())
        return Int64(start.timeIntervalSince1970 * 1000)
    }

    static func startOfToday() -> Date {
        Calendar.current.startOfDay(for: Date())
    }

    static func startOfSevenDayWindowMilliseconds() -> Int64 {
        let startToday = Calendar.current.startOfDay(for: Date())
        let start = Calendar.current.date(byAdding: .day, value: -6, to: startToday) ?? startToday
        return Int64(start.timeIntervalSince1970 * 1000)
    }

    static func startOfSevenDayWindow() -> Date {
        let startToday = Calendar.current.startOfDay(for: Date())
        return Calendar.current.date(byAdding: .day, value: -6, to: startToday) ?? startToday
    }

    /// 本地日历「今天 0 点」。与旧实现同语义，但允许注入 calendar/now 以便确定性测试。
    static func startOfToday(calendar: Calendar, now: Date) -> Date {
        calendar.startOfDay(for: now)
    }

    /// 本地日历「今天 + 前 6 天」窗口起点（不是 168 小时滚动窗口）。与旧实现同语义。
    static func startOfSevenDayWindow(calendar: Calendar, now: Date) -> Date {
        let startToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -6, to: startToday) ?? startToday
    }
}

struct BrowserTextPage: Equatable {
    let url: String?
    let lines: [String]
    let source: String
}

enum LineTools {
    static func normalize(_ values: [String], deduplicate: Bool = true) -> [String] {
        var seen = Set<String>()
        var lines: [String] = []

        for value in values {
            for raw in value.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isUseful(line) else { continue }
                if deduplicate {
                    guard !seen.contains(line) else { continue }
                    seen.insert(line)
                }
                lines.append(line)
            }
        }

        return lines
    }

    static func isUseful(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 12_000 else { return false }
        return true
    }
}

// MARK: - Claude Code 本机 token 统计（跨刷新的进程内缓存）

/// 单条 message.usage 的四个 token 计数。语义与 0.2.12 完全一致：合计为 0 视为无效事件。
struct ClaudeCodeUsage {
    let input: Int64
    let output: Int64
    let cacheCreation: Int64
    let cacheRead: Int64

    var total: Int64 {
        input + output + cacheCreation + cacheRead
    }

    init?(json: [String: Any]) {
        input = Self.int64(json["input_tokens"])
        output = Self.int64(json["output_tokens"])
        cacheCreation = Self.int64(json["cache_creation_input_tokens"])
        cacheRead = Self.int64(json["cache_read_input_tokens"])
        if total <= 0 { return nil }
    }

    static func int64(_ value: Any?) -> Int64 {
        if let value = value as? Int64 { return value }
        if let value = value as? Int { return Int64(value) }
        if let value = value as? Double { return Int64(value) }
        if let value = value as? NSNumber { return value.int64Value }
        if let value = value as? String { return Int64(value) ?? 0 }
        return 0
    }
}

/// 「今天」或「近 7 天」窗口的汇总。sessions 是跨文件去重的集合，与旧版一致。
struct ClaudeCodeUsagePeriod {
    var input: Int64 = 0
    var output: Int64 = 0
    var cacheCreation: Int64 = 0
    var cacheRead: Int64 = 0
    var messageCount = 0
    var sessions = Set<String>()

    var total: Int64 {
        input + output + cacheCreation + cacheRead
    }

    var cacheTotal: Int64 {
        cacheCreation + cacheRead
    }

    var sessionCount: Int {
        sessions.count
    }

    mutating func merge(_ bucket: ClaudeCodeDayBucket) {
        input += bucket.input
        output += bucket.output
        cacheCreation += bucket.cacheCreation
        cacheRead += bucket.cacheRead
        messageCount += bucket.messageCount
        sessions.formUnion(bucket.sessions)
    }
}

struct ClaudeCodeUsageStats {
    var today = ClaudeCodeUsagePeriod()
    var week = ClaudeCodeUsagePeriod()
    var lastDate: Date?
    var fileCount = 0
}

/// 单个文件在某个「本地日历日」内的汇总。缓存只保存这些聚合数字与 session id，不保存任何聊天正文。
struct ClaudeCodeDayBucket: Codable {
    /// 本地日历当日 0 点的 epoch 秒。
    var dayStart: Int64
    var input: Int64 = 0
    var output: Int64 = 0
    var cacheCreation: Int64 = 0
    var cacheRead: Int64 = 0
    var messageCount: Int = 0
    /// 该文件当日出现过的 session id（同一文件内数量极少，用数组即可）。
    var sessions: [String] = []

    mutating func add(usage: ClaudeCodeUsage, sessionID: String) {
        input += usage.input
        output += usage.output
        cacheCreation += usage.cacheCreation
        cacheRead += usage.cacheRead
        messageCount += 1
        if !sessions.contains(sessionID) {
            sessions.append(sessionID)
        }
    }
}

/// 单个 JSONL 文件的完整缓存内容。
struct ClaudeCodeFileSummary {
    var buckets: [ClaudeCodeDayBucket] = []
    /// 该文件中最新事件的时间；lastDate 统计全历史，不受 7 天窗口限制（与旧版一致）。
    var lastEventEpoch: Double?
    /// 该文件里有行因为超过单行上限而没能解析：结果不是完整成功，必须显式报告。
    var incomplete = false

    mutating func add(usage: ClaudeCodeUsage, sessionID: String, dayStart: Int64, epoch: Double) {
        if lastEventEpoch == nil || epoch > lastEventEpoch! {
            lastEventEpoch = epoch
        }
        if let index = buckets.firstIndex(where: { $0.dayStart == dayStart }) {
            buckets[index].add(usage: usage, sessionID: sessionID)
        } else {
            var bucket = ClaudeCodeDayBucket(dayStart: dayStart)
            bucket.add(usage: usage, sessionID: sessionID)
            buckets.append(bucket)
        }
    }
}

/// 文件身份：设备号 + inode + 大小 + 纳秒级 mtime + 纳秒级 ctime。
/// - 同路径原子替换（size/mtime 都相同）时 inode 会变化。
/// - 原地等长改写后把 mtime 改回旧值时 ctime 仍会前进（ctime 无法被 utimensat 回拨）。
/// - chmod / chown 等权限变化也只体现在 ctime 上，纳入身份后能立刻重新校验可读性。
struct ClaudeCodeFileIdentity: Equatable {
    var device: Int64
    var inode: UInt64
    var size: Int64
    var mtimeSeconds: Int64
    var mtimeNanoseconds: Int64
    var ctimeSeconds: Int64
    var ctimeNanoseconds: Int64
}

struct ClaudeCodeFileStat {
    let isRegular: Bool
    let identity: ClaudeCodeFileIdentity

    /// 用 lstat 而不是 stat：符号链接本身不是普通文件，按旧版 `isRegularFile` 语义整体跳过，
    /// 避免同一个日志文件通过链接被重复统计。
    static func of(path: String) -> ClaudeCodeFileStat? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return ClaudeCodeFileStat(
            isRegular: (info.st_mode & S_IFMT) == S_IFREG,
            identity: ClaudeCodeFileIdentity(
                device: Int64(info.st_dev),
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                mtimeSeconds: Int64(info.st_mtimespec.tv_sec),
                mtimeNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                ctimeSeconds: Int64(info.st_ctimespec.tv_sec),
                ctimeNanoseconds: Int64(info.st_ctimespec.tv_nsec)
            )
        )
    }
}

/// 一次扫描的可观测指标，用于测试断言与 benchmark 输出。
struct ClaudeCodeScanStats {
    var fileCount = 0
    var cachedFiles = 0
    var readFiles = 0
    var failedFiles = 0
    var prunedFiles = 0
    var bytesRead: Int64 = 0
    var linesScanned: Int64 = 0
    var candidateLines: Int64 = 0
    var parsedLines: Int64 = 0
    var oversizeLines: Int64 = 0
    /// 含超长行、统计不完整的文件数（聚合自缓存条目，不只是本轮读取的）。
    var incompleteFiles = 0
    var rebuiltCache = false
    var loadedPersistedCache = false
    var elapsed: TimeInterval = 0

    var isComplete: Bool { incompleteFiles == 0 }

    var summaryLine: String {
        let mb = Double(bytesRead) / 1_048_576.0
        var text = "命中缓存 \(cachedFiles) · 读取 \(readFiles) · \(String(format: "%.2f", mb)) MB · 解析 \(parsedLines) 行 · \(String(format: "%.0f", elapsed * 1000)) ms"
        if incompleteFiles > 0 {
            text += " · 不完整 \(incompleteFiles) 个文件"
        }
        return text
    }
}

enum ByteSearch {
    static func contains(_ haystack: UnsafeRawBufferPointer, _ needle: [UInt8]) -> Bool {
        guard let base = haystack.baseAddress, haystack.count >= needle.count, !needle.isEmpty else {
            return false
        }
        return needle.withUnsafeBufferPointer { pattern in
            memmem(base, haystack.count, pattern.baseAddress, pattern.count) != nil
        }
    }
}

/// 时间戳解析。快路径只接受 `YYYY-MM-DDTHH:MM:SS[.f{1,3}]Z`（Claude Code 实际写入的格式），
/// 其它一律回落到与 0.2.12 完全相同的 ISO8601DateFormatter，保证语义不变。
enum ISO8601Fast {
    private static let lock = NSLock()

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let plainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func date(from string: String) -> Date? {
        if let fast = fastPath(string) {
            return fast
        }
        lock.lock()
        defer { lock.unlock() }
        return fractionalFormatter.date(from: string) ?? plainFormatter.date(from: string)
    }

    static func formatterDate(from string: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return fractionalFormatter.date(from: string) ?? plainFormatter.date(from: string)
    }

    static func fastPath(_ string: String) -> Date? {
        var iterator = string.utf8.makeIterator()

        func digits(_ count: Int) -> Int? {
            var value = 0
            for _ in 0..<count {
                guard let byte = iterator.next(), byte >= 48, byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }

        guard let year = digits(4), iterator.next() == 45,
              let month = digits(2), iterator.next() == 45,
              let day = digits(2), iterator.next() == 84,
              let hour = digits(2), iterator.next() == 58,
              let minute = digits(2), iterator.next() == 58,
              let second = digits(2) else {
            return nil
        }

        var fraction = 0.0
        var trailing = iterator.next()
        if trailing == 46 {
            var scale = 0.1
            var digitCount = 0
            trailing = iterator.next()
            while let byte = trailing, byte >= 48, byte <= 57, digitCount < 3 {
                fraction += Double(byte - 48) * scale
                scale /= 10
                digitCount += 1
                trailing = iterator.next()
            }
            guard digitCount > 0 else { return nil }
        }

        // 只接受以 Z 结尾且没有多余字符的形式；其余（含时区偏移、4 位以上小数）回落给 formatter。
        guard trailing == 90, iterator.next() == nil else { return nil }
        guard year >= 1, month >= 1, month <= 12, day >= 1, hour <= 23, minute <= 59, second <= 59 else {
            return nil
        }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let monthLengths = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day <= monthLengths[month - 1] else { return nil }

        let days = daysFromCivil(year: year, month: month, day: day)
        let epoch = Double(days) * 86_400 + Double(hour * 3600 + minute * 60 + second) + fraction
        return Date(timeIntervalSince1970: epoch)
    }

    /// Howard Hinnant days_from_civil：公历（proleptic Gregorian）到 1970-01-01 的天数，精确无误差。
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

/// 进程内长期缓存：`QuotaCollector` 每次刷新都会新建，但缓存挂在这个单例上，因此跨刷新有效。
/// 未修改的文件不会被重新读取或解析（bytesRead / parsedLines 均为 0）。
final class ClaudeCodeUsageStore {
    struct Result {
        let stats: ClaudeCodeUsageStats
        let scan: ClaudeCodeScanStats
    }

    private struct Entry {
        var identity: ClaudeCodeFileIdentity
        var summary: ClaudeCodeFileSummary
    }

    private struct PersistedBucketList: Codable {
        var path: String
        var device: Int64
        var inode: UInt64
        var size: Int64
        var mtimeSeconds: Int64
        var mtimeNanoseconds: Int64
        var ctimeSeconds: Int64
        var ctimeNanoseconds: Int64
        var lastEventEpoch: Double?
        var incomplete: Bool
        var buckets: [ClaudeCodeDayBucket]
    }

    private struct PersistedCache: Codable {
        var schema: Int
        var fingerprint: String
        var entries: [PersistedBucketList]
    }

    static let shared: ClaudeCodeUsageStore = {
        let location = ClaudeCodeUsageStore.defaultPersistenceLocation()
        return ClaudeCodeUsageStore(persistenceURL: location.url, ownsDirectory: location.ownsDirectory)
    }()

    // schema 3：文件身份新增纳秒级 ctime，并记录单文件是否统计不完整。
    private static let schemaVersion = 3
    private static let persistMinimumInterval: TimeInterval = 900
    private static let chunkSize = 1 << 20
    /// 单行上限。真实 JSONL 里贴入大文件会产生几十 MB 的合法行，必须能正常解析；
    /// 超过上限的行会被跳过，并把该文件标记为「统计不完整」显式上报，而不是静默漏计。
    static let defaultMaxLineBytes = 256 << 20
    private static let usageNeedle = Array("\"usage\"".utf8)
    private static let messageNeedle = Array("\"message\"".utf8)

    private let lock = NSLock()
    private let persistenceURL: URL?
    /// 只有默认专用目录才允许被收紧到 0700；用户自定义路径不动其祖先目录。
    private let ownsDirectory: Bool
    private let maxLineBytes: Int
    private var entries: [String: Entry] = [:]
    private var fingerprint: String?
    private var didLoadPersistedCache = false
    private var dirty = false
    private var lastPersistedAt: Date?

    init(persistenceURL: URL?, ownsDirectory: Bool = false, maxLineBytes: Int = ClaudeCodeUsageStore.defaultMaxLineBytes) {
        self.persistenceURL = persistenceURL
        self.ownsDirectory = ownsDirectory
        self.maxLineBytes = max(4096, maxLineBytes)
    }

    /// `AIQUOTABAR_CACHE_FILE` 可覆盖缓存文件位置；设为 `off` 关闭磁盘持久化（测试用）。
    static func defaultPersistenceLocation() -> (url: URL?, ownsDirectory: Bool) {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["AIQUOTABAR_CACHE_FILE"] {
            let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "off" {
                return (nil, false)
            }
            // 自定义路径：只保证文件本身 0600，不去改用户指定的祖先目录权限。
            return (URL(fileURLWithPath: PathTools.expandTilde(trimmed)), false)
        }
        guard let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(storageName, isDirectory: true) else {
            return (nil, false)
        }
        return (support.appendingPathComponent("claude-usage-cache.json"), true)
    }

    func usage(rootPath: String, now: Date = Date(), timeZone: TimeZone = TimeZone.current) throws -> Result {
        lock.lock()
        defer { lock.unlock() }

        let started = Date()
        var calendar = Calendar.current
        calendar.timeZone = timeZone

        var scan = ClaudeCodeScanStats()
        let currentFingerprint = Self.makeFingerprint(root: rootPath, timeZone: timeZone, calendar: calendar)
        if fingerprint != currentFingerprint {
            // 根目录 / 时区 / 日历变化：按本地日历分桶的缓存整体失效，必须重建。
            if fingerprint != nil {
                scan.rebuiltCache = true
            }
            entries.removeAll()
            fingerprint = currentFingerprint
            didLoadPersistedCache = false
            dirty = true
        }
        if !didLoadPersistedCache {
            didLoadPersistedCache = true
            scan.loadedPersistedCache = loadPersistedCache(fingerprint: currentFingerprint)
        }

        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: nil) else {
            throw Shell.ShellError(message: "无法枚举 Claude Code 项目记录目录")
        }

        var seenPaths = Set<String>()
        var uncacheableSummaries: [ClaudeCodeFileSummary] = []

        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "jsonl" else { continue }
            let path = fileURL.path
            let info = ClaudeCodeFileStat.of(path: path)
            // 与旧版 `values?.isRegularFile ?? true` 一致：stat 失败时仍按普通文件处理。
            guard info?.isRegular ?? true else { continue }
            scan.fileCount += 1
            seenPaths.insert(path)

            if let identity = info?.identity, let entry = entries[path], entry.identity == identity {
                scan.cachedFiles += 1
                continue
            }

            do {
                // 先记录 stat 结果再读取：若读取期间文件被改写，下一轮 identity 不匹配会自动重读。
                let summary = try Self.readFileSummary(url: fileURL, calendar: calendar, maxLineBytes: maxLineBytes, scan: &scan)
                scan.readFiles += 1
                if let identity = info?.identity {
                    entries[path] = Entry(identity: identity, summary: summary)
                    dirty = true
                } else {
                    uncacheableSummaries.append(summary)
                }
            } catch {
                // 读取失败：本轮不计入（与旧版 `try?` 跳过一致），并丢弃缓存条目，下轮自然重试。
                scan.failedFiles += 1
                if entries.removeValue(forKey: path) != nil {
                    dirty = true
                }
            }
        }

        let stalePaths = entries.keys.filter { !seenPaths.contains($0) }
        if !stalePaths.isEmpty {
            for path in stalePaths {
                entries.removeValue(forKey: path)
            }
            scan.prunedFiles = stalePaths.count
            dirty = true
        }

        var stats = ClaudeCodeUsageStats()
        stats.fileCount = scan.fileCount
        let startToday = DateTools.startOfToday(calendar: calendar, now: now)
        let startWeek = DateTools.startOfSevenDayWindow(calendar: calendar, now: now)
        let todayKey = Int64(startToday.timeIntervalSince1970.rounded(.down))
        let weekKey = Int64(startWeek.timeIntervalSince1970.rounded(.down))

        func accumulate(_ summary: ClaudeCodeFileSummary) {
            if summary.incomplete {
                scan.incompleteFiles += 1
            }
            if let epoch = summary.lastEventEpoch {
                let date = Date(timeIntervalSince1970: epoch)
                if stats.lastDate == nil || date > stats.lastDate! {
                    stats.lastDate = date
                }
            }
            for bucket in summary.buckets {
                if bucket.dayStart >= weekKey {
                    stats.week.merge(bucket)
                }
                if bucket.dayStart >= todayKey {
                    stats.today.merge(bucket)
                }
            }
        }

        for entry in entries.values {
            accumulate(entry.summary)
        }
        for summary in uncacheableSummaries {
            accumulate(summary)
        }

        scan.elapsed = Date().timeIntervalSince(started)
        persistIfNeeded(fingerprint: currentFingerprint, now: started, force: false)
        return Result(stats: stats, scan: scan)
    }

    func flushPersistedCache() {
        lock.lock()
        defer { lock.unlock() }
        guard let fingerprint else { return }
        persistIfNeeded(fingerprint: fingerprint, now: Date(), force: true)
    }

    // MARK: 文件读取（分块流式，避免整文件载入）

    private static func readFileSummary(
        url: URL,
        calendar: Calendar,
        maxLineBytes: Int,
        scan: inout ClaudeCodeScanStats
    ) throws -> ClaudeCodeFileSummary {
        // 用原始 read(2) + 复用缓冲区流式读取：不做整文件载入，也不让 Foundation 为每个分块分配 Data。
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw Shell.ShellError(message: "无法打开 \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        // 这些文件只在内容变化时读一次，读完不需要留在统一缓冲区里，避免挤掉用户真正的工作集。
        _ = fcntl(descriptor, F_NOCACHE, 1)

        let fallbackSessionID = url.deletingPathExtension().lastPathComponent
        var summary = ClaudeCodeFileSummary()
        var buffer = [UInt8]()
        buffer.reserveCapacity(chunkSize + 8192)
        var skippingOversizeLine = false

        var bytesRead: Int64 = 0
        var linesScanned: Int64 = 0
        var candidateLines: Int64 = 0
        var parsedLines: Int64 = 0
        var oversizeLines: Int64 = 0

        // 同一文件内事件时间近似单调，缓存当前「本地日」区间，避免逐条走 Calendar（很慢）。
        var cachedDayStart: Date?
        var cachedDayEnd: Date?
        var cachedDayKey: Int64 = 0

        func localDayStart(for date: Date) -> Int64 {
            if let start = cachedDayStart, let end = cachedDayEnd, date >= start, date < end {
                return cachedDayKey
            }
            let start = calendar.startOfDay(for: date)
            let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
            cachedDayStart = start
            cachedDayEnd = end > start ? end : start.addingTimeInterval(86_400)
            cachedDayKey = Int64(start.timeIntervalSince1970.rounded(.down))
            return cachedDayKey
        }

        func handleLine(_ line: UnsafeRawBufferPointer) {
            // 与旧版 split(omittingEmptySubsequences: true) 一致：空行直接跳过。
            guard line.count > 0, let base = line.baseAddress else { return }
            linesScanned += 1
            guard ByteSearch.contains(line, usageNeedle), ByteSearch.contains(line, messageNeedle) else { return }
            candidateLines += 1
            parsedLines += 1
            // JSONSerialization 会产生大量 autorelease 对象；不逐行释放的话 1GB 冷扫描峰值内存会飙到几百 MB。
            autoreleasepool {
                let data = Data(bytes: base, count: line.count)
                guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let message = root["message"] as? [String: Any],
                      let usageJSON = message["usage"] as? [String: Any],
                      let usage = ClaudeCodeUsage(json: usageJSON),
                      let timestamp = root["timestamp"] as? String,
                      let date = ISO8601Fast.date(from: timestamp) else {
                    return
                }
                let sessionID = (root["sessionId"] as? String) ?? fallbackSessionID
                summary.add(
                    usage: usage,
                    sessionID: sessionID,
                    dayStart: localDayStart(for: date),
                    epoch: date.timeIntervalSince1970
                )
            }
        }

        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while true {
            var count = 0
            while true {
                count = chunk.withUnsafeMutableBytes { raw -> Int in
                    read(descriptor, raw.baseAddress, chunkSize)
                }
                if count >= 0 || errno != EINTR { break }
            }
            guard count > 0 else {
                if count < 0 {
                    throw Shell.ShellError(message: "读取 \(url.lastPathComponent) 失败: \(String(cString: strerror(errno)))")
                }
                break
            }
            bytesRead += Int64(count)
            chunk.withUnsafeBufferPointer { raw in
                buffer.append(contentsOf: UnsafeBufferPointer(rebasing: raw[0..<count]))
            }

            var consumed = 0
            buffer.withUnsafeBufferPointer { view in
                guard let base = view.baseAddress else { return }
                var start = 0
                while start < view.count {
                    guard let hit = memchr(base + start, 0x0A, view.count - start) else { break }
                    let index = UnsafeRawPointer(hit) - UnsafeRawPointer(base)
                    if skippingOversizeLine {
                        skippingOversizeLine = false
                    } else {
                        handleLine(UnsafeRawBufferPointer(start: base + start, count: index - start))
                    }
                    start = index + 1
                }
                consumed = start
            }
            if consumed > 0 {
                buffer.removeFirst(consumed)
            }
            if buffer.count > maxLineBytes {
                // 超过单行上限：跳到下一个换行避免无界内存，并把该文件标记为统计不完整，
                // 不会被当作「完整成功」缓存/展示。
                skippingOversizeLine = true
                oversizeLines += 1
                summary.incomplete = true
                buffer.removeAll(keepingCapacity: false)
                buffer.reserveCapacity(chunkSize + 8192)
            }
        }

        // 文件末尾没有换行符时，最后一条完整 JSON 仍要计入（与旧版行为一致）。
        if !buffer.isEmpty && !skippingOversizeLine {
            buffer.withUnsafeBufferPointer { view in
                guard let base = view.baseAddress else { return }
                handleLine(UnsafeRawBufferPointer(start: base, count: view.count))
            }
        }

        scan.bytesRead += bytesRead
        scan.linesScanned += linesScanned
        scan.candidateLines += candidateLines
        scan.parsedLines += parsedLines
        scan.oversizeLines += oversizeLines
        return summary
    }

    // MARK: 磁盘持久化（可选；每条仍按 size+mtime+inode 校验，过期条目不会被采用）

    private static func makeFingerprint(root: String, timeZone: TimeZone, calendar: Calendar) -> String {
        "v\(schemaVersion)|\(root)|\(timeZone.identifier)|\(calendar.identifier)"
    }

    private func loadPersistedCache(fingerprint: String) -> Bool {
        guard let persistenceURL, let data = try? Data(contentsOf: persistenceURL) else { return false }
        guard let decoded = try? JSONDecoder().decode(PersistedCache.self, from: data),
              decoded.schema == Self.schemaVersion,
              decoded.fingerprint == fingerprint else {
            return false
        }
        for item in decoded.entries {
            entries[item.path] = Entry(
                identity: ClaudeCodeFileIdentity(
                    device: item.device,
                    inode: item.inode,
                    size: item.size,
                    mtimeSeconds: item.mtimeSeconds,
                    mtimeNanoseconds: item.mtimeNanoseconds,
                    ctimeSeconds: item.ctimeSeconds,
                    ctimeNanoseconds: item.ctimeNanoseconds
                ),
                summary: ClaudeCodeFileSummary(
                    buckets: item.buckets,
                    lastEventEpoch: item.lastEventEpoch,
                    incomplete: item.incomplete
                )
            )
        }
        return true
    }

    private func persistIfNeeded(fingerprint: String, now: Date, force: Bool) {
        guard let persistenceURL, dirty else { return }
        if !force, let lastPersistedAt, now.timeIntervalSince(lastPersistedAt) < Self.persistMinimumInterval {
            return
        }

        let payload = PersistedCache(
            schema: Self.schemaVersion,
            fingerprint: fingerprint,
            entries: entries.map { path, entry in
                PersistedBucketList(
                    path: path,
                    device: entry.identity.device,
                    inode: entry.identity.inode,
                    size: entry.identity.size,
                    mtimeSeconds: entry.identity.mtimeSeconds,
                    mtimeNanoseconds: entry.identity.mtimeNanoseconds,
                    ctimeSeconds: entry.identity.ctimeSeconds,
                    ctimeNanoseconds: entry.identity.ctimeNanoseconds,
                    lastEventEpoch: entry.summary.lastEventEpoch,
                    incomplete: entry.summary.incomplete,
                    buckets: entry.summary.buckets
                )
            }
        )

        do {
            let data = try JSONEncoder().encode(payload)
            try Self.writePrivately(data, to: persistenceURL, ownsDirectory: ownsDirectory)
            dirty = false
            lastPersistedAt = now
        } catch {
            // 持久化只是加速手段，失败不影响本轮统计。
            lastPersistedAt = now
        }
    }

    /// 缓存文件含项目路径、session id 与每日统计，属于用户私有数据：
    /// 临时文件与最终文件都必须是 0600；只有我们自己的专用目录才会被收紧到 0700。
    private static func writePrivately(_ data: Data, to url: URL, ownsDirectory: Bool) throws {
        let directory = url.deletingLastPathComponent()
        var attributes: [FileAttributeKey: Any]?
        if ownsDirectory {
            attributes = [.posixPermissions: NSNumber(value: Int16(0o700))]
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        if ownsDirectory {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o700))],
                ofItemAtPath: directory.path
            )
        }

        let temporaryPath = directory.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp").path
        unlink(temporaryPath)
        let descriptor = open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            throw Shell.ShellError(message: "无法创建缓存临时文件: \(String(cString: strerror(errno)))")
        }
        // umask 无法放宽 0600，这里再显式收一次，确保临时文件从诞生起就不可被他人读取。
        _ = fchmod(descriptor, 0o600)

        var writeError: String?
        data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = write(descriptor, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = String(cString: strerror(errno))
                    return
                }
                pointer += written
                remaining -= written
            }
        }
        close(descriptor)

        if let writeError {
            unlink(temporaryPath)
            throw Shell.ShellError(message: "写入缓存失败: \(writeError)")
        }
        guard rename(temporaryPath, url.path) == 0 else {
            let message = String(cString: strerror(errno))
            unlink(temporaryPath)
            throw Shell.ShellError(message: "替换缓存文件失败: \(message)")
        }
    }
}

final class QuotaCollector {
    let config: AppConfig
    let claudeMetric: ClaudeStatusMetric

    init(config: AppConfig, claudeMetric: ClaudeStatusMetric = .allModels) {
        self.config = config
        self.claudeMetric = claudeMetric
    }

    /// The production collector is local-only. Old browser settings in
    /// config files or preferences cannot select another transport.
    func collect() async -> Snapshot {
        async let codex = codexLocalUsageCard()
        async let claudeCode = claudeCodeLocalUsageCard()
        async let localCodex = LocalQuota.readCodex()
        // v1.1.1：开关关闭时只读被动通道；开启时由 readClaudeCombined 组合主动 + 被动并整卡择优。
        async let localClaude = LocalQuota.readClaudeCombined(metric: claudeMetric)
        let (codexQuota, claudeQuota) = await (localCodex, localClaude)
        var cards = LocalQuota.chooseCards(codex: codexQuota, claude: claudeQuota, web: [],
                                           targets: [], metric: claudeMetric)
        cards.append(await codex)
        cards.append(await claudeCode)
        return Snapshot(updatedAt: Date(), cards: cards, diagnosticsLines: [
            "本机 Codex：\(codexQuota == nil ? "不可用" : "已返回")",
            "本机 Claude：\(claudeQuota == nil ? "无合格的近期上报" : (claudeQuota?.quotaSourceLabel == ClaudeOAuthQuota.sourceLabel ? "后台主动刷新" : "被动上报，可能滞后"))"
        ])
    }

    private func openAICostsCard() async -> QuotaCard {
        guard config.sources.openAICosts else {
            return QuotaCard(
                provider: "Codex / OpenAI API",
                headline: "已在配置中关闭",
                details: ["sources.openAICosts = false"],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        guard let key = KeychainStore.secret(account: "OPENAI_ADMIN_KEY") else {
            return QuotaCard(
                provider: "Codex / OpenAI API",
                headline: "等待配置 Admin Key",
                details: [
                    "未找到 OPENAI_ADMIN_KEY。",
                    "运行 Scripts/set-key.sh OPENAI_ADMIN_KEY 写入 Keychain。",
                    "有预算时会显示本月剩余额度；否则显示本月成本。"
                ],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        do {
            let (start, end) = DateTools.monthRange()
            var components = URLComponents(string: "https://api.openai.com/v1/organization/costs")!
            components.queryItems = [
                URLQueryItem(name: "start_time", value: "\(Int(start.timeIntervalSince1970))"),
                URLQueryItem(name: "end_time", value: "\(Int(end.timeIntervalSince1970))"),
                URLQueryItem(name: "limit", value: "31")
            ]

            let json = try await HTTPClient.json(
                url: components.url!,
                headers: [
                    "Authorization": "Bearer \(key)",
                    "Content-Type": "application/json"
                ]
            )
            let cost = Self.sumOpenAICosts(json)
            return costCard(
                provider: "Codex / OpenAI API",
                cost: cost,
                budget: config.monthlyBudgetsUSD.openAI,
                source: "OpenAI organization costs",
                dateRange: "\(Formatters.date(start)) 到现在"
            )
        } catch {
            return QuotaCard(
                provider: "Codex / OpenAI API",
                headline: "读取失败",
                details: [error.localizedDescription],
                status: .error,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }
    }

    private func anthropicCostsCard() async -> QuotaCard {
        guard config.sources.anthropicCosts else {
            return QuotaCard(
                provider: "Claude / Anthropic API",
                headline: "已在配置中关闭",
                details: ["sources.anthropicCosts = false"],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        guard let key = KeychainStore.secret(account: "ANTHROPIC_ADMIN_KEY") else {
            return QuotaCard(
                provider: "Claude / Anthropic API",
                headline: "等待配置 Admin Key",
                details: [
                    "未找到 ANTHROPIC_ADMIN_KEY。",
                    "运行 Scripts/set-key.sh ANTHROPIC_ADMIN_KEY 写入 Keychain。",
                    "Anthropic 成本接口需要组织 Admin API Key。"
                ],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        do {
            let (start, end) = DateTools.monthRange()
            var components = URLComponents(string: "https://api.anthropic.com/v1/organizations/cost_report")!
            components.queryItems = [
                URLQueryItem(name: "starting_at", value: Formatters.iso8601(start)),
                URLQueryItem(name: "ending_at", value: Formatters.iso8601(end)),
                URLQueryItem(name: "limit", value: "31")
            ]

            let json = try await HTTPClient.json(
                url: components.url!,
                headers: [
                    "x-api-key": key,
                    "anthropic-version": "2023-06-01",
                    "Content-Type": "application/json"
                ]
            )
            let cost = Self.sumAnthropicCosts(json)
            return costCard(
                provider: "Claude / Anthropic API",
                cost: cost,
                budget: config.monthlyBudgetsUSD.anthropic,
                source: "Anthropic cost_report",
                dateRange: "\(Formatters.date(start)) 到现在"
            )
        } catch {
            return QuotaCard(
                provider: "Claude / Anthropic API",
                headline: "读取失败",
                details: [error.localizedDescription],
                status: .error,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }
    }

    private func costCard(provider: String, cost: Double, budget: Double?, source: String, dateRange: String) -> QuotaCard {
        var details = [
            "本月 API 成本: \(Formatters.money(cost))",
            "统计范围: \(dateRange)",
            "来源: \(source)"
        ]
        var remaining: Double?
        var status: StatusLevel = .ok
        var headline = "本月 \(Formatters.money(cost))"

        if let budget {
            let value = budget - cost
            remaining = value
            headline = "剩余 \(Formatters.money(value))"
            details.insert("月预算: \(Formatters.money(budget))", at: 1)
            details.insert(value >= 0 ? "预算剩余: \(Formatters.money(value))" : "已超预算: \(Formatters.money(abs(value)))", at: 2)
            if value < 0 || (budget > 0 && value / budget < 0.15) {
                status = .warning
            }
        } else {
            details.insert("未设置月预算，无法计算剩余额度。", at: 1)
        }

        return QuotaCard(
            provider: provider,
            headline: headline,
            details: details,
            status: status,
            remainingUSD: remaining,
            statusBarHint: nil
        )
    }

    private func codexLocalUsageCard() async -> QuotaCard {
        guard config.sources.codexLocalUsage else {
            return QuotaCard(
                provider: "Codex 本机记录",
                headline: "已在配置中关闭",
                details: ["sources.codexLocalUsage = false"],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        let path = PathTools.expandTilde(config.paths.codexStateSQLite)
        guard FileManager.default.fileExists(atPath: path) else {
            return QuotaCard(
                provider: "Codex 本机记录",
                headline: "未找到状态库",
                details: [path],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        do {
            let todayMs = DateTools.startOfTodayMilliseconds()
            let weekMs = DateTools.startOfSevenDayWindowMilliseconds()
            let sql = """
            SELECT COALESCE(SUM(CASE WHEN COALESCE(updated_at_ms, updated_at * 1000) >= \(todayMs) THEN tokens_used ELSE 0 END),0), COALESCE(SUM(CASE WHEN COALESCE(updated_at_ms, updated_at * 1000) >= \(weekMs) THEN tokens_used ELSE 0 END),0), COUNT(*), COALESCE(MAX(COALESCE(updated_at_ms, updated_at * 1000)),0) FROM threads;
            """
            let output = try Shell.run("/usr/bin/sqlite3", arguments: ["-readonly", "-separator", "\t", path, sql])
            let parts = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t")
            guard parts.count >= 4,
                  let today = Int64(parts[0]),
                  let week = Int64(parts[1]),
                  let threadCount = Int64(parts[2]),
                  let lastMs = Int64(parts[3]) else {
                throw Shell.ShellError(message: "Codex 状态库返回格式无法解析")
            }

            let lastDate = lastMs > 0 ? Date(timeIntervalSince1970: Double(lastMs) / 1000.0) : nil
            var details = [
                "今日 token: \(Formatters.integer(today))",
                "近 7 天 token: \(Formatters.integer(week))",
                "线程数: \(Formatters.integer(threadCount))",
                "来源: \(path)"
            ]
            if let lastDate {
                details.insert("最近更新: \(Formatters.date(lastDate))", at: 3)
            }

            return QuotaCard(
                provider: "Codex 本机记录",
                headline: "今日 \(Formatters.integer(today)) tokens",
                details: details,
                status: .ok,
                remainingUSD: nil,
                statusBarHint: Formatters.compactNumber(today)
            )
        } catch {
            return QuotaCard(
                provider: "Codex 本机记录",
                headline: "读取失败",
                details: [error.localizedDescription],
                status: .error,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }
    }

    fileprivate func claudeCodeLocalUsageCard() async -> QuotaCard {
        guard config.sources.claudeCodeLocalUsage ?? true else {
            return QuotaCard(
                provider: "Claude Code 本机记录",
                headline: "已在配置中关闭",
                details: ["sources.claudeCodeLocalUsage = false"],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        let path = PathTools.expandTilde(config.paths.claudeProjects ?? "~/.claude/projects")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return QuotaCard(
                provider: "Claude Code 本机记录",
                headline: "未找到项目记录",
                details: [
                    path,
                    "Claude Code 的 token 记录通常位于 ~/.claude/projects/*.jsonl。"
                ],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        do {
            let result = try ClaudeCodeUsageStore.shared.usage(rootPath: path)
            let stats = result.stats
            guard stats.fileCount > 0 else {
                return QuotaCard(
                    provider: "Claude Code 本机记录",
                    headline: "未找到 JSONL 记录",
                    details: [path],
                    status: .unavailable,
                    remainingUSD: nil,
                    statusBarHint: nil
                )
            }

            guard stats.week.total > 0 else {
                return QuotaCard(
                    provider: "Claude Code 本机记录",
                    headline: "暂无 token 记录",
                    details: [
                        "已扫描 \(Formatters.integer(Int64(stats.fileCount))) 个会话文件。",
                        "来源: \(path)"
                    ],
                    status: .unavailable,
                    remainingUSD: nil,
                    statusBarHint: nil
                )
            }

            var details = [
                "今日 token: \(Formatters.integer(stats.today.total))",
                "近 7 天 token: \(Formatters.integer(stats.week.total))",
                "今日消息/会话: \(Formatters.integer(Int64(stats.today.messageCount))) / \(Formatters.integer(Int64(stats.today.sessionCount)))",
                "近 7 天消息/会话: \(Formatters.integer(Int64(stats.week.messageCount))) / \(Formatters.integer(Int64(stats.week.sessionCount)))",
                "今日拆分: 输入 \(Formatters.integer(stats.today.input)) · 输出 \(Formatters.integer(stats.today.output)) · Cache \(Formatters.integer(stats.today.cacheTotal))",
                "近 7 天拆分: 输入 \(Formatters.integer(stats.week.input)) · 输出 \(Formatters.integer(stats.week.output)) · Cache \(Formatters.integer(stats.week.cacheTotal))",
                "来源: \(path)（\(Formatters.integer(Int64(stats.fileCount))) 个会话文件）",
                "缓存: \(result.scan.summaryLine)"
            ]
            if let lastDate = stats.lastDate {
                details.insert("最近更新: \(Formatters.date(lastDate))", at: 4)
            }
            // 有行超过单行上限没能解析时必须显式说明统计不完整，不做静默漏计。
            if !result.scan.isComplete {
                details.insert(
                    "⚠️ 统计不完整: \(result.scan.incompleteFiles) 个文件含超长行（超过 \(ClaudeCodeUsageStore.defaultMaxLineBytes / (1 << 20)) MB）未能解析。",
                    at: 0
                )
            }

            return QuotaCard(
                provider: "Claude Code 本机记录",
                headline: result.scan.isComplete
                    ? "今日 \(Formatters.integer(stats.today.total)) tokens"
                    : "今日 \(Formatters.integer(stats.today.total)) tokens（统计不完整）",
                details: details,
                status: result.scan.isComplete ? .ok : .warning,
                remainingUSD: nil,
                statusBarHint: Formatters.compactNumber(stats.today.total)
            )
        } catch {
            return QuotaCard(
                provider: "Claude Code 本机记录",
                headline: "读取失败",
                details: [error.localizedDescription],
                status: .error,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }
    }

    private func claudeDesktopPresenceCard() async -> QuotaCard {
        guard config.sources.claudeDesktopPresence else {
            return QuotaCard(
                provider: "Claude Desktop",
                headline: "已在配置中关闭",
                details: ["sources.claudeDesktopPresence = false"],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        let path = PathTools.expandTilde(config.paths.claudeApplicationSupport)
        let exists = FileManager.default.fileExists(atPath: path)
        guard exists else {
            return QuotaCard(
                provider: "Claude Desktop",
                headline: "未检测到本机数据目录",
                details: [path],
                status: .unavailable,
                remainingUSD: nil,
                statusBarHint: nil
            )
        }

        var details = [
            "已检测到 Claude Desktop 数据目录。",
            "个人 Claude 聊天剩余额度不在本地公开数据中。",
            "如需 API 成本/预算，请配置 ANTHROPIC_ADMIN_KEY。"
        ]

        if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           let modified = attributes[.modificationDate] as? Date {
            details.insert("目录更新: \(Formatters.date(modified))", at: 1)
        }

        return QuotaCard(
            provider: "Claude Desktop",
            headline: "已检测到",
            details: details,
            status: .ok,
            remainingUSD: nil,
            statusBarHint: nil
        )
    }

    static func sumOpenAICosts(_ json: Any) -> Double {
        guard let root = json as? [String: Any],
              let data = root["data"] as? [[String: Any]] else {
            return 0
        }

        var total = 0.0
        for bucket in data {
            for result in JSONTools.resultArrays(in: bucket) {
                if let amount = result["amount"] as? [String: Any],
                   let value = JSONTools.double(amount["value"]) {
                    total += value
                } else if let value = JSONTools.double(result["amount"]) {
                    total += value
                }
            }
        }
        return total
    }

    static func sumAnthropicCosts(_ json: Any) -> Double {
        guard let root = json as? [String: Any],
              let data = root["data"] as? [[String: Any]] else {
            return 0
        }

        var totalCents = 0.0
        for bucket in data {
            for result in JSONTools.resultArrays(in: bucket) {
                if let amount = JSONTools.double(result["amount"]) {
                    totalCents += amount
                }
            }
        }
        return totalCents / 100.0
    }
}

enum BrowserUsageParser {
    struct CodexMetric {
        let label: String
        let remainingPercent: Double?
        let reset: String?
        let value: String?

        var description: String {
            var parts = [label]
            if let remainingPercent {
                parts.append("\(Formatters.percent(remainingPercent))% 剩余")
            }
            if let value {
                parts.append(value)
            }
            if let reset {
                parts.append(reset)
            }
            return parts.joined(separator: ": ")
        }
    }

    struct ClaudeMetric {
        let label: String
        let usedPercent: Double?
        let value: String?
        let reset: String?

        var description: String {
            var parts = [label]
            if let usedPercent {
                parts.append("\(Formatters.percent(usedPercent))% used")
            }
            if let value {
                parts.append(value)
            }
            if let reset {
                parts.append(reset)
            }
            return parts.joined(separator: ": ")
        }
    }

    // MARK: Codex 周额度契约（正式整改 1/3，按 2026-10-04 复现文本重写）
    //
    // 真实新页面的周额度区域（截图逐字）：
    //   套餐限额 / 说明句 / 每周限额 / 5 天 17 小时后重置 / 剩余 83%
    // 紧挨着下方就是充值余额（额度 / 剩余额度：62,500 / 当前余额 / 自动充值）与重置历史
    //   （使用限额重置 / 说明句里也写着「每周限额」/ 可用 0 / 历史记录 / 已使用重置次数 …）。
    //
    // 判定改用白名单，不再用「停止关键词黑名单」：
    //   1. 标题必须是完整字段 —— 后面只能接空白 / 冒号 / 已知重置信息 / 剩余百分比，
    //      所以「每周限额会在用完后暂停服务，示例为剩余 83%」这种说明句不是栏目标题；
    //   2. 标题到百分比之间只允许空白和已知重置信息 —— 其余任何正文（加载中、代码审查、
    //      下一个栏目标题）都终止匹配，未知栏目不必预先列进黑名单也跨不过去；
    //   3. 数值因此必须是完整合法字段 —— `1,50%`、`- 5%`、`−5%`（Unicode 负号）前面的
    //      非法前缀同样跨不过去，不会「跳过前缀再匹配尾数」。
    //
    // 解析器（ICU）与就绪探针（JavaScript）共用同一条正则 **和同一套正文归一化**：
    // 只共用正则并不等于口径一致——ICU 的 `\d` 含全角数字而 JS 只认 ASCII，空白压缩与否
    // 也会让两端分叉。所以正则里一律写死 [0-9] / [ \n]，归一化规则也编译进探针脚本。

    /// 周额度栏目标题。新页面是「每周限额」，旧页面的中英文标题一并保留。
    static let codexWeeklyLabels = ["每周限额", "每周使用限额", "Weekly limit", "Weekly usage limit"]

    /// 换行码位，必须与 `CharacterSet.newlines` 完全一致（U+000A…U+000D、U+0085、U+2028、U+2029）。
    /// 生产链路上 `LineTools.normalize` 正是用它分行，所以 Codex 两端只能按同一套语义处理：
    /// VT(U+000B) / FF(U+000C) 尤其不能一端当横向空白、另一端当换行——那样同一段正文会一端解析成功、
    /// 另一端探针就绪却解析为空。自检里有断言钉住这张表与 Foundation 相等。
    static let codexLineBreakScalars: [UInt32] = [0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029]

    /// 横向空白码位，必须与 `CharacterSet.whitespaces` 一致（`LineTools` 按它逐行 trim），
    /// 外加 U+FEFF：它不在任何 Foundation 集合里、`LineTools` 不会 trim 掉，两端都按空白压掉才一致。
    /// 写成码位表而不是 `\s`：ICU 与 JavaScript 对 `\s` 的定义不同，列死码位两端才真正一致；
    /// 字符类在运行时拼出来，源码里不出现不可见字符。
    static let codexHorizontalSpaceScalars: [UInt32] = [
        0x09, 0x20, 0xA0, 0x1680,
        0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x200B,
        0x202F, 0x205F, 0x3000, 0xFEFF
    ]

    /// 图标 / 图片在 innerText 里留下的占位符 U+FFFC，归一化时换成空格。
    static let codexObjectReplacement = String(UnicodeScalar(0xFFFC)!)

    /// 字符类用 `\uXXXX` 转义文本而不是字面字符：换行字符（含 U+2028 / U+2029）直接写进
    /// JavaScript 的正则字面量会是语法错误，转义文本在 ICU 与 JavaScript 里语义相同且可读。
    private static func characterClass(_ scalars: [UInt32]) -> String {
        "[" + scalars.map { String(format: "\\u%04X", $0) }.joined() + "]"
    }

    /// 两端共用的换行 / 横向空白字符类。
    static let codexLineBreak = characterClass(codexLineBreakScalars)
    static let codexHorizontalSpace = characterClass(codexHorizontalSpaceScalars)

    /// 把 ASCII 关键词展开成逐字符的大小写字符类，整条正则因此不需要 `i` 标志。
    /// ICU 的 `i` 用完整 case folding（U+212A 开尔文符号会折叠成 `k`），JavaScript 不带 `u` 标志不会，
    /// `Weekly` 这种含 `k` 的词会让两端分叉；展开后两端只比较 ASCII 字面量，没有折叠这个变量。
    /// 非 ASCII 字母（中文标题）原样保留，大小写对它们本来就没有意义。
    private static func asciiCaseInsensitive(_ word: String) -> String {
        word.map { character in
            guard character.isASCII, character.isLetter else {
                return NSRegularExpression.escapedPattern(for: String(character))
            }
            return "[\(character.lowercased())\(character.uppercased())]"
        }.joined()
    }

    /// 中文倒计时**字段内部**的词元边界（0.2.17）。真实 DOM 会在任意一处词元边界插空格或断行：
    /// 2026-10-11 截图是「6天15小时 后重置」—— 数字紧贴单位，而单位与「后重置」之间多了一处空白，
    /// 0.2.16 要求单位紧贴「后重置」，于是整条周额度字段两端一起失配（解析为空 + 探针 0 = 就绪超时）。
    /// 归一化之后这处空白只会是空格 / `\n` 的任意组合（`LineTools` 只 trim 行首尾，` \n ` 也可能留下），
    /// 所以统一写成 `[ \n]*`，而不是只许一个空格的 `[ ]?`。
    /// 放宽**只发生在词元边界上**：数字位数、单位、「后重置」本身仍是精确字面量，边界上出现任何正文
    /// （未知说明 / 未知栏目 / 被拆行的负号）这个字段就不成立，ICU 与 JavaScript 两端一致 fail closed。
    /// 旧写法（`重置时间: …` 与英文 `Resets …`）本轮没有新的失配证据，边界保持原样，不顺手放宽。
    private static let codexTokenGap = "[ \\n]*"

    /// 标题与百分比之间唯一允许出现的已知字段：重置信息（新页面倒计时 + 旧中英文写法）。
    /// 它同时也是重置信息的取值来源，所以重置必然与百分比来自同一次匹配、同一个周额度区间，
    /// 不会从另一个标题或说明句拼接过来。
    private static let codexResetField: String = {
        let resets = asciiCaseInsensitive("Resets")
        let inWord = asciiCaseInsensitive("in")
        let englishPrefix = "\(resets)(?:[ ]\(inWord))?[ ]"
        let gap = codexTokenGap
        return [
            "(?:[0-9]{1,3}\(gap)天\(gap))?[0-9]{1,3}\(gap)(?:天|小时|分钟)\(gap)后重置",
            #"重置时间[ ]?[:：][ ]?(?:[0-9]{4}年[0-9]{1,2}月[0-9]{1,2}日[ ]?)?[0-9]{1,2}:[0-9]{2}"#,
            englishPrefix + "[0-9]{1,3}[ ]?[hH][ ]?[0-9]{1,2}[ ]?[mM]",
            englishPrefix + "[0-9]{1,3}[ ](?:\(asciiCaseInsensitive("minute"))[sS]?|\(asciiCaseInsensitive("hour"))[sS]?|\(asciiCaseInsensitive("day"))[sS]?)",
            englishPrefix + "[A-Za-z]{3}[ ][0-9]{1,2}:[0-9]{2}(?:[ ]?[AaPp][Mm])?"
        ].joined(separator: "|")
    }()

    /// 周额度「剩余百分比」的唯一判据。捕获组：1 = 百分比之前的重置信息（真实新页面在这里），
    /// 2 / 3 = 数值（前缀式「剩余 83%」/ 后缀式「68% 剩余」），4 = 百分比之后的重置信息
    /// （旧中文页把「重置时间: …」写在数值后面）。
    /// 数值只认 0…100（含小数）。
    ///
    /// 整改 2/3 补上**字段结束约束** `fieldEnd`：整条匹配（含可选的同行 / 下一行重置信息）之后，
    /// 本行只能剩空白。它和开头那条「标题必须是完整字段」是同一个「完整字段」要求的两端，
    /// 不是针对某几条文本的特判：
    ///   - `43% / 剩余 额度：62,500` —— 「剩余」后面同行还有正文，不是完整字段；
    ///   - `43% remainingCredits: 62,500` —— 「remaining」只是更长单词的前缀；
    ///   - `剩余 83%%` —— 「83%」只是非法字段 `83%%` 的前半段。
    /// 因此原先后缀式上那条 `(?!额度)` 特判被它整个取代，已删除。
    /// 用 `(?![ ]*[^ \n])` 而不是 `$`：ICU 的 `$` 还会匹配结尾换行之前的位置，JavaScript 不会，
    /// 两端会分叉（与整改 1/3 统一数字 / 空白语义同一个原则）。
    static let codexWeeklyRemainingPattern: String = {
        let labels = codexWeeklyLabels.map(asciiCaseInsensitive).joined(separator: "|")
        let remaining = asciiCaseInsensitive("remaining")
        let gap = "[ \\n]*"
        let value = #"(100(?:\.0+)?|[0-9]{1,2}(?:\.[0-9]+)?)"#
        let percent = "(?:(?:剩余|\(remaining))\(gap)\(value)\(gap)%|\(value)\(gap)%\(gap)(?:剩余|\(remaining)))"
        let fieldEnd = "(?![ ]*[^ \\n])"
        return "(?:^|\\n)[ ]*(?:\(labels))[ ]*[:：]?\(gap)"
            + "(?:(\(codexResetField))\(gap))?"
            + percent
            + "(?:\(gap)(\(codexResetField)))?"
            + fieldEnd
    }()

    /// 解析器与就绪探针共用的正文归一化：图标占位符 → 空格、**任意一段换行（含 CRLF、VT、FF、
    /// NEL、LS、PS）→ 一个 `\n`**、横向空白压成一个空格。换行整段压成一个，与 `LineTools.normalize`
    /// 丢弃空行的效果对齐；探针脚本编译的是同一套规则。
    static func codexNormalized(_ text: String) -> String {
        text
            .replacingOccurrences(of: codexObjectReplacement, with: " ")
            .replacingOccurrences(of: codexLineBreak + "+", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: codexHorizontalSpace + "+", with: " ", options: .regularExpression)
    }

    /// Codex 周额度解析。只产出完整合法的剩余百分比；解析不出就返回空，卡片会走「未解析到额度」而不是编造数值。
    /// 展示用的内部名称固定为「每周使用限额」，状态栏已选的 weekly 档不受页面文案变化影响。
    static func parseCodex(lines: [String]) -> [CodexMetric] {
        let text = codexNormalized(lines.joined(separator: "\n"))
        // 不加 .caseInsensitive：大小写已经展开进正则，两端因此没有 case folding 这个变量。
        guard let regex = try? NSRegularExpression(pattern: codexWeeklyRemainingPattern, options: []),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              let percent = (group(2, match, text) ?? group(3, match, text)).flatMap({ Double($0) }),
              (0...100).contains(percent) else {
            return []
        }
        return [CodexMetric(
            label: "每周使用限额",
            remainingPercent: percent,
            // 词元边界允许 DOM 换行后，取到的倒计时可能带 `\n`；卡片详情与进度条副标题都是单行控件。
            reset: (group(1, match, text) ?? group(4, match, text)).map(resetDisplayText),
            value: nil
        )]
    }

    private static func group(_ index: Int, _ match: NSTextCheckingResult, _ text: String) -> String? {
        guard index < match.numberOfRanges, let range = Range(match.range(at: index), in: text) else { return nil }
        return String(text[range])
    }

    // MARK: Claude 用量契约（0.2.16，按 2026-10-11 新中文页截图重写）
    //
    // 新中文页一个栏目的结构是「标题 / 可选说明 / 可选重置 / 已使用 N%」（截图逐字）：
    //   当前会话 / 从您的第一条消息开始 / 已使用 0%
    //   本周 / 星期一05:00 重置 / 已使用 68%
    //   本周 Fable / Fable 的单独每周限额 · 星期一 / 05:00 重置 / 已使用 3%
    // 紧接着是四个没有百分比的栏目：限额重置 / 云会话额度 / 包含的额度 / 用量额度（US$…）。
    //
    // 0.2.15 在这页上有三个缺口，本轮一并补掉：
    //   1. 百分比只认后缀（`12% 已使用`），新页面写成前缀（`已使用 0%`）—— 解析器与就绪探针都读不到，
    //      所以 CLI 退出 0 但 Claude 页「就绪超时」；
    //   2. 不认识独立标题「本周」—— 总周额度整栏缺失；
    //   3. 兜底是「标题所在行起 6 行窗口里的任意百分比」—— 「本周」自己没有数值时会把下一栏
    //      「本周 Fable」的 3% 当成总周额度（状态栏会显示 97% 剩余这种假值）。
    //
    // 判定与 Codex 周额度同构，**全白名单**：没有栏目黑名单，也没有任何「任意正文」通配。
    //   1. 标题必须是完整字段 —— 标题后面只能接空白 / 冒号 / 已知说明字段 / 已知重置字段 /
    //      百分比字段 / 行尾。所以「当前会话的用量…」这种说明句前缀不是标题；「本周 Fable」
    //      后面接的是 ` Fable`，既不是已知说明，也不是重置或百分比，因此它冒充不了「本周」；
    //   2. 标题到百分比之间**只允许三种东西**：空白（可跨行）、一段 `claudeDescriptionFields` 里的
    //      已知说明字段、一段 `claudeResetField` 里的已知重置字段。除此之外的任何正文一律就地终止 ——
    //      未知说明行、未知栏目标题（`其他额度`）、被 DOM 拆到上一行的负号（`-`）统统 fail closed，
    //      既不需要栏目黑名单，也不靠行数上限；
    //   3. 数值必须是完整合法字段（0…100 含小数）并以字段结束约束收尾 —— `150%` / `100.5%` /
    //      `-5%` / `−5%`（Unicode 负号）/ `1,50%` / 全角 `８5%` / `85％` / `85%%` / `85%x`
    //      都跨不过去，不会「跳过非法前缀再取尾数」。
    //
    // 正式整改 1/3（2026-10-11 独立审查：123 组 490 断言中 10 组 22 断言失败）修掉的两个洞，
    // 根因都是 0.2.16 初稿「允许任意正文说明行」：
    //   A. 前导空白回溯绕过栏目边界。初稿把边界判定写成说明行开头的 `(?!已知标题)` 前瞻，而它前面的
    //      空白段可以回溯：`本周\n 本周 Fable\n已使用 3%` 里引擎只要把行首空格留在说明行内，前瞻就落
    //      在空格上、不再命中「本周 Fable」，3% 于是被当成总周额度。更糟的是两端还会分叉 ——
    //      `LineTools` 会 trim 掉行首的普通空格 / Tab / NBSP（Swift 侧缺值），探针吃的原文不 trim
    //      （JSC 侧就绪）；U+FEFF 与图标占位符 U+FFFC 连 `LineTools` 都不 trim，两端一起误取。
    //      现在说明位置只能是固定字面量，空白无论怎么回溯都要在字面量处对上，所以普通空格 / Tab /
    //      NBSP / U+FEFF / U+FFFC / U+200B / 全角空格一律缺值、探针一律 0。
    //   B. 任意说明行吞掉非法字段与未知标题。`本周\n-\n5% used` 的 `-`（`-5%` 被 DOM 拆行）与
    //      `当前会话\n其他额度\n已使用 3%` 的 `其他额度` 都被初稿当成说明行跨过去，借到了下一个数字；
    //      现在两者都不是已知字段，匹配就地结束。
    //   取消任意说明行的代价写在明处：标题与百分比之间夹着**未登记**文案时，该栏判成缺值（宁缺勿错，
    //      症状是这一栏没有数值 / 页面不就绪，而不是显示一个错的百分比）。补救办法是把新文案登记进
    //      `claudeDescriptionFields`，不是放宽结构。
    //   重置文本被 DOM 拆行是已知的合法结构，所以允许它在**字段内部**跨一次换行（星期 ↔ 时刻），
    //      这与「跨行吞正文」不是一回事：字段内部仍然只许空白。
    //
    // 两端（ICU 解析器与 JavaScript 就绪探针）共用同一条正则 **和同一套归一化**：正则里一律写死
    // [0-9] / [ \n]、大小写展开进字符类（不靠两端语义不同的 `\d` / `\s` / `i` / `$`），归一化直接复用
    // Codex 整改时建立的那份中性实现（图标占位符 → 空格、任意一段换行 → 一个 `\n`、横向空白 → 一个空格）。
    // 自检里两端跑同一份用例矩阵，并且原文一律先过生产链路 `LineTools.normalize(_:deduplicate:false)`。

    /// 栏目标题 → 内部标识。内部标识保持 0.2.13 起的英文名：`ClaudeStatusMetric.label`、卡片进度条标签
    /// 与用户已保存的 allModels 偏好都按它取值，所以新中文标题只是**新增同义词**，不改内部名。
    /// 「本周」就是总周额度这一栏的新中文标题，精确映射既有的 `All models`。
    /// 0.2.18（2026-10-26 新布局）：总周额度的标题换成了全称「每周限额 · 所有模型」。
    /// 它只是这一栏的**新同义词**，内部标识仍是 `All models`，用户已保存的 allModels 偏好不受影响。
    /// 只登记全称：「每周限额」单独成行是 Codex 的栏目标题，「所有模型」单独成行没有出现过，
    /// 两个半段都不足以认定这一栏。
    static let claudeSections: [(label: String, titles: [String])] = [
        ("Current session", ["Current session", "当前会话"]),
        ("All models", ["All models", "本周", "每周限额 · 所有模型"]),
        ("Fable", ["Fable", "本周 Fable", "This week Fable", "Weekly limit · Fable"]),
        ("Claude Design", ["Claude Design"])
    ]

    /// 槽位之间唯一允许的东西：纯空白，可跨行。它不含任何正文字符，所以不可能吞掉标题或数字。
    private static let claudeBlank = "[ \\n]*"

    /// 全称标题里的分隔符（U+00B7）。
    static let claudeTitleSeparator = "·"

    /// 标题字面量 → 正则。默认是「逐字符展开大小写的精确字面量」，与 0.2.16 完全一致。
    /// 唯一的例外是全称标题里的「·」分隔符：真实 DOM 会在这种分隔符上断行 / 插空格
    /// （10-11 截图里 Fable 那栏的说明就是在同一种分隔符上断的行），所以分隔符两侧允许一段空白
    /// （含换行），分隔符本身与两侧的词仍是精确字面量 —— 这就是「允许明确的空白规范化」的全部含义。
    /// 放宽只落在这一个分隔符上：带空格的英文标题（`All models` / `Claude Design`）一个字符都不放宽，
    /// `All\nmodels` 仍然不是标题（自检里逐个换行码位钉住了这一点）。
    private static func claudeTitleLiteral(_ title: String) -> String {
        let parts = title.components(separatedBy: claudeTitleSeparator)
        guard parts.count > 1 else { return asciiCaseInsensitive(title) }
        let separator = claudeBlank + NSRegularExpression.escapedPattern(for: claudeTitleSeparator) + claudeBlank
        return parts
            .map { asciiCaseInsensitive($0.trimmingCharacters(in: CharacterSet(charactersIn: " "))) }
            .joined(separator: separator)
    }

    /// 栏目标题后面那一行图标 / 折叠箭头的白名单（0.2.18）。
    /// 第一项 `U+E02A` 是 Root 2026-10-26 在真实 Claude 页上**实测**的字符（私用区图标字体）：
    /// 完整精确标题「每周限额 · 所有模型」之后那一行只有这一个码位，两个 Claude 标签一致
    /// （证据 dist/CLAUDE-LAYOUT-FIX-R1-RESULT-20261026.md）。初稿的白名单里没有它，
    /// 所以真实页上这一栏只有标题、没有数值 —— 这是正式整改 1/3 要修的那一条。
    /// 2026-10-27 实测展开态「本周」后的单字符为 U+E027；随后是重置字段与已用百分比。
    /// 0.2.19 仅追加该码位，修复标题存在但周数值缺失。其余四个展示箭头属于未实测的有限兼容。
    /// 2026-12-02 真实周标题按钮换为 aria-hidden 图标 U+F003（CSS 旋转控制方向）。
    /// 0.2.20 仅追加该字面量；仍不跨过未知文本、相邻栏目或第二个图标。
    /// 整条是**逐个登记的字面量白名单**，不是「略过一个字符」，也不是「略过私用区」：
    /// 没有码位区间、没有任意单字符通配，所以未登记的字符（相邻私用区码位、未知正文、
    /// 负号 `-` / `−`、顿号、句号、ASCII 字母…）一律让整条字段不成立 —— 宁缺勿错。
    /// 位置也只有这一处：别的槽位或连续两个图标均不成立。其他私用区字符仍须实测后逐个登记。
    static let claudeDisclosureMarkers: [String] = ["\u{e02a}", "\u{e027}", "\u{f003}", ">", "›", "⌄", "▾"]

    /// 图标字符进正则时一律写成 `\uXXXX` 转义文本，理由与 `characterClass` 完全一致：
    /// 私用区 / 不可见字符直接写进源码既不可读，也会跟着探针脚本原样穿过 Apple Event；
    /// 转义文本在 ICU 与 JavaScript 里语义相同。ASCII 字符按常规转义，保持可读。
    private static func claudeMarkerPattern(_ marker: String) -> String {
        marker.unicodeScalars.map { scalar in
            scalar.isASCII
                ? NSRegularExpression.escapedPattern(for: String(Character(scalar)))
                : String(format: "\\u%04X", scalar.value)
        }.joined()
    }

    /// 标题与百分比之间唯一允许出现的「说明字段」白名单（整改 1/3 用它取代了初稿的任意说明行）。
    /// 必须是**完整字面量**：不是前缀、不是通配，也不允许在它前后夹别的正文，所以未知说明行、
    /// 未知栏目标题（`其他额度`）、拆到上一行的负号（`-`）都跨不过去。
    /// 整条白名单目前只有一项来自截图逐字（「当前会话」下面那句），外加同一句的旧英文文案。
    /// Fable 的比例说明不属于这里；只允许在 Fable 这一栏出现。
    /// 页面以后新增说明文案时，把文案原文加进这里即可；在那之前该栏是缺值，不会取到错的数。
    static let claudeDescriptionFields: [String] = [
        // 新中文页「当前会话」的说明（2026-10-11 截图逐字）。
        "从您的第一条消息开始",
        // 同一句的旧英文文案。本轮没有英文页截图可逐字核对，按整改要求一并登记；
        // 文案若与真实英文页不同，它只是永不命中的死字面量，不会放宽任何边界。
        "Since your first message"
    ]

    /// 标题与百分比之间、以及百分比之后唯一允许出现的「重置文本」字段。
    /// 英文旧布局（`Resets in 3h 12m` / `Resets in 5 minutes` / `Resets 2 hours` / `Resets Sep 10:00 AM`）
    /// 和中文倒计时 / `重置时间: …` 直接复用 Codex 整改时建立的同一份字段 —— 那份字段本身是中性的、与供应商无关。
    /// 只有日期、没有时刻的 `Resets Sep 30` 不在白名单里（0.2.15 的 Claude 口径同样不接受），重置就留空，
    /// 本轮不扩这条；
    /// 新中文页多出「星期一05:00 重置」「05:00 重置」这种「星期 + 时刻 + 重置」写法。
    /// 它同时是重置信息的唯一取值来源，所以重置必然与百分比来自同一次匹配、同一个栏目，
    /// 不会从另一个标题或说明句拼接过来。
    ///
    /// 星期与时刻之间允许 `[ \n]*`：截图里 Fable 那栏的 DOM 正是在这里断行（`… · 星期一` / `05:00 重置`），
    /// 所以这是**字段内部**一处明确的、可跨行的结构，而不是「跨行吞正文」—— 中间仍然只许空白，
    /// 任何正文都会让这个字段不成立。取到的文本里那次换行会在 `claudeResetText` 里压回一个空格。
    ///
    /// 0.2.18（2026-10-26 新布局）在这里加两样东西，都只加给 Claude：
    ///   - 星期前缀多一种简称写法：截图是「周一05:00 重置」，旧的「星期一」原样保留；
    ///   - 一条中文**复合**倒计时（`claudeChineseCountdown`）：截图是「1小时 37 分钟后重置」。
    /// 新写法一律**追加**在 `codexResetField` 之后：原先能匹配的文本仍由原来那条先命中，
    /// 取到的重置文本逐字不变（自检里 0.2.16 / 0.2.17 的重置断言全部原样保留）。
    private static let claudeResetField: String = {
        // 星期全称「星期一」与简称「周一」；两者之后都允许一次 DOM 断行再接时刻。
        let weekdayClock = #"(?:(?:星期|周)[一二三四五六日天][ \n]*)?[0-9]{1,2}:[0-9]{2}[ ]?重置"#
        return [codexResetField, weekdayClock, claudeChineseCountdown].joined(separator: "|")
    }()

    /// 中文**复合**倒计时（0.2.18，按 2026-10-26 截图的「1小时 37 分钟后重置」）。
    /// `codexResetField` 里那条中文倒计时只接受「可选的 N天 + 一个单位」，所以 0.2.17 在
    /// 「小时 + 分钟」这种两段写法上整条失配 —— 当前会话因此缺值，页面也可能判不就绪。
    ///
    /// 这里按**合法的降序单位**单独写一条：天 → 小时 → 分钟，每个单位最多出现一次、至少出现一个，
    /// 末尾必须是「后重置」。数字位数、单位与「后重置」仍是精确字面量，放宽只发生在词元边界上
    /// （`codexTokenGap` = 一段空白，可跨行，真实 DOM 会在这里断行）。于是**在这条规则里**：
    ///   - 顺序颠倒（`37分钟 1小时后重置`）、小时或分钟重复（`1小时 2小时后重置`）不是合法顺序；
    ///   - 边界上夹任何正文（`1小时 说明 37 分钟后重置`）或负号这个字段就不成立。
    /// 这条规则是**追加**的，不收紧任何既有写法：`codexResetField` 里「可选 N天 + 一个单位」照旧，
    /// 所以 `2天 3天后重置` 这种天重复仍然被接受，英文 `Resets in 3h 12m` 等写法也照旧兼容 ——
    /// 不要把它说成「所有重复单位都已禁绝」。
    /// **只给 Claude 用**：Codex 的重置字段本轮一个字符都不动（那边没有复合写法的证据，
    /// 它的「5 天 17 小时后重置」本来就由原来那条覆盖）。
    private static let claudeChineseCountdown: String = {
        let gap = codexTokenGap
        func unit(_ name: String) -> String { "[0-9]{1,3}\(gap)\(name)\(gap)" }
        let day = unit("天")
        let hour = unit("小时")
        let minute = unit("分钟")
        return "(?:\(day)(?:\(hour))?(?:\(minute))?|\(hour)(?:\(minute))?|\(minute))后重置"
    }()

    /// 一个栏目的「已使用百分比」口径。捕获组：1 = 百分比之前的重置文本（新中文页在这里），
    /// 2 / 3 = 数值（前缀式「已使用 68%」/ 后缀式「23% used」），4 = 百分比之后的重置文本
    /// （原英文布局把 `Resets in 3h 12m` 写在数值后面）。说明字段不捕获，只是被允许跨过去。
    ///
    /// 结构是一串**定长的白名单槽位**：标题 → 可选已知说明 → 可选已知重置 → 百分比 → 可选已知重置。
    /// 槽位之间只有 `blank`（`[ \n]*`，纯空白、可跨行、顺带吃掉只有空白的行），所以：
    ///   - 两个槽位之间塞不进任何正文 —— 这是整改 1/3 取代「任意说明行」的全部机制，不再有
    ///     `[^\n%]*` 这种通配，也不再需要在说明行开头做 `(?!已知标题)` 前瞻；
    ///   - 前导空白怎么回溯都没用：空白退让出来的位置上必须坐着某个白名单字面量，
    ///     ` 本周 Fable` / `\t本周 Fable` / `\u{feff}本周 Fable` / `\u{fffc}本周 Fable` 一律对不上，
    ///     ICU 与 JavaScript 两端同样 fail closed（初稿的洞 A 就在这里）；
    ///   - 槽位是定长的，所以不存在「多给几行就能跨过去」—— 想跨新文案只能把它登记成已知字段。
    /// 字段结束约束 `(?![ ]*[^ \n])` 要求整条匹配（含可选重置）之后本行只剩空白，
    /// 与开头「标题必须是完整字段」是同一个要求的两端。
    private static func claudeUsedPattern(titles: [String], fable: Bool = false) -> String {
        let labels = titles.map(claudeTitleLiteral).joined(separator: "|")
        let descriptions: String
        if fable {
            // The cap ("up to 50% of your weekly limit") is policy copy,
            // not observed usage. It cannot match the separate used slot.
            let allowance = #"(?:100|[0-9]{1,2})(?:\.[0-9]+)?"#
            descriptions = "(?:Fable 的单独每周限额(?:\(claudeBlank)·)?"
                + "|最多(?:可使用您|为您)(?:的)?每周限额的\(claudeBlank)\(allowance)\(claudeBlank)%)"
        } else {
            descriptions = claudeDescriptionFields.map(asciiCaseInsensitive).joined(separator: "|")
        }
        // 0.2.18 新增的槽位：标题之后一个可选的图标 / 折叠箭头，同样是定长的白名单字面量。
        let markers = claudeDisclosureMarkers.map(claudeMarkerPattern).joined(separator: "|")
        let blank = claudeBlank
        let value = #"(100(?:\.0+)?|[0-9]{1,2}(?:\.[0-9]+)?)"#
        let usedMark = "(?:已使用|\(asciiCaseInsensitive("used")))"
        let percent = "(?:\(usedMark)\(blank)\(value)\(blank)%|\(value)\(blank)%\(blank)\(usedMark))"
        let fieldEnd = "(?![ ]*[^ \\n])"
        return "(?:^|\\n)[ ]*(?:\(labels))[ ]*[:：]?"
            + "(?:\(blank)(?:\(markers)))?"
            + "(?:\(blank)(?:\(descriptions)))?"
            + "(?:\(blank)(\(claudeResetField)))?"
            + blank
            + percent
            + "(?:\(blank)(\(claudeResetField)))?"
            + fieldEnd
    }

    /// 「标题确实单独成行」的口径：标题后面除了可选冒号只剩空白。用的就是取值口径里那条字段结束约束，
    /// 所以「本周 Fable」不算「本周」的标题，说明句前缀也不算标题。
    /// 0.2.18 的箭头槽位**不**加进这条：它只判断「标题是否单独成行」，用来区分「这一栏缺值」
    /// 与「这一栏不存在」。标题行尾真的带箭头时这一栏会从「缺值」变成「不存在」——
    /// 两者都不产出数值，差别只是卡片详情里少列一行，不影响状态栏与任何取值。
    private static func claudeTitlePattern(titles: [String]) -> String {
        let labels = titles.map(claudeTitleLiteral).joined(separator: "|")
        return "(?:^|\\n)[ ]*(?:\(labels))[ ]*[:：]?(?![ ]*[^ \\n])"
    }

    struct ClaudeSectionContract {
        let label: String
        let usedPattern: String
        let titlePattern: String
    }

    /// 每个栏目两条已编译口径，只在首次使用时拼一次。
    static let claudeSectionContracts: [ClaudeSectionContract] = claudeSections.map {
        ClaudeSectionContract(
            label: $0.label,
            usedPattern: claudeUsedPattern(titles: $0.titles, fable: $0.label == ClaudeStatusMetric.fable.label),
            titlePattern: claudeTitlePattern(titles: $0.titles)
        )
    }

    /// Readiness combines the complete per-metric contracts so the Fable
    /// description is never accepted as an intermediate field for All models.
    static let claudeReadyPattern = "(?:" + claudeSectionContracts.map(\.usedPattern).joined(separator: "|") + ")"

    /// Claude 用量解析。每个栏目独立匹配自己的完整字段；解析不出就留空，绝不跨栏目取数、不编造数值。
    static func parseClaude(lines: [String]) -> [ClaudeMetric] {
        let text = codexNormalized(lines.joined(separator: "\n"))
        var metrics: [ClaudeMetric] = claudeSectionContracts.compactMap { claudeSectionMetric($0, in: text) }

        if let index = lines.firstIndex(where: { $0.localizedCaseInsensitiveContains("Daily included routine runs") || $0.contains("每日") }) {
            let window = Array(lines[index..<min(lines.count, index + 6)])
            if let value = window.first(where: { $0.range(of: #"^\d+\s*/\s*\d+$"#, options: .regularExpression) != nil }) {
                metrics.append(ClaudeMetric(label: "Daily included routine runs", usedPercent: nil, value: value, reset: nil))
            }
        }

        if let index = lines.firstIndex(where: { $0.localizedCaseInsensitiveContains("Last updated") || $0.contains("上次更新") }) {
            metrics.append(ClaudeMetric(label: "Last updated", usedPercent: nil, value: lines[index], reset: nil))
        }

        return metrics
    }

    /// 单个栏目：先按完整契约取「数值 + 同一次匹配里的重置文本」；取不到但标题确实单独成行时，
    /// 产出缺值指标（卡片详情里仍能看到这一栏存在，但不会有进度条，也不会进状态栏百分比）；
    /// 标题根本不在页面上就什么都不产出 —— 不存在的栏目不伪造。
    private static func claudeSectionMetric(_ contract: ClaudeSectionContract, in text: String) -> ClaudeMetric? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        // 不加 .caseInsensitive：大小写已经展开进正则，两端因此没有 case folding 这个变量。
        if let regex = try? NSRegularExpression(pattern: contract.usedPattern, options: []),
           let match = regex.firstMatch(in: text, range: range),
           let percent = (group(2, match, text) ?? group(3, match, text)).flatMap({ Double($0) }),
           (0...100).contains(percent) {
            return ClaudeMetric(
                label: contract.label,
                usedPercent: percent,
                value: nil,
                reset: (group(1, match, text) ?? group(4, match, text)).map(resetDisplayText)
            )
        }
        guard let titleRegex = try? NSRegularExpression(pattern: contract.titlePattern, options: []),
              titleRegex.firstMatch(in: text, range: range) != nil else {
            return nil
        }
        return ClaudeMetric(label: contract.label, usedPercent: nil, value: nil, reset: nil)
    }

    /// 重置字段内部允许在已知词元边界上跨换行（Claude 的星期 ↔ 时刻、0.2.17 起 Codex 中文倒计时的
    /// 数字 ↔ 单位 ↔「后重置」），取到的文本因此可能带 `\n`。卡片详情与进度条副标题都是单行控件，
    /// 这里把换行压回一个空格 —— 两个供应商共用这一处，别处不要再各写一份。
    /// 只处理换行：横向空白早在 `codexNormalized` 里压成单个空格了。
    private static func resetDisplayText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\n", with: " ")
    }

    // `resetAfter` 原本只给 Codex 周额度用，重置信息改为与百分比同一次匹配后已无调用方，0.2.15 删除。
    // 0.2.15 的 Claude 辅助函数随本轮契约化一并删除，没有其它调用方：
    //   `extractPercent` / `extractAnyPercent`（逐行取百分比，含「任意百分比」兜底）、
    //   `percentAfter`（标题后 140 字符内任意百分比）、`resetEnglishAfter`（标题后 180 字符内找重置）、
    //   `compact`（把换行也压成空格，会让按行的边界判定失效）、`capture`。
    //   它们的职责现在由 `claudeUsedPattern` / `claudeTitlePattern` 这两条有界口径承担。
}

enum SnapshotRenderer {
    static func plainText(_ snapshot: Snapshot) -> String {
        var lines: [String] = []
        lines.append("\(appName) Snapshot \(appVersion)")
        lines.append("Updated: \(Formatters.date(snapshot.updatedAt))")
        lines.append("Status title: \(snapshot.statusTitle)")
        let mood = snapshot.statusMood(mode: .split, codexMetric: .weekly, claudeMetric: .allModels)
        lines.append("Status mood: \(mood.accessibilityLabel)")
        lines.append("")

        for card in snapshot.cards {
            lines.append("\(card.status.menuPrefix) \(card.displayProvider): \(card.headline)")
            for detail in card.details {
                lines.append("  - \(detail)")
            }
            lines.append("")
        }

        // 只在 CLI 输出里附带实例诊断（候选 PID / 选中 PID / 阶段错误 / 事件计数），供独立复核。
        if !snapshot.diagnosticsLines.isEmpty {
            lines.append("浏览器实例诊断:")
            lines.append(contentsOf: snapshot.diagnosticsLines.map { "  \($0)" })
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }
}

final class SingleInstanceLock {
    private let fileDescriptor: Int32

    private init(fileDescriptor: Int32) {
        self.fileDescriptor = fileDescriptor
    }

    static func acquire() -> SingleInstanceLock? {
        let fm = FileManager.default
        guard let supportURL = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(storageName, isDirectory: true) else {
            return nil
        }

        do {
            try fm.createDirectory(at: supportURL, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let lockURL = supportURL.appendingPathComponent("\(storageName).lock")
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            return nil
        }

        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            return nil
        }

        _ = ftruncate(fd, 0)
        if let data = "\(getpid())\n".data(using: .utf8) {
            data.withUnsafeBytes { buffer in
                if let baseAddress = buffer.baseAddress {
                    _ = Darwin.write(fd, baseAddress, data.count)
                }
            }
        }

        return SingleInstanceLock(fileDescriptor: fd)
    }

    deinit {
        flock(fileDescriptor, LOCK_UN)
        Darwin.close(fileDescriptor)
    }
}

final class QuotaDashboardView: NSView {
    private let snapshot: Snapshot?
    private let style: VisualizationStyle
    private let isRefreshing: Bool
    private let cadenceNote: String?
    private let drawsBackground: Bool

    init(snapshot: Snapshot?, style: VisualizationStyle, isRefreshing: Bool,
         cadenceNote: String? = nil, drawsBackground: Bool = true) {
        self.snapshot = snapshot
        self.style = style
        self.isRefreshing = isRefreshing
        self.cadenceNote = cadenceNote
        self.drawsBackground = drawsBackground
        super.init(frame: NSRect(x: 0, y: 0, width: 430, height: Self.preferredHeight(snapshot: snapshot, style: style, isRefreshing: isRefreshing)))
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    /// The dashboard paints its own semantic colors, so a live system or
    /// user override change must invalidate the existing layer contents.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        if drawsBackground {
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(rect: bounds).fill()
        }

        let padding: CGFloat = 14
        let contentWidth = bounds.width - padding * 2
        var y: CGFloat = 12

        drawText(
            "\(appName)",
            in: NSRect(x: padding, y: y, width: 210, height: 22),
            font: .systemFont(ofSize: 15, weight: .semibold),
            color: .labelColor
        )
        drawText(
            L("diagnostics.style", style.menuTitle),
            in: NSRect(x: bounds.width - padding - 110, y: y + 1, width: 110, height: 18),
            font: .systemFont(ofSize: 12, weight: .medium),
            color: .secondaryLabelColor,
            alignment: .right
        )
        y += 25

        if isRefreshing {
            drawText(
                L("diagnostics.loading"),
                in: NSRect(x: padding, y: y, width: contentWidth, height: 18),
                font: .systemFont(ofSize: 12),
                color: .secondaryLabelColor
            )
        } else if let snapshot {
            let note = cadenceNote.map { " · \($0)" } ?? ""
            drawText(
                L("diagnostics.updated", QuotaDisplay.date(snapshot.updatedAt), note),
                in: NSRect(x: padding, y: y, width: contentWidth, height: 18),
                font: .systemFont(ofSize: 12),
                color: .secondaryLabelColor
            )
        } else {
            drawText(
                L("diagnostics.noData"),
                in: NSRect(x: padding, y: y, width: contentWidth, height: 18),
                font: .systemFont(ofSize: 12),
                color: .secondaryLabelColor
            )
        }
        y += 28

        guard let snapshot else { return }
        for card in snapshot.cards.prefix(4) {
            let height = Self.cardHeight(for: card, style: style)
            drawCard(card, rect: NSRect(x: padding, y: y, width: contentWidth, height: height))
            y += height + 10
        }
    }

    private static func preferredHeight(snapshot: Snapshot?, style: VisualizationStyle, isRefreshing: Bool) -> CGFloat {
        var height: CGFloat = 74
        if isRefreshing {
            height += 8
        }
        guard let snapshot else { return 132 }
        for card in snapshot.cards.prefix(4) {
            height += cardHeight(for: card, style: style) + 10
        }
        return max(160, height + 8)
    }

    /// 沿用上次成功值时标题下方多一行失败原因。
    static let noteHeight: CGFloat = 16

    private static func cardHeight(for card: QuotaCard, style: VisualizationStyle) -> CGFloat {
        let noteExtra: CGFloat = card.note == nil ? 0 : noteHeight
        let progressCount = min(card.progress.count, 6)
        guard progressCount > 0 else { return 108 + noteExtra }

        switch style {
        case .bars, .segments, .ruler:
            return 66 + CGFloat(progressCount) * 48 + noteExtra
        case .rings:
            let rows = Int(ceil(Double(progressCount) / 3.0))
            return 76 + CGFloat(rows) * 84 + noteExtra
        }
    }

    private func drawCard(_ card: QuotaCard, rect: NSRect) {
        if drawsBackground {
            let path = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
            NSColor.controlBackgroundColor.setFill()
            path.fill()
            NSColor.separatorColor.withAlphaComponent(0.45).setStroke()
            path.lineWidth = 1
            path.stroke()
        } else {
            // Keep a single material across the popover, without stacking
            // opaque mini cards that would obscure the desktop blur.
            NSColor.separatorColor.withAlphaComponent(0.55).setFill()
            NSBezierPath(rect: NSRect(x: rect.minX + 14, y: rect.minY,
                                     width: rect.width - 28, height: 1)).fill()
        }

        let dotRect = NSRect(x: rect.minX + 14, y: rect.minY + 17, width: 8, height: 8)
        accentColor(for: card.status).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        drawText(
            QuotaDisplay.provider(card),
            in: NSRect(x: rect.minX + 30, y: rect.minY + 12, width: rect.width - 44, height: 18),
            font: .systemFont(ofSize: 13, weight: .semibold),
            color: .labelColor
        )
        drawText(
            QuotaDisplay.headline(card),
            in: NSRect(x: rect.minX + 14, y: rect.minY + 33, width: rect.width - 28, height: 18),
            font: .systemFont(ofSize: 12),
            color: .secondaryLabelColor
        )

        // 有进度条的卡片不显示 details；沿用上次成功值时必须把本次失败原因单独画出来，否则错误会被进度条吞掉。
        var contentTop: CGFloat = 58
        if let note = card.note {
            drawText(
                note,
                in: NSRect(x: rect.minX + 14, y: rect.minY + 51, width: rect.width - 28, height: 15),
                font: .systemFont(ofSize: 10.5),
                color: .systemOrange
            )
            contentTop += Self.noteHeight
        }
        let content = NSRect(x: rect.minX + 14, y: rect.minY + contentTop, width: rect.width - 28, height: rect.height - contentTop - 8)

        if card.progress.isEmpty {
            drawDetailLines(card.details, rect: content)
        } else {
            switch style {
            case .bars, .segments, .ruler:
                drawBars(card.progress, rect: content)
            case .rings:
                drawRings(card.progress, rect: content)
            }
        }
    }

    private func drawBars(_ progressItems: [QuotaProgress], rect: NSRect) {
        let rowHeight: CGFloat = 48
        var y = rect.minY
        for item in progressItems.prefix(6) {
            drawText(
                QuotaDisplay.metric(item.label),
                in: NSRect(x: rect.minX, y: y, width: rect.width - 110, height: 17),
                font: .systemFont(ofSize: 12, weight: .medium),
                color: .labelColor
            )
            drawText(
                item.valueText,
                in: NSRect(x: rect.maxX - 106, y: y, width: 106, height: 17),
                font: .monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                color: .secondaryLabelColor,
                alignment: .right
            )

            let track = NSRect(x: rect.minX, y: y + 22, width: rect.width, height: 9)
            NSColor.separatorColor.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: track, xRadius: 4.5, yRadius: 4.5).fill()

            let fillWidth = track.width * CGFloat(item.clampedPercent / 100.0)
            if fillWidth > 0 {
                let fillRect = NSRect(x: track.minX, y: track.minY, width: fillWidth, height: track.height)
                accentColor(forRemaining: item.clampedPercent).setFill()
                NSBezierPath(roundedRect: fillRect, xRadius: 4.5, yRadius: 4.5).fill()
            }

            if let detail = QuotaDisplay.detail(item), !detail.isEmpty {
                drawText(
                    detail,
                    in: NSRect(x: rect.minX, y: y + 34, width: rect.width, height: 14),
                    font: .systemFont(ofSize: 10.5),
                    color: .tertiaryLabelColor
                )
            }
            y += rowHeight
        }
    }

    private func drawRings(_ progressItems: [QuotaProgress], rect: NSRect) {
        let columns = 3
        let cellWidth = rect.width / CGFloat(columns)
        let rowHeight: CGFloat = 84
        let radius: CGFloat = 23

        for (index, item) in progressItems.prefix(6).enumerated() {
            let column = index % columns
            let row = index / columns
            let originX = rect.minX + CGFloat(column) * cellWidth
            let originY = rect.minY + CGFloat(row) * rowHeight
            let center = NSPoint(x: originX + cellWidth / 2, y: originY + 27)

            let track = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            track.lineWidth = 6
            NSColor.separatorColor.withAlphaComponent(0.45).setStroke()
            track.stroke()

            let arc = NSBezierPath()
            arc.appendArc(
                withCenter: center,
                radius: radius,
                startAngle: -90,
                endAngle: -90 + CGFloat(360.0 * item.clampedPercent / 100.0),
                clockwise: false
            )
            arc.lineWidth = 6
            accentColor(forRemaining: item.clampedPercent).setStroke()
            arc.stroke()

            drawText(
                "\(Formatters.percentCompact(item.clampedPercent))%",
                in: NSRect(x: center.x - 28, y: center.y - 9, width: 56, height: 18),
                font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                color: .labelColor,
                alignment: .center
            )
            drawText(
                compactLabel(QuotaDisplay.metric(item.label)),
                in: NSRect(x: originX + 4, y: originY + 56, width: cellWidth - 8, height: 17),
                font: .systemFont(ofSize: 10, weight: .medium),
                color: .secondaryLabelColor,
                alignment: .center
            )
            if let detail = QuotaDisplay.detail(item) {
                drawText(
                    compactDetail(detail),
                    in: NSRect(x: originX + 4, y: originY + 70, width: cellWidth - 8, height: 14),
                    font: .systemFont(ofSize: 9),
                    color: .tertiaryLabelColor,
                    alignment: .center
                )
            }
        }
    }

    private func drawDetailLines(_ details: [String], rect: NSRect) {
        let visible = Array(details.prefix(3))
        if visible.isEmpty {
            drawText(
                L("diagnostics.noMetrics"),
                in: NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 18),
                font: .systemFont(ofSize: 11),
                color: .tertiaryLabelColor
            )
            return
        }

        for (index, detail) in visible.enumerated() {
            drawText(
                detail,
                in: NSRect(x: rect.minX, y: rect.minY + CGFloat(index) * 18, width: rect.width, height: 16),
                font: .systemFont(ofSize: 11),
                color: index == 0 ? .secondaryLabelColor : .tertiaryLabelColor
            )
        }
    }

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]
        (text as NSString).draw(in: rect, withAttributes: attributes)
    }

    private func accentColor(for status: StatusLevel) -> NSColor {
        switch status {
        case .ok: return .systemGreen
        case .warning: return .systemOrange
        case .unavailable: return .systemGray
        case .error: return .systemRed
        }
    }

    private func accentColor(forRemaining percent: Double) -> NSColor {
        if percent < 15 { return .systemRed }
        if percent < 35 { return .systemOrange }
        return .systemGreen
    }

    private func compactLabel(_ label: String) -> String {
        label
            .replacingOccurrences(of: "GPT-5.3-Codex-Spark ", with: "Spark ")
            .replacingOccurrences(of: "使用限额", with: "")
            .replacingOccurrences(of: "Current session", with: "Session")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func compactDetail(_ detail: String) -> String {
        detail
            .replacingOccurrences(of: "重置时间: ", with: "")
            .replacingOccurrences(of: "Resets in ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 「本次读取详情」文本：只读已保存的 snapshot（沿用卡片里的本轮阶段 / 错误码 / 原因 / 建议与上次成功时间，
/// 以及实例诊断行），不抓网页。菜单入口与自检共用同一生成函数。
enum ReadDetailsText {
    static func render(snapshot: Snapshot?, style: VisualizationStyle, isRefreshing: Bool, lastRefreshAt: Date?) -> String {
        var lines: [String] = []
        lines.append(L("diagnostics.title", "\(appName) \(appVersion)"))
        lines.append(L("diagnostics.view", style.menuTitle, isRefreshing ? L("diagnostics.refreshing") : L("diagnostics.idle")))
        guard let snapshot else {
            lines.append("")
            lines.append(L("diagnostics.empty"))
            return lines.joined(separator: "\n")
        }
        lines.append(L("diagnostics.current", QuotaDisplay.date(snapshot.updatedAt)))
        if let lastRefreshAt {
            lines.append(L("diagnostics.last", QuotaDisplay.date(lastRefreshAt)))
        }
        lines.append("")
        for card in snapshot.cards where card.provider.hasSuffix("网页额度") {
            lines.append("\(card.status.menuPrefix) \(QuotaDisplay.provider(card)): \(QuotaDisplay.headline(card))")
            if let note = card.note {
                lines.append("  ⚠ \(note)")
            }
            if let confirmedAt = card.confirmedAt {
                lines.append(L("diagnostics.confirmed", QuotaDisplay.date(confirmedAt)))
            } else {
                lines.append(L("diagnostics.notConfirmed"))
            }
            for detail in card.details {
                lines.append("  - \(detail)")
            }
            lines.append("")
        }
        let localCards = snapshot.cards.filter { !$0.provider.hasSuffix("网页额度") }
        if !localCards.isEmpty {
            lines.append(L("diagnostics.local"))
            for card in localCards {
                lines.append("  \(card.status.menuPrefix) \(QuotaDisplay.provider(card)): \(QuotaDisplay.headline(card))")
            }
            lines.append("")
        }
        if !snapshot.diagnosticsLines.isEmpty {
            lines.append(L("diagnostics.browser"))
            lines.append(contentsOf: snapshot.diagnosticsLines.map { "  \($0)" })
            lines.append("")
        }
        lines.append(L("diagnostics.hint"))
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private struct LastGoodWebCard {
        let card: QuotaCard
        let at: Date
    }

    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private let configStore = ConfigStore()
    private let statusIcon = QuotaMenuGlyph.make()
    private var config = AppConfig.defaultValue
    private var snapshot: Snapshot?
    private var isRefreshing = false
    private var refreshTask: Task<Void, Never>?
    private weak var claudeMetricPicker: NSPopUpButton?
    private var visualStyle = VisualizationStyle.load()
    private var railTextSize = QuotaRailTextSize.load()
    private var railRingWeight = QuotaRailRingWeight.load()
    private var refreshCadence = RefreshCadence.load()
    private var statusMode = StatusDisplayMode.load()
    private var codexStatusMetric = CodexStatusMetric.load()
    private var claudeStatusMetric = ClaudeStatusMetric.load()
    private var quotaAppearance = QuotaAppearance.load()
    private var settingsWindow: QuotaSettingsWindow?
    private var quotaSourcePane: QuotaSetupWindow?
    private var onboarding: QuotaOnboarding?
    private var localConnectionReport: QuotaOnboardingReport?
    private var checkingLocalSources = false
    // Keep the last valid reading in memory so a failed refresh does not
    // remove the provider from the rail or present an old value as live.
    private var antigravityReading: QuotaCard?
    private var readingAntigravity = false
    private var antigravityFailure: AntigravityQuota.Failure?
    private var antigravityMetricLabel = UserDefaults.standard.string(forKey: "antigravityRailMetric")
    // Kimi Code: explicit opt-in selection, no last-value fallback (the store
    // clears on any failure and drops late results).
    private let kimiStore = KimiCodeStore()
    private var kimiSelection = KimiCodeQuota.loadSelection()
    private var readingKimi = false
    private let kimiFlow = KimiConnectionFlow()
    private var kimiConnecting: Bool { kimiFlow.connecting }
    private var kimiReadConsent = KimiFirstReadConsent()
    private var kimiConnectMessage: String?
    private var lastKimiAttemptAt: Date?
    private var kimiMetricLabel = UserDefaults.standard.string(forKey: KimiCodeQuota.railMetricKey)
    private var kimiDSHPane: KimiDSHSourcePane?
    // Separate opt-in for the qualified rc.5 local preview, not the old
    // experimental reader. A new state cannot inherit an older preference.
    private var dshWalletEnabled = UserDefaults.standard.bool(forKey: DSHWalletQuota.previewEnabledKey)
    private var dshPreviewVerification = DSHWalletQuota.PreviewVerificationCache<[DSHWalletQuota.PreviewFileStamp]>()
    private var dshPreparedPackage: URL?
    private var dshExpiryTimer: Timer?
    private var dshExpiryAt: Date?
    private let dshWatcher = DSHReceiptWatcher()
    private var firstRunSetupOpen = false
    private var installedDesktopProviders: Set<QuotaSetupWindow.DesktopProvider> = []
    private weak var updateButton: NSButton?
    private var checkingRelease = false
    private var railEnabled = UserDefaults.standard.bool(forKey: "quotaRailEnabled")
    private weak var railCheckbox: NSButton?
    private var rail: QuotaRail?
    private let quotaPopoverDismissal = QuotaPopoverDismissal()
    // Admit only the recognized per-response rollout format. The trend
    // controller still requires separate opt-in before reading local files.
    // v1.1.0 起同样显式准入 Antigravity transcript v1；准入≠读取，仍需用户逐项勾选。
    private lazy var usageTrendReader = UsageTrendReaderAdapter.standard(admitCodexRolloutV171Response: true,
                                                                         admitAntigravityTranscriptV1: true)
    private lazy var glassPopover: QuotaPopover = makeGlassPopover()

    private func makeGlassPopover() -> QuotaPopover {
        let surface = QuotaPopover(
        refresh: { [weak self] in self?.refresh(trigger: .manual) },
        settings: { [weak self] in self?.showSettings() },
        toggleRail: { [weak self] in
            guard let self else { return }
            self.setRailEnabled(!self.railEnabled)
        }
        )
        let reader = usageTrendReader
        let trend = UsageTrendController(supported: reader.supported, load: { source, epoch, calendar, now in
            await reader.load(source, epoch: epoch, calendar: calendar, now: now)
        }, retire: { source, epoch in
            await reader.retire(source, epoch: epoch)
        })
        surface.prepareUsageTrend(trend)
        surface.popover.delegate = self
        return surface
    }

    private var powerSavingEnabled = PowerSavingSetting.load()
    private var systemAsleep = false
    private var screensAsleep = false
    private var lastRefreshStartedAt: Date?
    private var lastSuccessAt: Date?
    private var nextAutoRefreshAt: Date?
    private var pendingManualRefresh = false
    private var lastWakeHandledAt: Date?
    /// 最近一次「读到完整网页」的原始卡片。沿用提示每轮都基于这份原件重建，因此不会逐轮叠加。
    private var lastGoodWebCards: [String: LastGoodWebCard] = [:]
    /// 「本次读取详情」窗口：原生滚动文本视图，按需创建，只显示已保存的 snapshot。
    private var detailsWindow: NSWindow?
    private var detailsTextView: NSTextView?

    /// 当前已保存的展示 snapshot（沿用逻辑之后）。
    var currentSnapshot: Snapshot? { snapshot }

    private var dashboardSnapshot: Snapshot? {
        var extra: [QuotaCard] = []
        if let reading = antigravityReading {
            extra.append(antigravityFailure == nil ? reading : AntigravityQuota.previous(reading))
        }
        if kimiSelection != nil, let card = KimiCodeQuota.card(reading: kimiStore.reading, failure: kimiStore.lastFailure) {
            extra.append(card)
        }
        if let wallet = currentWalletCard() { extra.append(wallet) }
        guard !extra.isEmpty else { return snapshot }
        return Snapshot(updatedAt: snapshot?.updatedAt ?? Date(), cards: (snapshot?.cards ?? []) + extra)
    }

    /// Reads and validates the receipt now; nothing is cached, so an expired,
    /// future-dated or replaced receipt is never shown from memory.
    private func currentWalletCard() -> QuotaCard? {
        guard case let .snapshot(receipt) = currentWalletPreview() else { return nil }
        return DSHWalletQuota.card(receipt)
    }

    private func currentWalletPreview(inspectHostWhenOff: Bool = false) -> DSHWalletQuota.PreviewState {
        let host = (dshWalletEnabled || inspectHostWhenOff) ? dshPreviewHost() : nil
        let result = DSHWalletQuota.previewState(preference: dshWalletEnabled, host: host) {
            guard let directory = DSHWalletQuota.defaultDirectory else { return .unavailable }
            dshWatcher.start(directory: directory.path) { [weak self] in
                self?.rebuildMenu()
                self?.updateQuotaSetup()
            }
            return DSHWalletQuota.readResult(directory: directory)
        }
        switch result {
        case let .snapshot(receipt):
            scheduleWalletExpiry(receipt.observedAt.addingTimeInterval(DSHWalletQuota.maximumAge))
        case .unsupported, .off:
            dshWatcher.stop()
            clearWalletExpiry()
        case .unavailable, .expired:
            clearWalletExpiry()
        }
        return result
    }

    private func clearWalletExpiry() {
        dshExpiryTimer?.invalidate()
        dshExpiryTimer = nil
        dshExpiryAt = nil
    }

    /// Redraw when the shown receipt expires, independent of refresh cadence.
    private func scheduleWalletExpiry(_ date: Date) {
        guard dshExpiryAt != date else { return }
        dshExpiryAt = date
        dshExpiryTimer?.invalidate()
        dshExpiryTimer = Timer.scheduledTimer(withTimeInterval: max(1, date.timeIntervalSinceNow + 0.5), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.dshExpiryAt = nil
                self.rebuildMenu()
                self.updateQuotaSetup()
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        terminateOtherRunningCopies()
        let needsSetup = QuotaSetupWindow.shouldShow(
            configExists: FileManager.default.fileExists(atPath: configStore.configURL.path),
            wasShown: UserDefaults.standard.bool(forKey: QuotaSetupWindow.shownKey)
        )
        config = configStore.loadOrCreate()
        installedDesktopProviders = QuotaSetupWindow.DesktopProvider.installed()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = statusIcon
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.target = self
            button.action = #selector(showQuotaSurface(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        applyStatusTitle("AI")
        rebuildMenu()
        registerPowerObservers()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenLayoutChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: NSApp
        )
        // Time-bound readings (the DSH receipt window) are revalidated at once
        // when the system clock is changed.
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemClockChanged(_:)), name: .NSSystemClockDidChange, object: nil
        )
        if needsSetup {
            firstRunSetupOpen = true
            showQuotaSetup()
        }
        else { refresh(trigger: .manual) }
        scheduleTimer()
    }

    func applicationWillTerminate(_ notification: Notification) {
        quotaPopoverDismissal.stop()
        timer?.invalidate()
        timer = nil
        dshExpiryTimer?.invalidate()
        // A running Kimi read sees its lifetime channel close when this
        // process exits; invalidating the ticket also stops it early.
        kimiStore.disconnect()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        ClaudeCodeUsageStore.shared.flushPersistedCache()
    }

    // MARK: - 电源 / 睡眠事件

    private func registerPowerObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(handleSystemWillSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(handleSystemDidWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(handleScreensDidSleep(_:)), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(handleScreensDidWake(_:)), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePowerStateChanged(_:)),
            name: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil
        )
    }

    @objc private func handleSystemWillSleep(_ notification: Notification) {
        systemAsleep = true
        applyPauseState()
    }

    @objc private func handleSystemDidWake(_ notification: Notification) {
        systemAsleep = false
        handleWake()
    }

    @objc private func handleScreensDidSleep(_ notification: Notification) {
        screensAsleep = true
        applyPauseState()
    }

    @objc private func handleScreensDidWake(_ notification: Notification) {
        screensAsleep = false
        handleWake()
    }

    @objc private func handlePowerStateChanged(_ notification: Notification) {
        // 该通知可能来自任意线程。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduleTimer()
            self.rebuildMenu()
        }
    }

    /// 唤醒处理：多个唤醒通知只生效一次；只有真的过期才补一次刷新，不做堆积补刷。
    private func handleWake() {
        // 系统唤醒与屏幕唤醒的到达顺序不确定：只要还有任一暂停条件成立就先不消耗去重令牌。
        guard autoRefreshPauseReason == nil else {
            rebuildMenu()
            return
        }

        let now = Date()
        if let lastWakeHandledAt, now.timeIntervalSince(lastWakeHandledAt) < 5 {
            if timer == nil {
                scheduleTimer()
            }
            rebuildMenu()
            return
        }
        lastWakeHandledAt = now

        // 唤醒后只有真的过期才补一次；否则只把定时器排到剩余时间，不扎堆补刷。
        if case .fire = schedulerPolicy.decide(now: now, lastRefreshStartedAt: lastRefreshStartedAt) {
            refresh(trigger: .automatic)
        }
        scheduleTimer()
        rebuildMenu()
    }

    private func applyPauseState() {
        if autoRefreshPauseReason != nil {
            timer?.invalidate()
            timer = nil
            nextAutoRefreshAt = nil
        } else if timer == nil {
            scheduleTimer()
        }
        rebuildMenu()
    }

    // MARK: - NSMenuDelegate

    private func recoverScreenStateFromInteraction() {
        // 用户能看到菜单，说明屏幕肯定是亮的；作为睡眠/唤醒通知丢失时的兜底。
        if screensAsleep || systemAsleep {
            screensAsleep = false
            systemAsleep = false
            handleWake()
        }
    }

    /// Left click opens the glass panel; right click keeps a compact native
    /// action menu available for users who prefer standard menu navigation.
    @objc private func showQuotaSurface(_ button: NSStatusBarButton) {
        recoverScreenStateFromInteraction()
        if NSApp.currentEvent?.type == .rightMouseUp {
            if glassPopover.popover.isShown { glassPopover.popover.close() }
            let menu = makeMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
        } else if glassPopover.popover.isShown {
            glassPopover.popover.close()
        } else {
            presentQuotaSurface(from: button)
        }
    }

    private func presentQuotaSurface(from button: NSStatusBarButton) {
        installedDesktopProviders = QuotaSetupWindow.DesktopProvider.installed()
        if let rail { rail.refreshProviderIcons() }
        else { ProviderAppIcon.invalidate() }
        updateGlassPopover()
        glassPopover.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if glassPopover.popover.isShown {
            quotaPopoverDismissal.start(popover: glassPopover.popover, anchor: button)
        } else {
            redrawStatus()
        }
    }

    @objc private func showUsageTrendAction(_ sender: NSMenuItem) { showUsageTrend() }

    private func showUsageTrend() {
        // Present after native menu tracking ends; reuse the anchored popover
        // and its existing local usage consent, not a separate window.
        DispatchQueue.main.async { [weak self] in
            guard let self, let button = self.statusItem?.button else { return }
            self.glassPopover.selectUsage()
            if self.glassPopover.popover.isShown { self.updateGlassPopover() }
            else { self.presentQuotaSurface(from: button) }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        quotaPopoverDismissal.stop()
        glassPopover.usageVisibilityChanged(closing: true)
        redrawStatus()
    }
    func popoverDidShow(_ notification: Notification) {
        glassPopover.usageVisibilityChanged()
        redrawStatus()
    }

    @objc private func screenLayoutChanged(_ notification: Notification) {
        rebuildMenu()
        if railEnabled { rail?.screenLayoutChanged(on: statusItem.button?.window?.screen) }
    }

    private func setRailEnabled(_ enabled: Bool) {
        railEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "quotaRailEnabled")
        railCheckbox?.state = enabled ? .on : .off
        rebuildMenu()
    }

    private func terminateOtherRunningCopies() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.local.aiquotabar")
            where app.processIdentifier != currentPID {
            app.terminate()
        }
    }

    @objc private func refreshMenuAction(_ sender: NSMenuItem) {
        // 手动刷新永远走完整流程：重新 reload 网页并立即取新数据。
        refresh(trigger: .manual)
    }

    /// Move infrequently changed preferences out of the status menu without
    /// changing the saved values, provider collectors or refresh scheduling.
    @objc private func showSettingsAction(_ sender: NSMenuItem) {
        showSettings()
    }

    private func showSettings(tab: String? = nil) {
        if glassPopover.popover.isShown { glassPopover.popover.close() }
        let controller = makeSettingsWindow()
        if let tab { controller.selectTab(tab) }
        installedDesktopProviders = QuotaSetupWindow.DesktopProvider.installed()
        updateQuotaSetup()
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// Build once, independently of presenting the window, so the same
    /// controls and constraints can be checked without opening a live app.
    func makeSettingsWindow() -> QuotaSettingsWindow {
        let controller: QuotaSettingsWindow
        if let settingsWindow {
            controller = settingsWindow
        } else {
            controller = QuotaSettingsWindow(size: NSSize(width: 560, height: 660))
            controller.section(L("settings.display"))
            let launchLanguage = AppLanguage.load(from: .standard)
            controller.picker(L("language.label"), values: AppLanguage.allCases,
                              selected: launchLanguage, label: { $0.title }) { choice in
                choice.save(to: .standard)
            }
            controller.addHint(L("language.restart"))
            controller.picker(L("settings.appearance"), values: QuotaAppearance.allCases,
                              selected: quotaAppearance, label: { $0.title }) { [weak self] mode in
                self?.setQuotaAppearance(mode)
            }
            controller.picker(L("settings.chart"), values: VisualizationStyle.allCases,
                              selected: visualStyle, label: { $0.menuTitle }) { [weak self] style in
                self?.setVisualStyle(style)
            }
            controller.picker(L("settings.menuBar"), values: StatusDisplayMode.allCases,
                              selected: statusMode, label: { $0.menuTitle }) { [weak self] mode in
                self?.setStatusMode(mode)
            }
            claudeMetricPicker = controller.picker(L("settings.claudeMetric"), values: ClaudeStatusMetric.allCases,
                              selected: claudeStatusMetric, label: { $0.menuTitle }) { [weak self] metric in
                self?.setClaudeStatusMetric(metric)
            }
            controller.providerOrder { [weak self] in self?.glassPopover.rebuildProviderOrder() }
            controller.shortcuts([(L("settings.trends"), { [weak self] in self?.showUsageTrend() })])
            railCheckbox = controller.toggle(L("settings.railShow"), enabled: railEnabled) { [weak self] enabled in
                self?.setRailEnabled(enabled)
            }
            controller.picker(L("settings.railSize"), values: QuotaRailTextSize.allCases,
                              selected: railTextSize, label: { $0.title }) { [weak self] size in
                guard let self else { return }
                self.railTextSize = size
                UserDefaults.standard.set(size.rawValue, forKey: QuotaRailTextSize.key)
                self.rebuildMenu()
            }
            controller.picker(L("settings.railWeight"), values: QuotaRailRingWeight.allCases,
                              selected: railRingWeight, label: { $0.title }) { [weak self] weight in
                guard let self else { return }
                self.railRingWeight = weight
                UserDefaults.standard.set(weight.rawValue, forKey: QuotaRailRingWeight.key)
                self.rebuildMenu()
            }
            controller.section(L("settings.refreshPower"))
            controller.picker(L("settings.cadence"), values: RefreshCadence.allCases,
                              selected: refreshCadence, label: { $0.menuTitle }) { [weak self] cadence in
                self?.setRefreshCadence(cadence)
            }
            controller.toggle(L("settings.powerSaving"), enabled: powerSavingEnabled) { [weak self] enabled in
                self?.setPowerSaving(enabled)
            }
            controller.section(L("settings.diagnostics"))
            controller.shortcuts([
                (L("settings.openConfig"), { [weak self] in self?.configStore.openConfigFile() }),
                (L("settings.readDetails"), { [weak self] in self?.showReadDetails() })
            ])
            controller.section(L("settings.software"))
            updateButton = controller.updateRow(version: appVersion) { [weak self] in self?.checkForUpdates() }
            refreshUpdateButton()
            settingsWindow = controller
            quotaSourcePane = QuotaSetupWindow(host: controller, verify: { [weak self] in self?.checkLocalSources() },
               readAntigravity: { [weak self] in self?.readAntigravityFromSetup() },
               readAntigravityDesktop: { [weak self] in self?.readAntigravityFromSetup(desktopOnly: true) },
               showGuide: { [weak self] in self?.showQuotaSetup() },
               setClaudeBackground: { [weak self] in self?.setClaudeBackgroundRefresh($0) })
            kimiDSHPane = KimiDSHSourcePane(
                host: controller,
                connectKimi: { [weak self] in self?.connectKimiCode() },
                kimiHelp: { [weak self] in self?.showKimiInstallHelp() },
                readKimi: { [weak self] in self?.refreshKimi(.kimiReadButton) },
                disconnectKimi: { [weak self] in self?.disconnectKimiCode() },
                setDSH: { [weak self] in self?.setDSHWalletEnabled($0) },
                dshEnabled: dshWalletEnabled,
                showDSHGuide: { [weak self] in self?.showDSHGuide() })
            controller.onFocus = { [weak self] in self?.updateQuotaSetup() }
        }
        controller.window?.appearance = quotaAppearance.override
        return controller
    }

    private func updateQuotaSetup() {
        let trusted = AXIsProcessTrusted()
        if trusted, antigravityFailure == .permission { antigravityFailure = .viewUnavailable }
        let checking = checkingLocalSources || isRefreshing
        onboarding?.update(checking: checking || readingAntigravity, trusted: trusted)
        let latestText = localConnectionReport.map { $0.summary + "。 " + $0.detail(trusted: trusted) }
        quotaSourcePane?.update(snapshot: dashboardSnapshot, checking: checking,
                    installed: installedDesktopProviders, trusted: trusted, readingAntigravity: readingAntigravity,
                    antigravityFailure: antigravityFailure, batchResult: latestText,
                    cliAvailable: AntigravityCLIQuota.executable() != nil)
        kimiDSHPane?.update(kimiDSHState())
    }

    // MARK: - Kimi Code and DSH wallet

    private func kimiDSHState() -> KimiDSHSourcePane.State {
        var state = KimiDSHSourcePane.State()
        state.kimiConnected = kimiSelection != nil
        state.kimiBusy = kimiFlow.busy || readingKimi
        if let selection = kimiSelection {
            state.kimiPaths = L("kimi.paths", selection.node.path, selection.entry.path)
        }
        if kimiConnecting {
            state.kimiStatus = L("kimi.checkingInstall")
        } else if kimiFlow.locating {
            state.kimiStatus = L("kimi.searching")
        } else if kimiFlow.preselection != nil {
            state.kimiStatus = L("kimi.confirmCLI")
        } else if kimiFlow.hasPinInFlight {
            state.kimiStatus = L("kimi.stopping")
        } else if kimiSelection == nil {
            state.kimiStatus = kimiConnectMessage ?? L("common.disconnected")
        } else if readingKimi {
            state.kimiStatus = L("common.reading")
        } else if let message = kimiConnectMessage {
            state.kimiStatus = L("kimi.kept", message)
        } else if kimiReadConsent.awaiting {
            state.kimiStatus = L("kimi.verified")
        } else if let reading = kimiStore.reading {
            let windows = reading.windows.map { "\(QuotaDisplay.metric($0.kind.title)) \(Formatters.percentCompact($0.remainingPercent))%" }
            state.kimiStatus = L("kimi.readingAt", QuotaDisplay.date(reading.observedAt, timeOnly: true), windows.joined(separator: "  "))
        } else if let failure = kimiStore.lastFailure {
            state.kimiStatus = L("kimi.unavailable", QuotaDisplay.kimiError(failure))
        } else {
            state.kimiStatus = L("kimi.waiting")
        }
        state.dshEnabled = dshWalletEnabled
        let preview = currentWalletPreview(inspectHostWhenOff: true)
        state.dshPreviewAvailable = preview != .unsupported
        switch preview {
        case .unsupported:
            state.dshStatus = L("setup.desktopRequired")
        case .off:
            state.dshStatus = L("dsh.off")
        case .unavailable:
            state.dshStatus = L("dsh.noReceipt")
        case .expired:
            state.dshStatus = L("dsh.expired")
        case let .snapshot(receipt):
            switch receipt.status {
            case .signedOut: state.dshStatus = L("dsh.signedOut")
            case .failed: state.dshStatus = L("dsh.failed")
            default:
                let card = DSHWalletQuota.card(receipt)
                state.dshStatus = "\(QuotaDisplay.headline(card)) · \(QuotaDisplay.walletValue(card))"
            }
        }
        return state
    }

    /// One Kimi read at a time, independent of the main refresh so a slow CLI
    /// never holds the rest of the dashboard. Background reads are rate limited.
    private func refreshKimi(_ trigger: KimiReadTrigger) {
        guard let selection = kimiSelection, !readingKimi, !kimiFlow.busy else { return }
        if !trigger.urgent, let last = lastKimiAttemptAt, Date().timeIntervalSince(last) < KimiCodeQuota.automaticInterval { return }
        guard kimiReadConsent.authorizeRead(trigger, persist: { KimiCodeQuota.saveSelection(selection) }) else { return }
        kimiConnectMessage = nil
        readingKimi = true
        lastKimiAttemptAt = Date()
        let store = kimiStore
        let ticket = store.begin(fingerprint: selection.fingerprint)
        updateQuotaSetup()
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: trigger.urgent ? .userInitiated : .utility) {
                KimiCodeQuota.read(selection: selection, cancelled: { !store.isCurrent(ticket) })
            }.value
            store.finish(ticket, result)
            guard let self else { return }
            self.readingKimi = false
            self.rebuildMenu()
            self.updateQuotaSetup()
        }
    }

    private func connectKimiCode() {
        guard let window = settingsWindow?.window, window.attachedSheet == nil,
              !kimiFlow.busy, !readingKimi else { return }
        // No execution until the user approves the exact detected pair.
        let started = kimiFlow.preselectFixed(ticket: kimiFlow.begin(), drained: { [weak self] in self?.updateQuotaSetup() }) {
            [weak self, weak window] result in
            guard let self else { return }
            switch result {
            case let .success(shown):
                guard let window, window.isVisible, window.attachedSheet == nil else {
                    self.kimiFlow.cancel(shown)
                    self.updateQuotaSetup()
                    return
                }
                self.confirmKimiPreselection(shown, in: window)
            case let .failure(failure):
                self.finishKimiPin(.failure(failure))
                self.showKimiInstallHelp()
            }
        }
        if started { updateQuotaSetup() }
    }

    private func confirmKimiPreselection(_ shown: KimiConnectionFlow.Preselection, in window: NSWindow) {
        updateQuotaSetup()
        let alert = NSAlert()
        alert.messageText = L("kimi.confirm")
        alert.informativeText = L("kimi.confirmBody", shown.pair.node, shown.pair.entry)
        // Enter on the initial sheet must not implicitly grant the first read.
        let approve = alert.addButton(withTitle: L("kimi.trust"))
        let cancel = alert.addButton(withTitle: L("common.cancel"))
        approve.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.kimiFlow.pinPreselected(shown, drained: { [weak self = self] in self?.updateQuotaSetup() }) {
                    [weak self = self] in self?.finishKimiPin($0)
                }
            } else {
                self.kimiFlow.cancel(shown)
            }
            self.updateQuotaSetup()
        }
    }

    /// A failed replacement leaves the old connection intact. Saving the
    /// new pin occurs only through the Kimi-specific first-read gate.
    private func finishKimiPin(_ result: Result<KimiCodeSelection, KimiCodeFailure>) {
        switch result {
        case let .success(selection):
            kimiSelection = selection
            kimiReadConsent.stage()
            kimiStore.reconfigure()
            lastKimiAttemptAt = nil
            kimiConnectMessage = nil
            refreshKimi(.confirmedSelection)
        case let .failure(failure):
            kimiConnectMessage = failure == .notConfigured
                ? L("kimi.unsupportedInstall")
                : L("kimi.validation", QuotaDisplay.kimiError(failure))
        }
        rebuildMenu()
        updateQuotaSetup()
    }

    private func showKimiInstallHelp() {
        guard let window = settingsWindow?.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("kimi.install")
        alert.informativeText = L("kimi.installBody")
        alert.addButton(withTitle: L("kimi.officialInstructions"))
        alert.addButton(withTitle: L("common.close"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "https://www.kimi.com/code/docs/en/kimi-code-cli/guides/getting-started")!)
            }
        }
    }

    private func disconnectKimiCode() {
        kimiFlow.invalidate()
        kimiReadConsent = KimiFirstReadConsent()
        kimiSelection = nil
        KimiCodeQuota.saveSelection(nil)
        kimiStore.disconnect()
        kimiConnectMessage = nil
        lastKimiAttemptAt = nil
        rebuildMenu()
        updateQuotaSetup()
    }

    @objc private func systemClockChanged(_ notification: Notification) {
        dshExpiryAt = nil
        rebuildMenu()
        updateQuotaSetup()
    }

    /// v1.1.1「后台主动刷新 Claude 额度」开关：写入偏好后立即刷新一次。
    /// 开启：先重置钥匙串 30 分钟退避（用户主动操作可立即重试，R1），本轮刷新经
    /// `LocalQuota.readClaudeCombined` 取主动卡片（首次无缓存，直接联网一次）。
    /// 关闭：先清除内存中的主动缓存，再刷新回纯被动视图；之后不再读凭据、不再联网。
    private func setClaudeBackgroundRefresh(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: ClaudeOAuthQuota.enabledKey)
        Task { @MainActor [weak self] in
            if enabled { await ClaudeOAuthQuotaClient.shared.resetKeychainBackoff() }
            else { await ClaudeOAuthQuotaClient.shared.clearCache() }
            self?.refresh(trigger: .manual)
        }
    }

    private func setDSHWalletEnabled(_ enabled: Bool) {
        if enabled {
            // An explicit enable or check asks for a fresh static proof.
            dshPreviewVerification = .init()
            guard DSHWalletQuota.supportsPreview(dshPreviewHost()) else { rebuildMenu(); return }
        }
        dshWalletEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: DSHWalletQuota.previewEnabledKey)
        if !enabled {
            dshWatcher.stop()
            clearWalletExpiry()
        }
        rebuildMenu()
        updateQuotaSetup()
    }

    /// Resolve the exact desktop bundle, not a CLI on PATH or a shell
    /// command. Discovery and opening do not inspect its profile.
    private static func dshDesktopApplication() -> URL? {
        let provider = QuotaSetupWindow.DesktopProvider.deepSeek
        guard let app = provider.appURL, app.isFileURL,
              Bundle(url: app)?.bundleIdentifier == provider.bundleID else { return nil }
        return app
    }

    private func dshPreviewHost() -> DSHWalletQuota.PreviewHost? {
        DSHWalletQuota.installedPreviewHost(cache: &dshPreviewVerification)
    }

    private func showDSHGuide(package: URL? = nil, note: String? = nil) {
        guard let window = settingsWindow?.window, window.attachedSheet == nil else { return }
        let package = package ?? dshPreparedPackage
        let app = Self.dshDesktopApplication()
        let canPreview = DSHWalletQuota.supportsPreview(dshPreviewHost())
        let alert = NSAlert()
        alert.messageText = L("dsh.connect")
        alert.informativeText = note ?? (canPreview ? L("dsh.receiptHint") : L("dsh.previewUnavailable"))
        alert.accessoryView = DSHWalletGuideView(frame: NSRect(x: 0, y: 0, width: 385, height: 230))
        enum Action { case preview, copy, open, advanced, close }
        var actions: [Action] = []
        func button(_ title: String, _ action: Action) {
            actions.append(action)
            let button = alert.addButton(withTitle: title)
            // Merely opening the sheet must not make an incidental Return opt in.
            if action == .preview { button.keyEquivalent = "" }
        }
        if canPreview {
            button(dshWalletEnabled ? L("dsh.checkReceipt") : L("dsh.enablePreview"), .preview)
        }
        button(app == nil ? L("dsh.copyPackage") : L("dsh.copyOpen"), .copy)
        if !canPreview { button(app == nil ? L("dsh.desktopHelp") : L("dsh.open"), .open) }
        button(L("dsh.advanced"), .advanced)
        button(L("common.close"), .close)
        alert.beginSheetModal(for: window) { [weak self] response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard let self, actions.indices.contains(index) else { return }
            let action = actions[index]
            DispatchQueue.main.async {
                switch action {
                case .preview:
                    self.setDSHWalletEnabled(true)
                case .copy:
                    do {
                        let prepared = try Self.prepareDSHSetupPackage()
                        self.dshPreparedPackage = prepared
                        // Only this explicit action writes a path to the pasteboard.
                        NSPasteboard.general.clearContents()
                        guard NSPasteboard.general.setString(prepared.path, forType: .string) else {
                            self.showDSHGuide(package: prepared, note: L("dsh.notCopied"))
                            return
                        }
                        if let app {
                            self.openDSHDesktop(app, package: prepared)
                        } else {
                            self.showDSHGuide(package: prepared, note: L("dsh.copied"))
                        }
                    } catch {
                        self.showDSHGuide(package: package, note: L("dsh.packageError"))
                    }
                case .open:
                    if let app {
                        self.openDSHDesktop(app, package: package)
                    } else {
                        NSWorkspace.shared.open(URL(string: "https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.2.2-rc.5/apps/desktop/README.md")!)
                    }
                case .advanced:
                    self.showDSHDesktopCLI(package: package)
                case .close: break
                }
            }
        }
    }

    private func openDSHDesktop(_ app: URL, package: URL?) {
        guard Self.dshDesktopApplication() == app else {
            showDSHGuide(package: package, note: L("dsh.locationChanged"))
            return
        }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) {
            [weak self] _, error in
            guard error != nil else { return }
            DispatchQueue.main.async { self?.showDSHGuide(package: package, note: L("dsh.openFailed")) }
        }
    }

    private static func prepareDSHSetupPackage() throws -> URL {
        guard let source = Bundle.main.resourceURL?.appendingPathComponent("Extensions/DeepSeekHarnessQuota", isDirectory: true),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { throw DSHSetupPackage.Failure.unavailable }
        let root = support.appendingPathComponent("TokenViewer Extension Packages", isDirectory: true)
        return try DSHSetupPackage.prepare(from: source, in: root)
    }

    private func showDSHDesktopCLI(package: URL?) {
        guard let window = settingsWindow?.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("dsh.desktopCLI")
        alert.informativeText = L("dsh.desktopBody")
        if let app = Self.dshDesktopApplication() {
            let runtime = app.appendingPathComponent(DSHSetupPackage.runtimeRelativePath).path
            if FileManager.default.isExecutableFile(atPath: runtime) {
                alert.informativeText += "\n\n" + L("dsh.remove", DSHSetupPackage.desktopCommand(runtime: runtime, action: .remove))
                if let package {
                    let field = NSTextField(wrappingLabelWithString: DSHSetupPackage.desktopCommand(runtime: runtime, action: .add(package.path)))
                    field.frame = NSRect(x: 0, y: 0, width: 420, height: 92)
                    field.isSelectable = true
                    field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                    alert.informativeText += L("dsh.commandBelow")
                    alert.accessoryView = field
                } else {
                    alert.informativeText += L("dsh.copyFirst")
                }
            } else {
                alert.informativeText += L("dsh.missingCLI")
            }
        } else {
            alert.informativeText += L("dsh.missingApp")
        }
        alert.addButton(withTitle: L("dsh.back"))
        alert.addButton(withTitle: L("common.close"))
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn {
                DispatchQueue.main.async { self?.showDSHGuide(package: package) }
            }
        }
    }

    private func showQuotaSetup() {
        if let window = onboarding?.window, window.isVisible { window.makeKeyAndOrderFront(nil); return }
        let guide = QuotaOnboarding(appearance: quotaAppearance)
        onboarding = guide
        guide.onCheck = { [weak self] in self?.checkLocalSources() }
        guide.onReadDesktop = { [weak self] in self?.readAntigravityFromSetup(desktopOnly: true) }
        guide.onPermission = QuotaSetupWindow.requestAccessibilityPermission
        guide.onSources = { [weak self] in self?.showSettings(tab: QuotaSetupWindow.tabTitle) }
        guide.onDone = { [weak self] in
            guard let self, let anchor = self.statusItem?.button else { return }
            self.showQuotaSurface(anchor)
        }
        guide.onFocus = { [weak self] in self?.updateQuotaSetup() }
        guide.onClose = { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(true, forKey: QuotaSetupWindow.shownKey)
            if self.firstRunSetupOpen {
                self.firstRunSetupOpen = false
                self.applyPauseState()
            }
        }
        updateQuotaSetup()
        NSApp.activate(ignoringOtherApps: true)
        guide.showWindow(nil)
        guide.window?.makeKeyAndOrderFront(nil)
    }

    private func readAntigravityFromSetup(desktopOnly: Bool = false) {
        guard !readingAntigravity, !checkingLocalSources, !isRefreshing else { return }
        readingAntigravity = true
        updateQuotaSetup()
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.detectAntigravity(allowDesktop: true, desktopOnly: desktopOnly)
            }.value
            guard let self else { return }
            self.readingAntigravity = false
            self.applyAntigravityResult(result)
            if var report = self.localConnectionReport {
                report.antigravity = (try? result.get()) != nil
                report.failure = self.antigravityFailure
                self.localConnectionReport = report
                self.onboarding?.receive(report, trusted: AXIsProcessTrusted())
            }
            self.rebuildMenu()
            if self.pendingManualRefresh {
                self.pendingManualRefresh = false
                self.refresh(trigger: .manual)
            }
        }
    }

    /// Automatic refresh never inspects another app's UI. Explicit reads may
    /// use the authorized Models pane when the CLI is not installed.
    nonisolated private static func detectAntigravity(allowDesktop: Bool, desktopOnly: Bool = false) -> Result<QuotaCard, AntigravityQuota.Failure> {
        let useCLI = !desktopOnly && (!allowDesktop || AntigravityCLIQuota.executable() != nil)
        do {
            if useCLI {
                return .success(try AntigravityCLIQuota.read())
            }
            return .success(try AntigravityQuota.read())
        } catch { return .failure((error as? AntigravityQuota.Failure) ?? (useCLI ? .cliUnavailable : .ambiguous)) }
    }

    private func applyAntigravityResult(_ result: Result<QuotaCard, AntigravityQuota.Failure>) {
        switch result {
        case let .success(card):
            antigravityReading = card
            antigravityFailure = nil
        case let .failure(reason):
            antigravityFailure = reason
        }
    }

    /// Test available local paths only. Leave browser mode, permissions and
    /// settings unchanged; missing sources never replace valid older data.
    private func checkLocalSources() {
        guard !checkingLocalSources, !readingAntigravity, !isRefreshing else { return }
        installedDesktopProviders = QuotaSetupWindow.DesktopProvider.installed()
        let includeAntigravity = installedDesktopProviders.contains(.antigravity) || AntigravityCLIQuota.executable() != nil
        let metric = claudeStatusMetric
        checkingLocalSources = true
        updateQuotaSetup()
        Task { @MainActor [weak self] in
            let (local, desktop) = await Task.detached(priority: .userInitiated) {
                let desktop = includeAntigravity ? Self.detectAntigravity(allowDesktop: true) : nil
                // 一键检测属于用户主动操作：主动通道允许 30 秒最小间隔（force），常规后台仍守 5 分钟；
                // 开关开启时先重置钥匙串 30 分钟退避，让这次点击能立即重新请求系统授权（R1）。
                if ClaudeOAuthQuota.isEnabled() { await ClaudeOAuthQuotaClient.shared.resetKeychainBackoff() }
                let claude = await LocalQuota.readClaudeCombined(metric: metric, force: true)
                let cards = [claude, LocalQuota.readCodex()].compactMap { $0 }
                return (cards, desktop)
            }.value
            guard let self else { return }
            self.checkingLocalSources = false
            if let desktop { self.applyAntigravityResult(desktop) }
            let verified = local.filter { !$0.progress.isEmpty || $0.codexCreditsBalance != nil }
            if metric == self.claudeStatusMetric, !verified.isEmpty {
                let updatedKeys = Set(verified.map(\.provider))
                let existing = self.snapshot?.cards.filter { !updatedKeys.contains($0.provider) } ?? []
                self.snapshot = Snapshot(updatedAt: Date(), cards: existing + verified,
                                         diagnosticsLines: self.snapshot?.diagnosticsLines ?? [])
            }
            let report = QuotaOnboardingReport(
                codex: verified.contains { $0.provider == QuotaRailProvider.codex.key },
                claude: verified.contains { $0.provider == QuotaRailProvider.claude.key },
                antigravity: desktop.map { (try? $0.get()) != nil } == true,
                hasAntigravity: includeAntigravity, failure: self.antigravityFailure
            )
            self.localConnectionReport = report
            self.onboarding?.receive(report, trusted: AXIsProcessTrusted())
            self.rebuildMenu()
            if self.pendingManualRefresh {
                self.pendingManualRefresh = false
                self.refresh(trigger: .manual)
            }
        }
    }

    @objc private func checkForUpdatesAction(_ sender: NSMenuItem) { checkForUpdates() }

    /// Coalesce repeat clicks across Settings and the menu. Update lookup is
    /// independent of quota refresh, sleep scheduling and account data.
    private func checkForUpdates() {
        guard !checkingRelease else { return }
        checkingRelease = true
        refreshUpdateButton()
        Task { [weak self] in
            let result: Result<ReleaseUpdate.Outcome, Error>
            do { result = .success(try await ReleaseUpdate.check(installed: appVersion)) }
            catch { result = .failure(error) }
            DispatchQueue.main.async { [weak self] in self?.showUpdateResult(result) }
        }
    }

    private func refreshUpdateButton() {
        updateButton?.title = checkingRelease ? L("update.checking") : L("common.checkUpdate")
        updateButton?.isEnabled = !checkingRelease
    }

    private func showUpdateResult(_ result: Result<ReleaseUpdate.Outcome, Error>) {
        let alert = NSAlert()
        var link: URL?
        switch result {
        case let .success(.newer(tag, page)):
            alert.messageText = L("update.found", tag)
            alert.informativeText = L("update.installed", appVersion)
            link = page
        case let .success(.noNewerStableRelease(tag)):
            alert.messageText = L("update.noNewer")
            alert.informativeText = L("update.comparison", appVersion, tag)
        case .success(.noPublicStableRelease):
            alert.messageText = L("update.noPublic")
            alert.informativeText = L("update.confirm")
            link = ReleaseUpdate.releases
        case let .failure(error):
            alert.messageText = L("update.error")
            if case ReleaseUpdate.Failure.rateLimited = error {
                alert.informativeText = L("update.rateLimited")
            } else {
                alert.informativeText = L("update.network")
            }
            link = ReleaseUpdate.releases
        }
        alert.addButton(withTitle: link == nil ? L("common.ok") : L("update.open"))
        if link != nil { alert.addButton(withTitle: L("common.close")) }
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            self?.checkingRelease = false
            self?.refreshUpdateButton()
            if response == .alertFirstButtonReturn, let link { NSWorkspace.shared.open(link) }
        }
        if let window = settingsWindow?.window, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            finish(alert.runModal())
        }
    }

    /// Updating the content in place never triggers a quota refresh. The
    /// native status button and menu chrome continue to follow macOS.
    private func setQuotaAppearance(_ mode: QuotaAppearance) {
        quotaAppearance = mode
        mode.save()
        settingsWindow?.window?.appearance = mode.override
        detailsWindow?.appearance = mode.override
        rebuildMenu()
    }

    /// 保存本机刷新结果和时间，不把历史网页读数合并回当前快照。
    @discardableResult
    func store(latest: Snapshot) -> Snapshot {
        let displaySnapshot = latest
        snapshot = displaySnapshot
        lastSuccessAt = displaySnapshot.updatedAt
        return displaySnapshot
    }

    /// 「本次读取详情」的完整文本：只读当前已保存的 snapshot，不抓网页。
    func readDetailsText() -> String {
        ReadDetailsText.render(snapshot: snapshot, style: visualStyle, isRefreshing: isRefreshing, lastRefreshAt: lastSuccessAt)
    }

    /// 原生滚动文本窗口，避免改动仪表盘布局；每次打开都从已保存的 snapshot 重新生成文本。
    private func showReadDetails() {
        let text = readDetailsText()
        if detailsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 660, height: 540),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.title = "\(appName) · 本次读取详情"
            window.appearance = quotaAppearance.override
            window.isReleasedWhenClosed = false
            window.center()
            let scrollView = NSScrollView(frame: window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 660, height: 540))
            scrollView.autoresizingMask = [.width, .height]
            scrollView.hasVerticalScroller = true
            scrollView.borderType = .noBorder
            let textView = NSTextView(frame: scrollView.bounds)
            textView.isEditable = false
            textView.isSelectable = true
            textView.isRichText = false
            textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            textView.textContainerInset = NSSize(width: 12, height: 12)
            textView.autoresizingMask = [.width]
            textView.isVerticallyResizable = true
            textView.isHorizontallyResizable = false
            textView.textContainer?.widthTracksTextView = true
            scrollView.documentView = textView
            window.contentView = scrollView
            detailsWindow = window
            detailsTextView = textView
        }
        detailsTextView?.string = text
        detailsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 刷新结束时，若详情窗口正打开则用新保存的 snapshot 重新生成文本（仍不抓网页）。
    private func refreshReadDetailsWindowIfVisible() {
        guard detailsWindow?.isVisible == true else { return }
        detailsTextView?.string = readDetailsText()
    }

    private func setPowerSaving(_ enabled: Bool) {
        powerSavingEnabled = enabled
        PowerSavingSetting.save(powerSavingEnabled)
        scheduleTimer()
        rebuildMenu()
    }


    @objc private func revealSetupScriptAction(_ sender: NSMenuItem) {
        if let script = Bundle.main.resourceURL?.appendingPathComponent("Scripts/set-key.sh"),
           FileManager.default.fileExists(atPath: script.path) {
            NSWorkspace.shared.activateFileViewerSelecting([script])
        } else {
            NSWorkspace.shared.open(configStore.applicationSupportURL)
        }
    }

    @objc private func openOpenAIUsageAction(_ sender: NSMenuItem) {
        if let url = URL(string: "https://platform.openai.com/usage") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAnthropicUsageAction(_ sender: NSMenuItem) {
        if let url = URL(string: "https://console.anthropic.com/settings/usage") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitAction(_ sender: NSMenuItem) {
        NSApp.terminate(nil)
    }

    private func setVisualStyle(_ style: VisualizationStyle) {
        visualStyle = style
        style.save()
        refreshReadDetailsWindowIfVisible()
        rebuildMenu()
    }

    private func setRefreshCadence(_ cadence: RefreshCadence) {
        refreshCadence = cadence
        cadence.save()
        scheduleTimer()
        rebuildMenu()
        refresh(trigger: .manual)
    }

    private func setStatusMode(_ mode: StatusDisplayMode) {
        statusMode = mode
        mode.save()
        if let snapshot {
            applyStatusDisplay(snapshot)
        } else {
            applyStatusTitle("AI")
        }
        rebuildMenu()
    }

    private func setClaudeStatusMetric(_ metric: ClaudeStatusMetric) {
        guard claudeStatusMetric != metric else { return }
        claudeStatusMetric = metric
        metric.save()
        if let index = ClaudeStatusMetric.allCases.firstIndex(of: metric) {
            claudeMetricPicker?.selectItem(at: index)
        }
        if let snapshot {
            applyStatusDisplay(snapshot)
        }
        rebuildMenu()
        // Clicking a row with an available value switches immediately.
        // Re-query only when the newly selected source needs data or when
        // a running result was computed for a different metric.
        if isRefreshing || snapshot?.claudeHint(metric: metric) == nil {
            refreshTask?.cancel()
            refresh(trigger: .manual)
        }
    }

    // MARK: - 自动刷新节奏

    private var schedulerPolicy: RefreshSchedulerPolicy {
        RefreshSchedulerPolicy(
            baseInterval: refreshCadence.seconds,
            powerSavingEnabled: powerSavingEnabled,
            lowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            systemAsleep: systemAsleep,
            screensAsleep: screensAsleep
        )
    }

    private var effectiveRefreshInterval: TimeInterval {
        schedulerPolicy.effectiveInterval
    }

    private var isLowPowerRelaxed: Bool {
        schedulerPolicy.isLowPowerRelaxed
    }

    private var autoRefreshPauseReason: String? {
        firstRunSetupOpen ? L("menu.firstRun") : schedulerPolicy.pauseReason
    }

    /// 一次性定时器 + 每轮重排：间隔可随低电量状态变化，手动刷新后自动顺延，也不会出现补刷堆积。
    private func scheduleTimer() {
        timer?.invalidate()
        timer = nil
        nextAutoRefreshAt = nil

        guard !firstRunSetupOpen,
              let delay = schedulerPolicy.nextDelay(now: Date(), lastRefreshStartedAt: lastRefreshStartedAt) else {
            return
        }
        let scheduled = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleTimerFired() }
        }
        // 约 10% 容差，让系统把唤醒合并到其它定时器上。
        scheduled.tolerance = max(1, delay * 0.1)
        RunLoop.main.add(scheduled, forMode: .default)
        timer = scheduled
        nextAutoRefreshAt = Date().addingTimeInterval(delay)
    }

    private func handleTimerFired() {
        // 手动刷新可能刚刚跑过：按 lastRefreshStartedAt 复核，没到期就只顺延，不重复 reload 网页。
        switch schedulerPolicy.decide(now: Date(), lastRefreshStartedAt: lastRefreshStartedAt) {
        case .paused:
            rebuildMenu()
        case .wait:
            scheduleTimer()
        case .fire:
            if isRefreshing {
                // 上一轮刷新还没结束（比如网页很慢）：记为一次尝试并等一个完整间隔，避免 15 秒一次空转。
                lastRefreshStartedAt = Date()
            } else {
                refresh(trigger: .automatic)
            }
            scheduleTimer()
        }
    }

    private func refresh(trigger: RefreshTrigger) {
        // 暂停期间不做自动刷新；手动刷新可以越过暂停状态。
        if trigger == .automatic, autoRefreshPauseReason != nil {
            return
        }
        // 防重入：正在刷新时最多只累积一个待处理的手动请求，不做无限重试。
        guard !isRefreshing, !checkingLocalSources, !readingAntigravity else {
            if trigger == .manual {
                pendingManualRefresh = true
            }
            return
        }

        isRefreshing = true
        lastRefreshStartedAt = Date()
        applyStatusTitle("AI ...")
        glassPopover.requestUsageTrend()
        refreshKimi(.dashboard(urgent: trigger == .manual))
        rebuildMenu()

        // 自动刷新用 utility 优先级，手动刷新用 userInitiated。
        let priority: TaskPriority = trigger == .manual ? .userInitiated : .utility
        let metric = claudeStatusMetric
        let shouldReadAntigravity = AntigravityCLIQuota.executable() != nil
            || antigravityReading?.quotaSourceLabel == AntigravityCLIQuota.sourceLabel
        refreshTask = Task(priority: priority) { [self] in
            let latestConfig = configStore.loadOrCreate()
            let collector = QuotaCollector(config: latestConfig, claudeMetric: metric)
            async let latest = collector.collect()
            let cliTask = shouldReadAntigravity ?
                Task.detached(priority: priority) { Self.detectAntigravity(allowDesktop: false) }
                : nil
            let latestSnapshot = await latest
            let desktop = await cliTask?.value

            await MainActor.run {
                self.config = latestConfig
                if !Task.isCancelled, let desktop { self.applyAntigravityResult(desktop) }
                if !Task.isCancelled, metric == self.claudeStatusMetric {
                    self.applyStatusDisplay(self.store(latest: latestSnapshot))
                }
                self.refreshTask = nil
                self.isRefreshing = false
                self.rebuildMenu()
                self.refreshReadDetailsWindowIfVisible()

                if self.pendingManualRefresh {
                    self.pendingManualRefresh = false
                    self.refresh(trigger: .manual)
                } else {
                    // 刷新（含手动刷新）结束后顺延自动定时器，避免几秒后又自动 reload 一次网页。
                    self.scheduleTimer()
                }
            }
        }
    }

    /// 网页读取失败时沿用上次**已确认**的成功数据（`QuotaCard.confirmedAt` 非空）。
    /// 契约：只有 reload 成功 + 就绪确认 + 读取成功 + 解析到额度的卡片才能成为新的 lastGood 并更新成功时间；
    /// reload 失败 / 未就绪 / 看门狗 / 身份失效 / 权限失败的卡片没有 `confirmedAt`，绝不覆盖 lastGood。
    /// 沿用卡片每轮都基于「上次成功的原始卡片 + 本轮失败卡片的具体原因」重建，连续失败不会累积重复提示；
    /// `Snapshot.diagnosticsLines` 原样保留。没有 lastGood 时如实显示本轮失败卡片，不伪造新鲜数据。
    func applyWebCardContinuity(to latest: Snapshot) -> Snapshot {
        var cards = latest.cards
        for provider in ["Codex 网页额度", "Claude 网页额度"] {
            guard let index = cards.firstIndex(where: { $0.provider == provider }) else { continue }
            let card = cards[index]
            if card.quotaSourceLabel != nil {
                lastGoodWebCards.removeValue(forKey: provider)
                continue
            }

            if let confirmedAt = card.confirmedAt, !card.progress.isEmpty {
                lastGoodWebCards[provider] = LastGoodWebCard(card: card, at: confirmedAt)
                continue
            }
            guard let lastGood = lastGoodWebCards[provider] else { continue }
            cards[index] = Self.continuityCard(lastGood: lastGood.card, confirmedAt: lastGood.at, current: card)
        }
        return Snapshot(updatedAt: latest.updatedAt, cards: cards, diagnosticsLines: latest.diagnosticsLines)
    }

    /// 沿用卡片：标题 / 进度 / 状态栏百分比来自上次已确认的成功卡片；details 先放本轮失败的标题与全部
    /// 具体原因（阶段、OSStatus、可操作提示），再放上次成功的时间与数值；`note` 让面板在标题下直接显示本次失败原因。
    static func continuityCard(lastGood: QuotaCard, confirmedAt: Date, current: QuotaCard) -> QuotaCard {
        var details = ["本次读取未成功: \(current.headline)"]
        details.append(contentsOf: current.details.filter { $0 != ChromeCardBuilder.continuityNote }.prefix(8))
        details.append("以下是 \(Formatters.date(confirmedAt)) 已确认的上次成功值:")
        details.append(contentsOf: lastGood.details)
        return QuotaCard(
            provider: lastGood.provider,
            headline: "\(lastGood.headline)（沿用 \(Formatters.clock(confirmedAt)) 成功值）",
            details: details,
            status: .warning,
            remainingUSD: lastGood.remainingUSD,
            statusBarHint: lastGood.statusBarHint,
            progress: lastGood.progress,
            confirmedAt: nil,
            reusedAt: confirmedAt,
            note: "本次未成功: \(current.headline) · 显示 \(Formatters.clock(confirmedAt)) 的值"
        )
    }

    /// 状态项使用的 snapshot：网页 / 本机的 Claude、Codex 卡片之外，补上 Antigravity 卡片供 Gemini 档位读取。
    ///
    /// 只补 Antigravity 一张卡（刷新失败时用 `AntigravityQuota.previous` 的“上次读取”卡，状态为 warning），
    /// 不补 Kimi / DSH 钱包卡：那些卡可能是 error 状态，会让旧档位的 `AI !` 判断平白变化。
    /// 传入的 snapshot 已含 Antigravity 卡片时原样返回，避免重复。存储的 `snapshot` 本身不被修改。
    private func statusSnapshot(_ base: Snapshot) -> Snapshot {
        guard let reading = antigravityReading,
              !base.cards.contains(where: { $0.provider == AntigravityQuota.cardKey }) else { return base }
        let card = antigravityFailure == nil ? reading : AntigravityQuota.previous(reading)
        return Snapshot(updatedAt: base.updatedAt, cards: base.cards + [card], diagnosticsLines: base.diagnosticsLines)
    }

    private func applyStatusDisplay(_ base: Snapshot) {
        if statusIconOnly { showCompactStatusGlyph(); return }
        let snapshot = statusSnapshot(base)
        let title = snapshot.statusTitle(mode: statusMode, codexMetric: codexStatusMetric, claudeMetric: claudeStatusMetric)
        let mood = snapshot.statusMood(mode: statusMode, codexMetric: codexStatusMetric, claudeMetric: claudeStatusMetric)
        // Gemini 的具体组名、窗口与重置时刻只放在悬停提示 / 辅助功能里，不占状态栏宽度。
        // 最低额度档只在 Gemini 胜出（标题为 `AI G …`）时附上，Claude / Codex 胜出时提示里不出现无关的 Gemini 行。
        let showGeminiDetail = statusMode.showsGemini || (statusMode == .lowest && title.hasPrefix("AI G "))
        let geminiDetail = showGeminiDetail
            ? snapshot.geminiStatusProgress.map { "\n" + QuotaDisplay.geminiStatusDetail($0) } ?? "" : ""
        guard let rows = snapshot.twoRowValues(mode: statusMode, codexMetric: codexStatusMetric,
                                               claudeMetric: claudeStatusMetric),
              let button = statusItem.button else {
            applyStatusTitle(title, showIcon: false, mood: mood, detail: geminiDetail)
            return
        }

        button.image = Self.makeSplitStatusImage(mood: mood, rows: rows)
        button.imagePosition = .imageOnly
        button.title = ""
        let accessibleTitle = "\(mood.displayAccessibilityLabel) · \(title)"
        button.toolTip = L("menu.clickQuota", accessibleTitle) + geminiDetail
        button.setAccessibilityTitle(accessibleTitle + geminiDetail)
    }

    /// `detail`：可选的补充行（以换行开头），只追加到悬停提示与辅助功能标题，不进入状态栏文字。
    private func applyStatusTitle(_ title: String, showIcon: Bool = true, mood: QuotaMood? = nil, detail: String = "") {
        if statusIconOnly { showCompactStatusGlyph(); return }
        guard let button = statusItem.button else { return }
        let image = mood.map { Self.makeMoodStatusIcon($0) } ?? (showIcon ? statusIcon : nil)
        button.image = image
        button.imagePosition = image == nil ? .noImage : .imageLeading
        if image == nil {
            button.title = title
        } else if title.hasPrefix("AI ") {
            button.title = String(title.dropFirst(3))
        } else if title == "AI" {
            button.title = ""
        } else {
            button.title = title
        }
        let moodPrefix = mood.map { $0.displayAccessibilityLabel + " · " } ?? ""
        button.toolTip = L("menu.clickQuota", moodPrefix + title) + detail
        button.setAccessibilityTitle("\(moodPrefix)\(title)\(detail)")
    }

    private var statusIconOnly: Bool {
        // The floating readout owns the percentages whenever it is enabled.
        railEnabled
    }

    private func showCompactStatusGlyph() {
        guard let button = statusItem?.button else { return }
        button.image = statusIcon
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = L("menu.clickSimple", appName)
        button.setAccessibilityTitle(appName)
    }

    private func redrawStatus() {
        guard statusItem != nil else { return }
        if isRefreshing { applyStatusTitle("AI ...") }
        else if let snapshot { applyStatusDisplay(snapshot) }
        else { applyStatusTitle("AI") }
    }

    /// Refresh only existing UI. The optional rail is created on demand;
    /// the popover does no view work while it is closed.
    private func rebuildMenu() {
        guard statusItem != nil else { return }
        if settingsWindow?.window?.isVisible == true || onboarding?.window?.isVisible == true {
            updateQuotaSetup()
        }
        if glassPopover.popover.isShown { updateGlassPopover() }
        if railEnabled {
            if rail == nil {
                rail = QuotaRail(selectMetric: { [weak self] provider, label in
                    if provider == .antigravity, let self,
                       provider.metrics(in: self.dashboardSnapshot).contains(where: { $0.label == label }) {
                        self.antigravityMetricLabel = label
                        UserDefaults.standard.set(label, forKey: "antigravityRailMetric")
                        self.rebuildMenu()
                        return
                    }
                    if provider == .kimiCode, let self,
                       provider.metrics(in: self.dashboardSnapshot).contains(where: { $0.label == label }) {
                        self.kimiMetricLabel = label
                        UserDefaults.standard.set(label, forKey: KimiCodeQuota.railMetricKey)
                        self.rebuildMenu()
                        return
                    }
                    guard provider == .claude,
                          let metric = ClaudeStatusMetric.allCases.first(where: { $0.label == label }) else { return }
                    self?.setClaudeStatusMetric(metric)
                }, close: { [weak self] in self?.setRailEnabled(false) })
            }
            let readings = snapshot.map { QuotaRailReadings(snapshot: $0, claude: claudeStatusMetric, codex: codexStatusMetric) }
            let displayed = dashboardSnapshot
            let antigravityMetric = QuotaRailProvider.antigravity.preferredMetric(in: displayed, label: antigravityMetricLabel)
            let kimiMetric = QuotaRailProvider.kimiCode.preferredMetric(in: displayed, label: kimiMetricLabel)
            rail?.update(claude: readings?.claude, codex: readings?.codex,
                         appearance: quotaAppearance, style: visualStyle, snapshot: displayed,
                         textSize: railTextSize, ringWeight: railRingWeight,
                         selectedMetricLabels: [.claude: claudeStatusMetric.label, .codex: codexStatusMetric.label,
                                                .antigravity: antigravityMetric?.label ?? "",
                                                .kimiCode: kimiMetric?.label ?? ""])
            if rail?.panel.isVisible == false { rail?.show(on: statusItem.button?.window?.screen) }
        } else {
            rail?.hide()
        }
        redrawStatus()
    }

    private func updateGlassPopover() {
        let screen = statusItem.button?.window?.screen ?? NSScreen.main
        glassPopover.update(snapshot: dashboardSnapshot, style: visualStyle, refreshing: isRefreshing,
                            cadence: cadenceStatusLine(), railEnabled: railEnabled,
                            appearance: quotaAppearance,
                            maximumHeight: (screen?.visibleFrame.height ?? 620) - 22,
                            installed: installedDesktopProviders)
    }

    /// 菜单第一行：让用户一眼知道数据新鲜度与当前节能状态。
    private func cadenceStatusLine() -> String {
        if let reason = autoRefreshPauseReason {
            return L("menu.paused", reason == "系统睡眠" ? L("menu.systemSleeping") : reason == "屏幕关闭" ? L("menu.screenSleeping") : reason)
        }
        let minutes = effectiveRefreshInterval / 60
        let minutesText = minutes == minutes.rounded() ? "\(Int(minutes))" : String(format: "%.1f", minutes)
        var text = L("menu.interval", minutesText)
        if isLowPowerRelaxed {
            text += L("menu.lowPower")
        } else if powerSavingEnabled {
            text += L("menu.powerSaving")
        }
        return text
    }

    private func freshnessLine() -> String {
        var parts: [String] = []
        if let lastSuccessAt {
            parts.append(L("menu.last", QuotaDisplay.date(lastSuccessAt, timeOnly: true)))
        } else {
            parts.append(L("menu.noRefresh"))
        }
        if isRefreshing {
            parts.append(L("common.refreshing"))
        } else if autoRefreshPauseReason != nil {
            parts.append(L("menu.wake"))
        } else if let nextAutoRefreshAt {
            parts.append(L("menu.next", QuotaDisplay.date(nextAutoRefreshAt, timeOnly: true)))
        }
        return parts.joined(separator: " · ")
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()

        addAction(menu, title: L("common.refresh"), action: #selector(refreshMenuAction(_:)))
        addAction(menu, title: L("settings.trends"), action: #selector(showUsageTrendAction(_:)))
        addAction(menu, title: L("common.settingsMenu"), action: #selector(showSettingsAction(_:)))
        addDisabled(menu, title: "  \(freshnessLine())")

        menu.addItem(.separator())
        if checkingRelease {
            addDisabled(menu, title: L("menu.checkingUpdate"))
        } else {
            addAction(menu, title: L("common.checkUpdate"), action: #selector(checkForUpdatesAction(_:)))
        }
        addAction(menu, title: L("menu.quit"), action: #selector(quitAction(_:)))
        return menu
    }

    private func addAction(_ menu: NSMenu, title: String, action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    private func addDisabled(_ menu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    /// 双行状态栏图片：左侧情绪图标，右侧上下两行 `前缀 数值`（缺值显示 `--`）。
    ///
    /// v1.1.0 起由 `Snapshot.twoRowValues` 提供行内容，`.split`（A/C）与 `.geminiClaudeSplit`（G/C）
    /// 共用同一绘制。宽度按**两行中较宽者**计算（旧版只量第二行，因为 Codex Credits 文本总是更宽；
    /// G/C 档的第二行是 Claude 百分比，第一行可能更宽），最小 63pt 与旧版一致，高度固定 22pt。
    /// 非 private 仅为让离线自测验证尺寸与行文本，生产只由 `applyStatusDisplay` 调用。
    static func makeSplitStatusImage(mood: QuotaMood, rows: [(prefix: String, value: String?)]) -> NSImage {
        let texts = rows.prefix(2).map { "\($0.prefix) \($0.value ?? "--")" }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold)
        let width = texts.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        let size = NSSize(width: max(63, width + 21), height: 22)
        return NSImage(size: size, flipped: true) { rect in
            NSColor.clear.setFill()
            NSBezierPath(rect: rect).fill()

            drawMoodGlyph(mood, in: NSRect(x: 1, y: 3, width: 15, height: 15))

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .left
            paragraph.lineBreakMode = .byClipping
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ]

            for (index, text) in texts.enumerated() {
                (text as NSString).draw(in: NSRect(x: 19, y: 1 + CGFloat(index) * 10, width: size.width - 20, height: 10),
                                        withAttributes: attributes)
            }
            return true
        }
    }

    private static func makeMoodStatusIcon(_ mood: QuotaMood) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        return NSImage(size: size, flipped: true) { rect in
            NSColor.clear.setFill()
            NSBezierPath(rect: rect).fill()
            drawMoodGlyph(mood, in: rect.insetBy(dx: 1.5, dy: 1.5))
            return true
        }
    }

    private static func drawMoodGlyph(_ mood: QuotaMood, in rect: NSRect) {
        let stroke = NSColor.labelColor
        stroke.setStroke()

        let face = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
        face.lineWidth = 1.5
        face.stroke()

        func dot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat = 0.9) {
            let path = NSBezierPath(ovalIn: NSRect(x: rect.minX + rect.width * x - radius, y: rect.minY + rect.height * y - radius, width: radius * 2, height: radius * 2))
            stroke.setFill()
            path.fill()
        }

        dot(0.36, 0.42)
        dot(0.64, 0.42)

        let mouth = NSBezierPath()
        mouth.lineWidth = 1.45
        mouth.lineCapStyle = .round
        mouth.lineJoinStyle = .round

        switch mood {
        case .happy:
            mouth.move(to: NSPoint(x: rect.minX + rect.width * 0.31, y: rect.minY + rect.height * 0.58))
            mouth.curve(
                to: NSPoint(x: rect.minX + rect.width * 0.69, y: rect.minY + rect.height * 0.58),
                controlPoint1: NSPoint(x: rect.minX + rect.width * 0.40, y: rect.minY + rect.height * 0.74),
                controlPoint2: NSPoint(x: rect.minX + rect.width * 0.60, y: rect.minY + rect.height * 0.74)
            )
        case .steady, .unknown:
            mouth.move(to: NSPoint(x: rect.minX + rect.width * 0.34, y: rect.minY + rect.height * 0.65))
            mouth.line(to: NSPoint(x: rect.minX + rect.width * 0.66, y: rect.minY + rect.height * 0.65))
        case .worried:
            mouth.move(to: NSPoint(x: rect.minX + rect.width * 0.31, y: rect.minY + rect.height * 0.72))
            mouth.curve(
                to: NSPoint(x: rect.minX + rect.width * 0.69, y: rect.minY + rect.height * 0.72),
                controlPoint1: NSPoint(x: rect.minX + rect.width * 0.40, y: rect.minY + rect.height * 0.56),
                controlPoint2: NSPoint(x: rect.minX + rect.width * 0.60, y: rect.minY + rect.height * 0.56)
            )
        case .urgent:
            let openMouth = NSBezierPath(ovalIn: NSRect(x: rect.minX + rect.width * 0.44, y: rect.minY + rect.height * 0.58, width: rect.width * 0.12, height: rect.height * 0.22))
            openMouth.lineWidth = 1.3
            openMouth.stroke()
        }

        if mood != .urgent {
            mouth.stroke()
        }

        if mood == .urgent {
            let brow = NSBezierPath()
            brow.lineWidth = 1.25
            brow.lineCapStyle = .round
            brow.move(to: NSPoint(x: rect.minX + rect.width * 0.27, y: rect.minY + rect.height * 0.31))
            brow.line(to: NSPoint(x: rect.minX + rect.width * 0.43, y: rect.minY + rect.height * 0.35))
            brow.move(to: NSPoint(x: rect.minX + rect.width * 0.73, y: rect.minY + rect.height * 0.31))
            brow.line(to: NSPoint(x: rect.minX + rect.width * 0.57, y: rect.minY + rect.height * 0.35))
            brow.stroke()
        }
    }
}

// MARK: - 本地确定性回归测试 / benchmark（不依赖 Chrome 权限，不读取用户会话内容）

final class TestReporter {
    private(set) var passed = 0
    private(set) var failed = 0
    private(set) var skipped = 0
    private var currentGroup = ""

    func group(_ name: String) {
        currentGroup = name
        print("\n── \(name)")
    }

    func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        if condition {
            passed += 1
            print("  PASS  \(name)")
        } else {
            failed += 1
            let extra = detail()
            print("  FAIL  \(name)\(extra.isEmpty ? "" : " — \(extra)")")
        }
    }

    func equal<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
        check(name, actual == expected, "actual=\(actual) expected=\(expected)")
    }

    func skip(_ name: String, _ reason: String) {
        skipped += 1
        print("  SKIP  \(name) — \(reason)")
    }

    func finish() -> Int32 {
        print("\n结果: \(passed) 通过 · \(failed) 失败 · \(skipped) 跳过")
        return failed == 0 ? 0 : 1
    }
}

enum SelfTestFixture {
    static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    /// 合成一条与 Claude Code 结构一致的 JSONL 记录（不含任何真实聊天正文）。
    static func line(session: String?, date: Date, input: Int64, output: Int64, cacheCreation: Int64 = 0, cacheRead: Int64 = 0) -> String {
        let sessionField = session.map { "\"sessionId\":\"\($0)\"," } ?? ""
        return "{\"type\":\"assistant\",\(sessionField)\"timestamp\":\"\(isoFormatter.string(from: date))\","
            + "\"message\":{\"role\":\"assistant\",\"usage\":{\"input_tokens\":\(input),\"output_tokens\":\(output),"
            + "\"cache_creation_input_tokens\":\(cacheCreation),\"cache_read_input_tokens\":\(cacheRead)}}}"
    }

    static func write(_ lines: [String], to path: String, trailingNewline: Bool) throws {
        let text = lines.joined(separator: "\n") + (trailingNewline ? "\n" : "")
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try text.write(toFile: path, atomically: false, encoding: .utf8)
    }

    /// 原地覆写（保持 inode 不变），用于验证 ctime 检测。
    static func writeInPlace(_ text: String, to path: String) {
        let descriptor = open(path, O_WRONLY | O_TRUNC)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        let bytes = Array(text.utf8)
        bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }

    static func permissions(of path: String) -> Int32 {
        var info = stat()
        guard lstat(path, &info) == 0 else { return -1 }
        return Int32(info.st_mode & 0o777)
    }

    /// 写一个包含超长（但结构合法）usage JSON 行的文件，filler 分块写出避免一次性构造巨大字符串。
    static func writeOversizeLine(
        to path: String,
        fillerBytes: Int,
        session: String,
        date: Date,
        input: Int64,
        output: Int64,
        trailingLines: [String]
    ) {
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }

        func emit(_ text: String) {
            let bytes = Array(text.utf8)
            bytes.withUnsafeBufferPointer { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                    if written <= 0 { break }
                    offset += written
                }
            }
        }

        emit("{\"type\":\"assistant\",\"sessionId\":\"\(session)\",\"timestamp\":\"\(isoFormatter.string(from: date))\","
             + "\"message\":{\"role\":\"assistant\",\"note\":\"")
        let block = String(repeating: "a", count: 1 << 20)
        var remaining = fillerBytes
        while remaining > 0 {
            let size = min(remaining, block.count)
            emit(size == block.count ? block : String(block.prefix(size)))
            remaining -= size
        }
        emit("\",\"usage\":{\"input_tokens\":\(input),\"output_tokens\":\(output),"
             + "\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}}}\n")
        for line in trailingLines {
            emit(line + "\n")
        }
    }

    static func modificationTime(of path: String) -> timespec? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return info.st_mtimespec
    }

    static func setModificationTime(_ time: timespec, at path: String) {
        let times = [time, time]
        _ = times.withUnsafeBufferPointer { buffer in
            utimensat(AT_FDCWD, path, buffer.baseAddress, 0)
        }
    }
}

enum SelfTest {
    /// Use an isolated preferences domain and construct the menu without
    /// starting the app delegate or acquiring any browser permissions.
    @MainActor private static func testAppearanceAndMenu(_ reporter: TestReporter, rootDirectory: String) {
        reporter.group("外观与精简菜单")
        let domain = "com.local.aiquotabar.test." + URL(fileURLWithPath: rootDirectory).lastPathComponent
        guard let defaults = UserDefaults(suiteName: domain) else {
            reporter.check("可以创建隔离偏好域", false)
            return
        }
        defaults.removePersistentDomain(forName: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        reporter.equal("无外观配置默认跟随系统", QuotaAppearance.load(from: defaults), .system)
        defaults.set("invalid", forKey: QuotaAppearance.preferenceKey)
        reporter.equal("无效配置回退到跟随系统", QuotaAppearance.load(from: defaults), .system)
        for mode in QuotaAppearance.allCases {
            mode.save(to: defaults)
            reporter.equal("保存并重新读取 \(mode.rawValue)", QuotaAppearance.load(from: defaults), mode)
        }
        reporter.check("跟随系统不强制指定外观", QuotaAppearance.system.override == nil)
        reporter.check("浅色使用 Aqua", QuotaAppearance.light.override?.name == .aqua)
        reporter.check("深色使用 Dark Aqua", QuotaAppearance.dark.override?.name == .darkAqua)
        reporter.equal("浮条字号默认 14 pt", QuotaRailTextSize.load(from: defaults), .standard)
        reporter.equal("圆环默认 4 pt", QuotaRailRingWeight.load(from: defaults), .standard)
        defaults.set(16, forKey: QuotaRailTextSize.key)
        defaults.set(6, forKey: QuotaRailRingWeight.key)
        reporter.equal("恢复保存的浮条字号", QuotaRailTextSize.load(from: defaults), .large)
        reporter.equal("恢复保存的圆环粗细", QuotaRailRingWeight.load(from: defaults), .thick)
        let delegate = AppDelegate()
        let menu = delegate.makeMenu()
        withExtendedLifetime(delegate) {
            let titles = menu.items.map(\.title)
            let routedActions = ["common.settingsMenu", "common.refresh", "common.checkUpdate", "menu.quit"].map { L($0) }
            reporter.check("设置、刷新与退出仍可直接使用", routedActions.allSatisfy { title in
                guard let item = menu.item(withTitle: title) else { return false }
                return item.action != nil && item.target === delegate
            })
            reporter.check("菜单未重复展示频率及图形设置",
                           !titles.contains(L("menu.five")) && !titles.contains(L("diagnostics.style", L("menu.bars"))))
            reporter.check("原生右键菜单不重复绘制额度面板", menu.items.allSatisfy { $0.view == nil })
            let settings = delegate.makeSettingsWindow()
            guard let content = settings.window?.contentView else {
                reporter.check("设置窗口存在内容视图", false)
                return
            }
            content.layoutSubtreeIfNeeded()
            @MainActor func descendants(_ view: NSView) -> [NSView] {
                view.subviews.flatMap { [$0] + descendants($0) }
            }
            let controls = descendants(content).compactMap { $0 as? NSControl }
                .filter { $0 is NSButton }
            reporter.check("设置包含调序及其他设置控件", controls.count >= 12)
            reporter.check("设置包含检查更新", controls.contains { ($0 as? NSButton)?.title == L("common.checkUpdate") })
            reporter.check("常规设置不再打开独立接入窗口", !controls.contains { ($0 as? NSButton)?.title == "接入额度…" })
            reporter.check("读取诊断改从设置进入", controls.contains { ($0 as? NSButton)?.title == L("settings.readDetails") })
            reporter.check("所有原生设置控件均位于窗口边界内", controls.allSatisfy {
                let rect = content.convert($0.bounds, from: $0)
                return rect.width > 0 && rect.height > 0 && content.bounds.contains(rect)
            })
            reporter.check("重新打开沿用同一个设置窗口", delegate.makeSettingsWindow() === settings)
            settings.selectTab(QuotaSetupWindow.tabTitle)
            content.layoutSubtreeIfNeeded()
            let sourceButtons = descendants(content).compactMap { $0 as? NSButton }
            reporter.equal("在原设置窗口选择额度来源页", settings.selectedTab, QuotaSetupWindow.tabTitle)
            reporter.check("额度来源页直接包含批量接入和权限入口",
                           [L("setup.detect"), L("setup.accessibility")].allSatisfy { title in
                               sourceButtons.contains { $0.title == title }
                           })
            reporter.check("完整版额度来源页控件均位于窗口内", sourceButtons.allSatisfy {
                let box = content.convert($0.bounds, from: $0)
                return box.width > 0 && box.height > 0 && content.bounds.contains(box)
            })
        }
    }

    private static func testReleaseUpdate(_ reporter: TestReporter) {
        reporter.group("手动检查 GitHub 正式版")
        func evaluate(_ tag: String, installed: String = "0.2.24", draft: Bool = false,
                      prerelease: Bool = false) -> ReleaseUpdate.Outcome? {
            let object: [String: Any] = [
                "tag_name": tag, "draft": draft, "prerelease": prerelease,
                "html_url": "https://example.invalid/not-an-official-release"
            ]
            return try? ReleaseUpdate.evaluate(JSONSerialization.data(withJSONObject: object),
                                               status: 200, installed: installed)
        }
        let url = "https://github.com/jixuan-skylake/TokenViewer/releases/tag/v0.2.25"
        reporter.equal("新版只使用固定仓库的发布页", evaluate("v0.2.25"),
                       .newer(tag: "v0.2.25", page: URL(string: url)!))
        reporter.equal("本机较新不推荐降级", evaluate("v0.2.18"), .noNewerStableRelease(tag: "v0.2.18"))
        reporter.equal("相同版本不提示更新", evaluate("v0.2.24"), .noNewerStableRelease(tag: "v0.2.24"))
        reporter.check("版本按数字而非字符串排序", evaluate("v0.10.0", installed: "0.9.99") !=
                       .noNewerStableRelease(tag: "v0.10.0") && evaluate("v0.10.0", installed: "0.9.99") != nil)
        reporter.equal("忽略草稿", evaluate("v0.3.0", draft: true), .noPublicStableRelease)
        reporter.equal("忽略预发布", evaluate("v0.3.0-rc.1", prerelease: true), .noPublicStableRelease)
        for invalid in ["v0.3", "v01.3.0", "v0.3.0-rc.1", "v0.3.0/../../", "v0.3.0%2F", "v0.３.0"] {
            reporter.check("拒绝非正式版本标签 \(invalid)", evaluate(invalid) == nil)
        }
        reporter.equal("未找到公开版本时不会声称已是最新版",
                       try? ReleaseUpdate.evaluate(Data(), status: 404, installed: "0.2.24"), .noPublicStableRelease)
        for invalid in [200, 403, 429, 500] {
            reporter.check("HTTP \(invalid) 不伪造版本结果",
                           (try? ReleaseUpdate.evaluate(Data(), status: invalid, installed: "0.2.24")) == nil)
        }
    }

    @MainActor static func run() -> Int32 {
        let reporter = TestReporter()
        let rootDirectory = NSTemporaryDirectory() + "AIQuotaBar-selftest-\(getpid())"
        setenv("AIQUOTABAR_CACHE_FILE", rootDirectory + "/shared-cache.json", 1)
        try? FileManager.default.createDirectory(atPath: rootDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: rootDirectory) }

        print("\(appName) 本地回归测试 \(appVersion)")
        print("临时目录: \(rootDirectory)")

        testUsageCache(reporter, rootDirectory: rootDirectory)
        testReviewFixes(reporter, rootDirectory: rootDirectory)
        testTimestampParsing(reporter)
        testScheduler(reporter)
        testAppearanceAndMenu(reporter, rootDirectory: rootDirectory)
        testQuotaSetup(reporter)
        testAntigravityQuota(reporter)
        // v1.1.0：Gemini 4 分组识别、Dual G/C / 只显示 Gemini、最低额度含 Gemini 与中英双语（全部离线合成）。
        GeminiStatusSelfTests.run(reporter)
        // v1.1.0：Antigravity 本机每日 Token 趋势——目录剪枝、会话命名空间去重、日聚合与用量页 3 开关布局
        // （只在 /private/tmp 下自建的合成 brain 目录里读写，不触碰真实 ~/.gemini）。
        AntigravityUsageTrendSelfTests.run(reporter)
        testLocalQuota(reporter)
        // v1.1.1：Claude 被动多终端收敛、可选后台主动刷新（凭据/节流/退避/兜底）、双通道融合与设置页开关（全部离线合成）。
        ClaudeQuotaReliabilitySelfTests.run(reporter)
        reporter.equal("额度顺序移动、持久化和恢复默认", QuotaProviderOrder.selfTest(), [])
        reporter.equal("浮条详细指标可点击选择", QuotaRailDetail.metricSelectionSelfTest(), [])
        let orderDomain = "com.local.aiquotabar.selftest.order.\(UUID().uuidString)"
        if let orderDefaults = UserDefaults(suiteName: orderDomain) {
            reporter.equal("额度弹层按偏好排列原生视图", QuotaPopover.providerOrderSelfTest(defaults: orderDefaults), [])
            reporter.equal("原生设置调序按钮移动并保存", QuotaSettingsWindow.providerOrderSelfTest(defaults: orderDefaults), [])
            orderDefaults.removePersistentDomain(forName: orderDomain)
        }
        testReleaseUpdate(reporter)
        testGlassSurfaces(reporter, rootDirectory: rootDirectory)
        testShell(reporter)
        testChromeInstanceSelection(reporter)
        testChromeDiscoveryObservations(reporter)
        testBrowserURLContract(reporter)
        testReadinessProbe(reporter)
        testCodexWeeklyContract(reporter)
        testClaudeUsageContract(reporter)
        testClaudeStatusMetricSelection(reporter)
        testChromeAppleEventDescriptors(reporter)
        testChromeTransportBoundary(reporter)
        testChromeReaderFlow(reporter)
        testChromeReadBudget(reporter)
        testReadinessStageLimit(reporter)
        testChromeReadService(reporter)
        testBrowserDiagnosticsCommand(reporter)
        testBrowserParsing(reporter)
        testWebCardContinuity(reporter)
        testWebCardContinuityEndToEnd(reporter)
        testReadDetailsEntry(reporter)
        testVersionConsistency(reporter)
        testDefaults(reporter)
        KimiDSHSelfTests.run(reporter)

        return reporter.finish()
    }

    /// Focused Kimi/DSH suite for red/green iterations; `--self-test` runs it too.
    @MainActor static func runKimiDSH() -> Int32 {
        let reporter = TestReporter()
        print("\(appName) Kimi/DSH 聚焦测试 \(appVersion)")
        KimiDSHSelfTests.run(reporter)
        return reporter.finish()
    }

    /// Exercise the same AppKit views packaged in the app using only synthetic
    /// readings. No window is ordered front; no status bar or login is changed.
    @MainActor private static func testGlassSurfaces(_ reporter: TestReporter, rootDirectory: String) {
        reporter.group("毛玻璃弹层与贴边浮条")
        for dark in [false, true] {
            let alpha = QuotaRailTint.color(isDark: dark).alphaComponent
            reporter.check("浮条底色不遮蔽原生毛玻璃 \(dark ? "深色" : "浅色")", alpha > 0 && alpha <= 0.33)
        }
        let meter = NSRect(x: 1, y: 2, width: 8, height: 40)
        reporter.equal("侧边进度从底部开始向上填充", LinearQuotaMeter.portion(of: meter, fraction: 0.25, vertical: true),
                       NSRect(x: 1, y: 2, width: 8, height: 10))
        reporter.equal("水平进度保持从左到右", LinearQuotaMeter.portion(of: meter, fraction: 0.25, vertical: false),
                       NSRect(x: 1, y: 2, width: 2, height: 40))
        if let data = QuotaRailMask.image.tiffRepresentation, let mask = NSBitmapImageRep(data: data) {
            let x = mask.pixelsWide - 1
            let y = mask.pixelsHigh - 1
            let transparentCorners = [(0, 0), (x, 0), (0, y), (x, y)].allSatisfy {
                mask.colorAt(x: $0.0, y: $0.1)?.alphaComponent == 0
            }
            reporter.check("毛玻璃遮罩四角透明且中心不透明", transparentCorners &&
                           mask.colorAt(x: x / 2, y: y / 2)?.alphaComponent == 1)
        } else {
            reporter.check("可以检查毛玻璃遮罩像素", false)
        }
        let frame = NSRect(x: -1200, y: 24, width: 1170, height: 800)
        let intended = NSRect(x: frame.midX - 44, y: frame.midY - 51, width: 88, height: 102)
        for (edge, point) in [
            (QuotaRailPlacement.Edge.left, NSPoint(x: frame.minX, y: frame.midY)),
            (.right, NSPoint(x: frame.maxX, y: frame.midY)),
            (.bottom, NSPoint(x: frame.midX, y: frame.minY)),
            (.top, NSPoint(x: frame.midX, y: frame.maxY))
        ] {
            let placement = QuotaRailPlacement.snapped(intended, near: point, in: frame)
            let snapped = placement.frame(in: frame)
            reporter.equal("边缘判定 \(edge.rawValue)", placement.edge, edge)
            reporter.check("方向正确且不出屏 \(edge.rawValue)", frame.contains(snapped) &&
                           (placement.edge.horizontal ? snapped.width > snapped.height : snapped.height > snapped.width))
            reporter.equal("吸边后留 8 点间距 \(edge.rawValue)", [
                QuotaRailPlacement.Edge.left: snapped.minX - frame.minX,
                .right: frame.maxX - snapped.maxX, .top: frame.maxY - snapped.maxY,
                .bottom: snapped.minY - frame.minY
            ][edge], 8)
        }
        let statusGlyph = QuotaMenuGlyph.make()
        reporter.check("菜单栏图标是系统着色模板", statusGlyph.isTemplate)
        reporter.equal("S3 使用 18 点菜单栏坐标", statusGlyph.size, NSSize(width: 18, height: 18))
        let tiny = NSRect(x: 10, y: 10, width: 78, height: 165)
        let adapted = QuotaRailPlacement().frame(in: tiny)
        reporter.check("可用区域偏小时浮条不会被放到屏外", tiny.contains(adapted))

        let sample = Snapshot(updatedAt: Date(), cards: [
            QuotaCard(provider: "Claude 网页额度", headline: "Synthetic", details: [], status: .warning,
                      remainingUSD: nil, statusBarHint: "91%",
                      progress: [.init(label: "All models", percent: 91, valueText: "91%", detail: nil)],
                      reusedAt: Date(timeIntervalSince1970: 10),
                      note: "上次成功值"),
            QuotaCard(provider: "Codex 网页额度", headline: "Synthetic", details: [], status: .ok,
                      remainingUSD: nil, statusBarHint: "0%",
                      progress: [.init(label: "每周使用限额", percent: 0, valueText: "0%", detail: nil)])
        ])
        let readings = QuotaRailReadings(snapshot: sample, claude: .allModels, codex: .weekly)
        reporter.check("沿用旧的 Claude 数值单独标记", readings.claude?.isPrevious == true)
        reporter.check("真实 0 与未知不同", readings.codex?.fraction == 0)
        func codexSample(weekly: Double?, balance: Decimal?) -> Snapshot {
            let metrics = weekly.map { [
                QuotaProgress(label: CodexStatusMetric.weekly.label, percent: $0, valueText: "0%", detail: nil)
            ] } ?? []
            return Snapshot(updatedAt: sample.updatedAt, cards: [
                QuotaCard(provider: QuotaRailProvider.codex.key, headline: "Synthetic", details: [],
                          status: .ok, remainingUSD: nil, statusBarHint: nil, progress: metrics,
                          codexCreditsBalance: balance)
            ])
        }
        let depleted = codexSample(weekly: 0, balance: 14779)
        let promoted = QuotaRailReadings(snapshot: depleted, claude: .allModels, codex: .weekly).codex
        reporter.check("Codex 周额度确认为零时，用精确余额替换读数；不把 Credits 当进度条",
                       promoted?.text == "14.8K" && promoted?.fraction == nil &&
                       promoted?.exactCredits == depleted.codexCard?.codexCreditsText &&
                       depleted.codexDisplayHint(metric: .weekly) == promoted?.exactCredits &&
                       depleted.codexHint(metric: .weekly) == "0%" &&
                       PenQuotaView.additionalQuotaHeight(depleted) == 0)
        let partial = codexSample(weekly: 0.01, balance: 14779)
        let unknown = codexSample(weekly: nil, balance: 14779)
        let emptyCredits = codexSample(weekly: 0, balance: 0)
        reporter.check("Codex 周额度正数即便显示舍入为零、未知、或 Credits 为零均不切换",
                       [partial, unknown, emptyCredits].allSatisfy {
                           $0.codexCard?.codexCreditsTakeover == nil &&
                           $0.codexCard?.codexSupplementalCreditsText != nil &&
                           $0.codexDisplayHint(metric: .weekly) == $0.codexHint(metric: .weekly)
                       })
        let competing = Snapshot(updatedAt: depleted.updatedAt, cards: depleted.cards + [
            QuotaCard(provider: QuotaRailProvider.claude.key, headline: "Synthetic", details: [],
                      status: .ok, remainingUSD: nil, statusBarHint: nil,
                      progress: [.init(label: ClaudeStatusMetric.allModels.label, percent: 0.4,
                                       valueText: "0%", detail: nil)])
        ])
        reporter.equal("最低额度比较原始百分比，Codex 耗尽胜出时显示 Credits",
                       competing.statusTitle(mode: .lowest, codexMetric: .weekly, claudeMetric: .allModels),
                       "AI C \(promoted?.exactCredits ?? "")")
        reporter.check("选中的 Claude 指标缺失时不换成别的百分比",
                       QuotaRailReadings(snapshot: sample, claude: .currentSession, codex: .weekly).claude == nil)
        let passive = Snapshot(updatedAt: Date(), cards: [
            QuotaCard(provider: QuotaRailProvider.claude.key, headline: "Synthetic", details: [], status: .warning,
                      remainingUSD: nil, statusBarHint: nil, progress: sample.cards[0].progress,
                      note: "可能延迟", quotaSourceLabel: LocalQuota.claudeLabel)
        ])
        reporter.equal("Claude 被动读数有提示，但不会被标成沿用值",
                       QuotaRailReadings(snapshot: passive, claude: .allModels, codex: .weekly).claude?.isPrevious, false)

        var refreshCount = 0
        let surface = QuotaPopover(refresh: { refreshCount += 1 }, settings: {}, toggleRail: {})
        let domain = "com.local.aiquotabar.test.rail." + URL(fileURLWithPath: rootDirectory).lastPathComponent
        guard let defaults = UserDefaults(suiteName: domain) else {
            reporter.check("可以创建隔离浮条偏好", false)
            return
        }
        defer { defaults.removePersistentDomain(forName: domain) }
        let rail = QuotaRail(defaults: defaults, close: {})
        for mode in [QuotaAppearance.dark, .light, .system] {
            surface.update(snapshot: sample, style: .bars, refreshing: false,
                           cadence: "测试", railEnabled: false, appearance: mode, maximumHeight: 245)
            rail.update(claude: readings.claude, codex: readings.codex, appearance: mode)
            reporter.check("弹层及浮条正确应用外观 \(mode.rawValue)",
                           surface.popover.appearance?.name == (mode.override ?? NSApp.effectiveAppearance).name
                           && rail.panel.appearance?.name == mode.override?.name)
        }
        reporter.equal("额度内容较长时限制弹层高度", surface.popover.contentSize.height, 245)
        reporter.equal("Pen 原尺寸的弹层宽度", surface.popover.contentSize.width, 380)
        surface.update(snapshot: sample, style: .bars, refreshing: false,
                       cadence: "测试", railEnabled: true, appearance: .system, maximumHeight: 600)
        // 0.2.41 adds fixed Kimi Code and DSH wallet rows (322 → 392 pt artboard).
        reporter.equal("Pen 原尺寸的弹层高度", surface.popover.contentSize.height, 526)
        reporter.check("弹层沿用系统材质，浮条使用窗口后方材质",
                       surface.popover.contentViewController?.view != nil
                       && (rail.panel.contentView as? NSVisualEffectView)?.blendingMode == .behindWindow)
        reporter.check("浮条不作为普通激活窗口", rail.panel.styleMask.contains(.nonactivatingPanel))
        let gravity = QuotaCard(provider: AntigravityQuota.cardKey, headline: "", details: [], status: .ok,
                                remainingUSD: nil, statusBarHint: nil,
                                progress: [.init(label: "Gemini 4 Argon · 每周", percent: 0, valueText: "0%", detail: nil)])
        let discovered = Snapshot(updatedAt: Date(), cards: sample.cards + [gravity])
        rail.update(claude: readings.claude, codex: readings.codex, appearance: .system, snapshot: discovered)
        reporter.equal("首次读到的 Antigravity 自动加入浮条，零额度也加入", rail.activeProviders, [.claude, .codex, .antigravity])
        reporter.equal("新增卡片默认可选仅有周额度的模型", QuotaRailProvider.antigravity.preferredMetric(in: discovered, label: nil)?.label,
                       "Gemini 4 Argon · 每周")
        reporter.equal("应用外观和更新 UI 不触发刷新", refreshCount, 0)
    }

    private static func testAntigravityQuota(_ reporter: TestReporter) {
        let usage = """
        {"status":"SUCCESS","num_turns":0,"conversation_id":"","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[{"id":"week","window":"weekly","remaining_fraction":0.5}]},
          {"name":"Gemini 4 Argon","buckets":[{"id":"argon","window":"weekly","remaining_fraction":0,"reset_time":"2026-12-05T00:00:00.123Z"}]},
          {"name":"Future group","buckets":[{"id":"future","window":"5h","remaining_fraction":0.8},
              {"id":"disabled","window":"weekly","remaining_fraction":1,"disabled":true}]}
        ]}}}
        """
        func parse(_ json: String) -> QuotaCard? { AntigravityCLIQuota.parse(Data(json.utf8)) }
        let cli = parse(usage)
        reporter.equal("CLI 保留动态组及只有周额度的 Argon", cli?.progress.map(\.label),
                       ["Gemini · 每周", "Gemini 4 Argon · 每周", "Future group · 五小时"])
        reporter.check("真实 0% 和毫秒重置时间", cli?.progress[1].percent == 0 && cli?.progress[1].detail != nil)
        reporter.check("浮条使用原始比例而不是地区化文本",
                       QuotaRailReadings.Value(text: "12,5%", isPrevious: false, rawFraction: 0.125).fraction == 0.125)
        reporter.check("独立 CLI 进程测试：卡住时有界退出", AntigravityCLIQuota.timeoutSelfTest())
        reporter.check("拒绝模型回合、会话和重复桶",
                       parse(usage.replacingOccurrences(of: "\"num_turns\":0", with: "\"num_turns\":1")) == nil
                       && parse(usage.replacingOccurrences(of: "\"conversation_id\":\"\"", with: "\"conversation_id\":\"other\"")) == nil
                       && parse(usage.replacingOccurrences(of: "\"id\":\"argon\"", with: "\"id\":\"week\"")) == nil)
        reporter.equal("刷新失效显示上次值", cli.flatMap { AntigravityQuota.previous($0).reusedAt }, cli?.confirmedAt)
        reporter.group("Antigravity 桌面额度")
        let g = ["剩余每周限制 3 天 12 小时后刷新 63%", "剩余五小时限制 2 小时 18 分钟后刷新 87%"]
        let other = ["Weekly Limit Remaining 100%", "Five Hour Limit Remaining 0%"]
        let card = try? AntigravityQuota.card([.gemini: g, .claudeGPT: other])
        reporter.equal("保留两组四个独立读数", card?.progress.map(\.percent), [87, 63, 0, 100])
        reporter.equal("保留当前读数旁的重置说明", card?.progress.first?.detail, "2 小时 18 分钟后刷新")
        reporter.equal("两组显示顺序一致", AntigravityQuota.summary(.claudeGPT, card: card), "Claude/GPT  0% / 100%")
        let split = ["剩余每周限制", "3 天 12 小时后刷新", "63%", "剩余五小时限制", "87%"]
        reporter.equal("可配对桌面拆开的同一额度行",
                       AntigravityQuota.metrics(group: .gemini, rows: split)?.map(\.percent), [87, 63])
        reporter.check("遇到无关控件文本不跳跃配对",
                       AntigravityQuota.metrics(group: .gemini, rows: ["剩余每周限制", "API Credits", "63%",
                                                                      "剩余五小时限制", "87%"]) == nil)
        reporter.check("额外百分比使模型组无效",
                       AntigravityQuota.metrics(group: .gemini, rows: split + ["81%"]) == nil)
        reporter.check("拒绝重复窗口读数", (try? AntigravityQuota.card([.gemini: g + [g[0]]])) == nil)
        reporter.check("不借另一组的周读数", (try? AntigravityQuota.card([.gemini: [g[1]], .claudeGPT: other])) == nil)
        reporter.check("不把失真数字折成 100%", (try? AntigravityQuota.card([.gemini: [g[0], "剩余五小时限制 101%"]])) == nil)
        reporter.check("不把混入的额度或余额当成额度窗口",
                       (try? AntigravityQuota.card([.gemini: [g[0], "AI credits 95%"]])) == nil)
        reporter.check("拒绝把已用百分比当剩余", (try? AntigravityQuota.card([.gemini: [g[0], "Five hour used 95%"]])) == nil)
        let view = PenQuotaView(snapshot: card.map { Snapshot(updatedAt: Date(), cards: [$0]) },
                                page: .quotas, style: .rings, installed: [.antigravity])
        let shownTime = card?.confirmedAt.map { L("source.at", QuotaDisplay.date($0, timeOnly: true)) }
        reporter.check("主面板公布四个真实字段及读数时间",
                       ["\(QuotaDisplay.metric("Gemini · 五小时")) 87%", "\(QuotaDisplay.metric("Gemini · 每周")) 63%", "\(QuotaDisplay.metric("Claude/GPT · 五小时")) 0%",
                        "\(QuotaDisplay.metric("Claude/GPT · 每周")) 100%"].allSatisfy { view.accessibilityLabel()?.contains($0) == true }
                        && shownTime.map { view.accessibilityLabel()?.contains($0) == true } == true)
    }

    @MainActor private static func testQuotaSetup(_ reporter: TestReporter) {
        reporter.group("设置中的额度来源")
        let discovered = QuotaSetupWindow.DesktopProvider.installed { id in
            id == "com.deepseek.dsh" ? URL(fileURLWithPath: "/Applications/Example.app") : nil
        }
        reporter.equal("只识别 Launch Services 找到的桌面端", discovered, [.deepSeek])
        reporter.equal("检测成功不冒充额度接入", QuotaSetupWindow.DesktopProvider.deepSeek.availability(in: discovered),
                       L("setup.installed"))
        reporter.check("仅新的安装自动弹出引导", QuotaSetupWindow.shouldShow(configExists: false, wasShown: false)
                       && !QuotaSetupWindow.shouldShow(configExists: true, wasShown: false)
                       && !QuotaSetupWindow.shouldShow(configExists: false, wasShown: true))
        var verifies = 0
        var settingsOpens = 0
        let host = QuotaSettingsWindow(size: NSSize(width: 560, height: 660))
        let setup = QuotaSetupWindow(host: host, verify: { verifies += 1 },
                                     openAccessibility: { settingsOpens += 1 })
        host.selectTab(QuotaSetupWindow.tabTitle)
        setup.update(snapshot: nil, checking: false, installed: [.antigravity], trusted: false)
        guard let content = host.window?.contentView else { return reporter.check("原生设置窗口存在", false) }
        content.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let views = descendants(content)
        let controls = views.compactMap { $0 as? NSButton }
        reporter.check("引导完整可见", !controls.isEmpty && views.compactMap { $0 as? NSTextField }.allSatisfy {
            content.bounds.contains(content.convert($0.bounds, from: $0))
        } && controls.allSatisfy {
            content.bounds.contains(content.convert($0.bounds, from: $0))
        })
        for button in controls where button.title == L("setup.detect") || button.title == L("setup.accessibility") {
            button.performClick(nil)
        }
        reporter.check("额度来源不提供网页或登录操作", !controls.contains {
            $0.title.contains("网页") || $0.title.contains("登录")
        })
        reporter.equal("批量接入按钮触发一次读取", verifies, 1)
        reporter.equal("缺权限时按钮只开启设置入口", settingsOpens, 1)
        let permissionButton = controls.first { $0.title == L("setup.accessibility") }
        setup.update(snapshot: nil, checking: true, installed: [.antigravity], trusted: true)
        reporter.check("回到应用重新核权限，已授权时隐藏权限请求行为", permissionButton?.isEnabled == false)
        reporter.check("正在批量检测时禁用重复点击",
                       controls.first { $0.title == L("common.checking") }?.isEnabled == false)
        let provider = QuotaRailProvider.claude.key
        let fresh = QuotaCard(provider: provider, headline: "", details: [], status: .ok, remainingUSD: nil,
                              statusBarHint: "0%", progress: [.init(label: "All models", percent: 0, valueText: "0%", detail: nil)],
                              confirmedAt: Date())
        let historic = QuotaCard(provider: provider, headline: "", details: [], status: .warning, remainingUSD: nil,
                                 statusBarHint: "0%", progress: fresh.progress, note: "stale")
        reporter.equal("真实零额度仍是读到", QuotaSetupWindow.quotaStatus(for: provider, in: .init(updatedAt: Date(), cards: [fresh])), L("setup.read"))
        reporter.equal("缓存不等于本轮接入成功", QuotaSetupWindow.quotaStatus(for: provider, in: .init(updatedAt: Date(), cards: [historic])), L("setup.reused"))
        reporter.equal("无记录表示尚未验证", QuotaSetupWindow.quotaStatus(for: provider, in: nil), L("setup.unverified"))

        let guide = QuotaOnboarding(appearance: .system)
        func guideButtons() -> [NSButton] {
            guide.window?.contentView.map { descendants($0).compactMap { $0 as? NSButton } } ?? []
        }
        func guideFits() -> Bool {
            guard let root = guide.window?.contentView else { return false }
            root.layoutSubtreeIfNeeded()
            return descendants(root).filter { $0 is NSControl }.allSatisfy {
                let rect = root.convert($0.bounds, from: $0)
                return !rect.isEmpty && root.bounds.contains(rect)
            }
        }
        let permissionPending = QuotaOnboardingReport(codex: true, claude: true,
                                                       hasAntigravity: true, failure: .permission)
        reporter.equal("首屏是检测步骤", guide.step, .discover)
        reporter.check("首屏控件不超出窗口", guideFits())
        reporter.check("首屏可检测或跳过", [L("onboarding.detect"), L("onboarding.skip")].allSatisfy { title in
            guideButtons().contains { $0.title == title }
        })
        guide.receive(permissionPending, trusted: false)
        reporter.equal("检测后结果不把待授权计入", permissionPending.count, 2)
        reporter.equal("结果要求正确的系统授权", permissionPending.next(trusted: false), .permission)
        reporter.check("授权分支控件不超出窗口", guideFits())
        reporter.check("没有条目时可打开系统设置及复制当前路径",
                       [L("onboarding.openSettings"), L("onboarding.copyPath"), L("onboarding.request")].allSatisfy { title in
                           guideButtons().contains { $0.title == title }
                       })
        guide.update(checking: false, trusted: true)
        reporter.check("授权后下一步是打开模型页并重新检测", [L("common.openAntigravity"), L("onboarding.retry")].allSatisfy { title in
            guideButtons().contains { $0.title == title }
        })
        var desktopRetries = 0
        guide.onReadDesktop = { desktopRetries += 1 }
        guideButtons().first { $0.title == L("onboarding.retry") }?.performClick(nil)
        reporter.equal("授权后重试原桌面来源，不绕回 CLI", desktopRetries, 1)
        var unreadableDesktop = permissionPending
        unreadableDesktop.failure = .ambiguous
        guide.receive(unreadableDesktop, trusted: true)
        guideButtons().first { $0.title == L("onboarding.retry") }?.performClick(nil)
        reporter.equal("桌面版式未识别时也重试原来源", desktopRetries, 2)
        let cliFailed = QuotaOnboardingReport(codex: true, claude: true, hasAntigravity: true, failure: .cliUnavailable)
        reporter.equal("CLI 失败不冒充辅助功能未授权", cliFailed.next(trusted: false), .checkAgain)
        guideButtons().first { $0.title == L("common.continue") }?.performClick(nil)
        reporter.equal("可继续使用，不强制全部接入", guide.step, .finish)
        reporter.check("完成页控件不超出窗口", guideFits())
        reporter.check("最后一步可打开菜单栏额度", guideButtons().contains { $0.title == L("onboarding.showQuota") })
    }

    private static func testLocalQuota(_ reporter: TestReporter) {
        reporter.group("本机订阅额度与网页备用")
        let now = 1_796_180_000
        func receipt(_ source: String = "claude-code-statusline", age: Int = 30,
                     weekly: Double? = 91, weeklyReset: Int? = nil, session: Double? = nil,
                     credits: String? = nil) -> Data {
            func window(_ remaining: Double, reset: Int) -> [String: Any] {
                ["status": "available", "usedPercent": 100 - remaining,
                 "remainingPercent": remaining, "resetsAt": reset]
            }
            var windows: [String: Any] = [:]
            if let weekly { windows["weekly"] = window(weekly, reset: weeklyReset ?? now + 86_400) }
            if let session { windows["session"] = window(session, reset: now + 3_600) }
            var document: [String: Any] = [
                "schemaVersion": 1, "source": source, "receivedAt": now - age, "accountBinding": "unverified",
                "freshness": source == "codex-app-server" ? "query-response" : "unverified", "windows": windows
            ]
            if let credits { document["codexCreditsBalance"] = credits }
            return (try? JSONSerialization.data(withJSONObject: document)) ?? Data()
        }
        func claude(_ data: [Data], metric: ClaudeStatusMetric = .allModels) -> QuotaCard? {
            LocalQuota.claudeCard(from: data.compactMap { try? JSONDecoder().decode(LocalQuotaEnvelope.self, from: $0) },
                                  now: now, metric: metric)
        }
        let codex = LocalQuota.codexCard(from: receipt("codex-app-server", weekly: 0), now: now)
        reporter.equal("Codex 真实零额度保留", codex?.progress.first?.valueText, "0%")
        let wallet = LocalQuota.codexCard(from: receipt("codex-app-server", weekly: nil, credits: "14779.25"), now: now)
        reporter.check("额外 Credits 独立于周额度和 API 余额",
                       wallet?.codexCreditsBalance == Decimal(string: "14779.25") && wallet?.statusBarHint == nil && wallet?.remainingUSD == nil)
        reporter.equal("确认余额为零不同于余额未返回",
                       LocalQuota.codexCard(from: receipt("codex-app-server", weekly: nil, credits: "0"), now: now)?.codexCreditsBalance, 0)
        reporter.check("无效余额不冒充零", LocalQuota.codexCard(from: receipt("codex-app-server", weekly: nil, credits: "-1"), now: now) == nil)
        reporter.check("Codex 拒绝过期重置",
                       LocalQuota.codexCard(from: receipt("codex-app-server", weeklyReset: now), now: now) == nil)
        reporter.check("Codex 不接受 Claude 上报", LocalQuota.codexCard(from: receipt(), now: now) == nil)
        // v1.1.1：保鲜期由 resetsAt 决定，46 分钟未说话但未到重置点的读数保留（旧版在此整卡清零显示 —）。
        reporter.equal("超过 45 分钟未说话但 resetsAt > now 仍稳定保留读数",
                       claude([receipt(age: 46 * 60)])?.progress.first?.valueText, "91%")
        reporter.check("过期 resetsAt <= now 丢弃", claude([receipt(weeklyReset: now)]) == nil)
        reporter.check("丢弃未来的接收时间", claude([receipt(age: -60)]) == nil)
        let passive = claude([receipt(age: 30, weekly: 88), receipt(age: 15, weekly: 91)])
        reporter.equal("同一重置周期取剩余更少（服务端进度更新）的单份上报", passive?.progress.first?.valueText, "88%")
        let latestPartial = claude([receipt(age: 30, weekly: 90, session: 80), receipt(age: 15, weekly: 91)])
        reporter.equal("90% 双指标快照消耗更深时整份输出，不与 91% 拼接", latestPartial?.progress.map(\.valueText), ["90%", "80%"])
        reporter.check("不同重置周期不合并", claude([receipt(), receipt(weeklyReset: now + 600)]) == nil)
        reporter.equal("闲置终端晚重绘旧高值（80%/70% vs 68%）准确选出 68%",
                       claude([receipt(age: 1750, weekly: 80), receipt(age: 300, weekly: 70), receipt(age: 3, weekly: 68)])?
                           .progress.first?.valueText, "68%")
        let steady = claude([receipt(age: 12, weekly: 91, session: 68),
                             receipt(age: 30, weekly: 92, session: 90),
                             receipt(age: 22, weekly: 91, session: 80)])
        reporter.equal("当前会话同窗口正常消耗超过三点，保留最新整份上报",
                       steady?.progress.map(\.valueText), ["91%", "68%"])
        let rebound = claude([receipt(age: 30, weekly: 92, session: 90),
                               receipt(age: 22, weekly: 91, session: 68),
                               receipt(age: 12, weekly: 91, session: 78)])
        reporter.equal("会话反升不再整项隐藏：关注周额度时按周额度选整份（同为 91% 取最新）",
                       rebound?.progress.map(\.valueText), ["91%", "78%"])
        reporter.equal("关注当前会话时按会话选消耗最深的整份",
                       claude([receipt(age: 30, weekly: 92, session: 90), receipt(age: 22, weekly: 91, session: 68),
                               receipt(age: 12, weekly: 91, session: 78)], metric: .currentSession)?.progress.map(\.valueText),
                       ["91%", "68%"])
        let tied = claude([receipt(age: 20, weekly: 91, session: 90),
                            receipt(age: 20, weekly: 91, session: 68)])
        reporter.equal("同秒相互矛盾的上报按另一窗口消耗更深做确定性兜底，与顺序无关", tied?.progress.map(\.valueText), ["91%", "68%"])
        let noWeeklyAnchor = claude([receipt(age: 30, weekly: nil, session: 90),
                                      receipt(age: 20, weekly: 91, session: 68)])
        reporter.equal("缺周额度的快照不参与候选，选含周额度的整份", noWeeklyAnchor?.progress.map(\.valueText), ["91%", "68%"])
        let newestWithoutSession = claude([receipt(age: 30, weekly: 92, session: 90),
                                          receipt(age: 20, weekly: 91, session: 68),
                                          receipt(age: 10, weekly: 91)])
        reporter.equal("最新整份周上报缺会话时不拼接旧会话", newestWithoutSession?.progress.map(\.valueText), ["91%"])
        reporter.check("缺失周额度不会与另一个会话的当次额度拼接",
                       claude([receipt(), receipt(weekly: nil, session: 70)])?.progress.count == 1)
        reporter.check("被动读数不标记为浏览器已确认", passive?.confirmedAt == nil && passive?.quotaSourceLabel != nil)
        reporter.equal("只读本机时不调用 Chrome",
                       LocalQuota.browserTargets(mode: .localOnly, codex: nil, claude: nil, metric: .allModels, chromeEnabled: true), [])
        reporter.equal("显式启用网页备用时，本机缺少 Fable 可查 Claude，但不查 Codex",
                       LocalQuota.browserTargets(mode: .localFirst, codex: codex, claude: passive, metric: .allModels, chromeEnabled: true), [.claude])
        reporter.equal("备用网页只查本机缺少的一家",
                       LocalQuota.browserTargets(mode: .localFirst, codex: codex, claude: nil, metric: .allModels, chromeEnabled: true), [.claude])
        reporter.equal("明确关闭来源不兜底",
                       LocalQuota.browserTargets(mode: .localFirst, codex: nil, claude: nil, metric: .allModels, chromeEnabled: false), [])
        let web = QuotaCard(provider: ChromeTargetKind.claude.providerName, headline: "web", details: [], status: .ok,
                            remainingUSD: nil, statusBarHint: nil,
                            progress: [.init(label: ClaudeStatusMetric.claudeDesign.label, percent: 72, valueText: "72%", detail: nil)],
                            confirmedAt: Date())
        let fallback = LocalQuota.chooseCards(codex: codex, claude: passive, web: [web], targets: [.claude], metric: .claudeDesign)
        reporter.equal("备用网页按同一家整卡替换，不拼接指标", fallback.last?.progress.map(\.label), [ClaudeStatusMetric.claudeDesign.label])
        let noFallback = LocalQuota.chooseCards(codex: codex, claude: passive, web: [web], targets: [], metric: .claudeDesign)
        reporter.equal("本机模式不展示备用网页结果", noFallback.last?.quotaSourceLabel, LocalQuota.claudeLabel)
    }

    // MARK: Claude Code 缓存

    private static func testUsageCache(_ reporter: TestReporter, rootDirectory: String) {
        let timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 5, hour: 15, minute: 30))!
        func dayStart(_ offset: Int) -> Date {
            calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
        }
        func moment(_ dayOffset: Int, _ hour: Int) -> Date {
            dayStart(dayOffset).addingTimeInterval(TimeInterval(hour) * 3600)
        }

        let root = rootDirectory + "/rootA"
        let fileA = root + "/projA/s1.jsonl"
        let store = ClaudeCodeUsageStore(persistenceURL: nil)

        func scan(_ at: Date = now, tz: TimeZone = timeZone) -> ClaudeCodeUsageStore.Result? {
            do {
                return try store.usage(rootPath: root, now: at, timeZone: tz)
            } catch {
                reporter.check("扫描 \(root)", false, "\(error)")
                return nil
            }
        }

        reporter.group("Claude 缓存 · 基线与无末尾换行")
        // 今日 2 条 + 3 天前 1 条，文件末尾没有换行符。
        let baseLines = [
            SelfTestFixture.line(session: "S1", date: moment(0, 9), input: 100, output: 10),
            SelfTestFixture.line(session: "S1", date: moment(0, 11), input: 200, output: 20, cacheCreation: 5, cacheRead: 7),
            SelfTestFixture.line(session: "S1", date: moment(-3, 9), input: 1000, output: 100)
        ]
        try? SelfTestFixture.write(baseLines, to: fileA, trailingNewline: false)

        guard let first = scan() else { return }
        reporter.equal("文件数", first.stats.fileCount, 1)
        reporter.equal("今日 token", first.stats.today.total, 342)
        reporter.equal("近 7 天 token", first.stats.week.total, 1442)
        reporter.equal("今日消息数", first.stats.today.messageCount, 2)
        reporter.equal("近 7 天消息数", first.stats.week.messageCount, 3)
        reporter.equal("近 7 天会话数", first.stats.week.sessionCount, 1)
        reporter.equal("解析行数", first.scan.parsedLines, 3)
        reporter.check("冷扫描有读取字节", first.scan.bytesRead > 0, "bytesRead=\(first.scan.bytesRead)")
        reporter.equal("末行无换行仍计入(最后一条 1000+100)", first.stats.week.input, 1300)

        reporter.group("Claude 缓存 · 命中缓存零读取零解析")
        guard let warm = scan() else { return }
        reporter.equal("命中文件数", warm.scan.cachedFiles, 1)
        reporter.equal("读取文件数", warm.scan.readFiles, 0)
        reporter.equal("读取字节", warm.scan.bytesRead, 0)
        reporter.equal("解析行数", warm.scan.parsedLines, 0)
        reporter.equal("统计不变(今日)", warm.stats.today.total, first.stats.today.total)
        reporter.equal("统计不变(7 天)", warm.stats.week.total, first.stats.week.total)

        reporter.group("Claude 缓存 · 补末尾换行不重复计数")
        try? SelfTestFixture.write(baseLines, to: fileA, trailingNewline: true)
        guard let newline = scan() else { return }
        reporter.equal("重新读取", newline.scan.readFiles, 1)
        reporter.equal("今日 token 不变", newline.stats.today.total, 342)
        reporter.equal("7 天 token 不变", newline.stats.week.total, 1442)
        reporter.equal("消息数不变", newline.stats.week.messageCount, 3)

        reporter.group("Claude 缓存 · 追加")
        try? SelfTestFixture.write(
            baseLines + [SelfTestFixture.line(session: "S1", date: moment(0, 13), input: 7, output: 3)],
            to: fileA,
            trailingNewline: true
        )
        guard let appended = scan() else { return }
        reporter.equal("追加后今日 token", appended.stats.today.total, 352)
        reporter.equal("追加后消息数", appended.stats.today.messageCount, 3)
        reporter.equal("追加触发重读", appended.scan.readFiles, 1)

        reporter.group("Claude 缓存 · 截断替换")
        try? SelfTestFixture.write(
            [SelfTestFixture.line(session: "S9", date: moment(0, 8), input: 1, output: 1)],
            to: fileA,
            trailingNewline: true
        )
        guard let truncated = scan() else { return }
        reporter.equal("截断后今日 token", truncated.stats.today.total, 2)
        reporter.equal("截断后 7 天 token", truncated.stats.week.total, 2)
        reporter.equal("截断后会话", truncated.stats.week.sessionCount, 1)

        reporter.group("Claude 缓存 · 同 size 同 mtime 原子替换(inode 变化)")
        let fileB = root + "/projA/s2.jsonl"
        let originalB = SelfTestFixture.line(session: "SB", date: moment(0, 9), input: 111, output: 111)
        let replacedB = SelfTestFixture.line(session: "SB", date: moment(0, 9), input: 222, output: 222)
        reporter.equal("替换前后字节数相同", originalB.utf8.count, replacedB.utf8.count)
        try? SelfTestFixture.write([originalB], to: fileB, trailingNewline: true)
        _ = scan()
        let mtimeB = SelfTestFixture.modificationTime(of: fileB)
        let temporaryB = root + "/projA/s2.replacement"
        try? SelfTestFixture.write([replacedB], to: temporaryB, trailingNewline: true)
        if let mtimeB {
            SelfTestFixture.setModificationTime(mtimeB, at: temporaryB)
        }
        var beforeInode = stat()
        _ = stat(fileB, &beforeInode)
        rename(temporaryB, fileB)
        var afterInode = stat()
        _ = stat(fileB, &afterInode)
        reporter.check("inode 已变化", beforeInode.st_ino != afterInode.st_ino, "\(beforeInode.st_ino) vs \(afterInode.st_ino)")
        reporter.equal("size 未变", Int64(beforeInode.st_size), Int64(afterInode.st_size))
        reporter.equal("mtime 未变", Int64(beforeInode.st_mtimespec.tv_sec), Int64(afterInode.st_mtimespec.tv_sec))
        reporter.equal("mtime 纳秒未变", Int64(beforeInode.st_mtimespec.tv_nsec), Int64(afterInode.st_mtimespec.tv_nsec))
        guard let replaced = scan() else { return }
        reporter.equal("原子替换被检出", replaced.stats.today.total, 2 + 444)
        reporter.check("原子替换触发重读", replaced.scan.readFiles >= 1, "readFiles=\(replaced.scan.readFiles)")

        reporter.group("Claude 缓存 · 删除文件")
        try? FileManager.default.removeItem(atPath: fileB)
        guard let deleted = scan() else { return }
        reporter.equal("删除后文件数", deleted.stats.fileCount, 1)
        reporter.equal("删除后今日 token", deleted.stats.today.total, 2)
        reporter.check("过期条目被清理", deleted.scan.prunedFiles >= 1, "pruned=\(deleted.scan.prunedFiles)")

        reporter.group("Claude 缓存 · 跨会话去重 / 文件名兜底 sessionId")
        let sharedA = root + "/projB/shared-a.jsonl"
        let sharedB = root + "/projB/shared-b.jsonl"
        try? SelfTestFixture.write([SelfTestFixture.line(session: "SHARED", date: moment(0, 9), input: 10, output: 0)], to: sharedA, trailingNewline: true)
        try? SelfTestFixture.write([SelfTestFixture.line(session: "SHARED", date: moment(0, 10), input: 20, output: 0)], to: sharedB, trailingNewline: true)
        let anonymousA = root + "/projB/anon-1.jsonl"
        let anonymousB = root + "/projB/anon-2.jsonl"
        try? SelfTestFixture.write([SelfTestFixture.line(session: nil, date: moment(0, 9), input: 5, output: 0)], to: anonymousA, trailingNewline: true)
        try? SelfTestFixture.write([SelfTestFixture.line(session: nil, date: moment(0, 10), input: 5, output: 0)], to: anonymousB, trailingNewline: true)
        guard let shared = scan() else { return }
        // S9(1) + SHARED(1) + anon-1 + anon-2 = 4 个不同会话
        reporter.equal("跨文件共享会话只算一个", shared.stats.today.sessionCount, 4)
        reporter.equal("消息数累加", shared.stats.today.messageCount, 5)
        reporter.equal("token 累加", shared.stats.today.total, 2 + 10 + 20 + 5 + 5)

        reporter.group("Claude 缓存 · 无效行按旧语义跳过")
        let noisy = root + "/projC/noisy.jsonl"
        try? SelfTestFixture.write([
            "",
            "这不是 JSON 但包含 \"usage\" 和 \"message\"",
            "{\"message\":{\"usage\":{\"input_tokens\":0,\"output_tokens\":0}},\"timestamp\":\"\(SelfTestFixture.isoFormatter.string(from: moment(0, 9)))\"}",
            "{\"message\":{\"usage\":{\"input_tokens\":50,\"output_tokens\":0}}}",
            "{\"message\":{\"role\":\"user\"},\"timestamp\":\"\(SelfTestFixture.isoFormatter.string(from: moment(0, 9)))\"}",
            SelfTestFixture.line(session: "NOISY", date: moment(0, 9), input: 3, output: 0)
        ], to: noisy, trailingNewline: true)
        guard let noisyResult = scan() else { return }
        reporter.equal("只有有效行被计入", noisyResult.stats.today.total, 2 + 10 + 20 + 5 + 5 + 3)
        reporter.equal("噪声文件也计入文件数", noisyResult.stats.fileCount, 6)

        reporter.group("Claude 缓存 · lastDate 统计全历史")
        let ancient = root + "/projC/ancient.jsonl"
        try? SelfTestFixture.write([SelfTestFixture.line(session: "OLD", date: moment(-400, 9), input: 999, output: 0)], to: ancient, trailingNewline: true)
        guard let history = scan() else { return }
        reporter.equal("400 天前不进 7 天窗口", history.stats.week.total, noisyResult.stats.week.total)
        reporter.check("lastDate 是最新事件", history.stats.lastDate.map { abs($0.timeIntervalSince(moment(0, 10))) < 1 } ?? false, "lastDate=\(String(describing: history.stats.lastDate))")

        reporter.group("Claude 缓存 · 本地日历 7 天边界")
        let boundary = root + "/projD/boundary.jsonl"
        try? SelfTestFixture.write([
            SelfTestFixture.line(session: "B6", date: dayStart(-6), input: 60, output: 0),
            SelfTestFixture.line(session: "B7", date: dayStart(-6).addingTimeInterval(-1), input: 70, output: 0)
        ], to: boundary, trailingNewline: true)
        guard let boundaryResult = scan() else { return }
        reporter.equal("第 6 天 0 点整计入", boundaryResult.stats.week.total, history.stats.week.total + 60)
        reporter.check("第 7 天不计入", boundaryResult.stats.week.sessions.contains("B6") && !boundaryResult.stats.week.sessions.contains("B7"))

        reporter.group("Claude 缓存 · 跨日重算不重读文件")
        guard let tomorrow = scan(calendar.date(byAdding: .day, value: 1, to: now)!) else { return }
        reporter.equal("跨日零读取", tomorrow.scan.bytesRead, 0)
        reporter.equal("跨日零解析", tomorrow.scan.parsedLines, 0)
        reporter.equal("跨日后今日清空", tomorrow.stats.today.total, 0)
        reporter.equal("跨日后 7 天丢掉第 6 天", tomorrow.stats.week.total, boundaryResult.stats.week.total - 60)
        reporter.check("跨日不触发缓存重建", !tomorrow.scan.rebuiltCache)

        reporter.group("Claude 缓存 · 时区变化强制重算")
        let utcStore = ClaudeCodeUsageStore(persistenceURL: nil)
        let tzRoot = rootDirectory + "/rootTZ"
        let utcNow = Date(timeIntervalSince1970: 1_788_638_400) // 2026-09-05T20:00:00Z
        let event = Date(timeIntervalSince1970: 1_788_602_400)  // 2026-09-05T10:00:00Z
        try? SelfTestFixture.write([SelfTestFixture.line(session: "TZ", date: event, input: 42, output: 0)], to: tzRoot + "/p/tz.jsonl", trailingNewline: true)
        do {
            let utc = try utcStore.usage(rootPath: tzRoot, now: utcNow, timeZone: TimeZone(identifier: "UTC")!)
            reporter.equal("UTC 下算今天", utc.stats.today.total, 42)
            let shanghai = try utcStore.usage(rootPath: tzRoot, now: utcNow, timeZone: timeZone)
            reporter.check("换时区触发重建", shanghai.scan.rebuiltCache)
            reporter.check("换时区重新读取", shanghai.scan.bytesRead > 0, "bytesRead=\(shanghai.scan.bytesRead)")
            reporter.equal("上海时区下不算今天", shanghai.stats.today.total, 0)
            reporter.equal("上海时区下仍在 7 天窗口", shanghai.stats.week.total, 42)
        } catch {
            reporter.check("时区测试", false, "\(error)")
        }

        reporter.group("Claude 缓存 · 根目录切换")
        let rootB = rootDirectory + "/rootB"
        try? SelfTestFixture.write([SelfTestFixture.line(session: "RB", date: moment(0, 9), input: 88, output: 0)], to: rootB + "/p/b.jsonl", trailingNewline: true)
        do {
            let switched = try store.usage(rootPath: rootB, now: now, timeZone: timeZone)
            reporter.check("换根触发重建", switched.scan.rebuiltCache)
            reporter.equal("换根后只统计新根", switched.stats.today.total, 88)
            reporter.equal("换根后文件数", switched.stats.fileCount, 1)
            let back = try store.usage(rootPath: root, now: now, timeZone: timeZone)
            reporter.equal("换回旧根统计恢复", back.stats.today.total, boundaryResult.stats.today.total)
        } catch {
            reporter.check("根目录切换测试", false, "\(error)")
        }

        reporter.group("Claude 缓存 · 读取失败与恢复")
        if getuid() == 0 {
            reporter.skip("读取失败恢复", "以 root 运行时 chmod 000 无效")
        } else {
            let locked = root + "/projE/locked.jsonl"
            try? SelfTestFixture.write([SelfTestFixture.line(session: "LK", date: moment(0, 9), input: 500, output: 0)], to: locked, trailingNewline: true)
            guard let readable = scan() else { return }
            let withLocked = readable.stats.today.total
            try? SelfTestFixture.write([
                SelfTestFixture.line(session: "LK", date: moment(0, 9), input: 500, output: 0),
                SelfTestFixture.line(session: "LK", date: moment(0, 10), input: 1, output: 0)
            ], to: locked, trailingNewline: true)
            chmod(locked, 0o000)
            guard let failed = scan() else { return }
            reporter.equal("读取失败计数", failed.scan.failedFiles, 1)
            reporter.equal("失败文件仍计入文件数", failed.stats.fileCount, readable.stats.fileCount)
            reporter.equal("失败文件不贡献统计", failed.stats.today.total, withLocked - 500)
            chmod(locked, 0o644)
            guard let recovered = scan() else { return }
            reporter.equal("恢复后重新读取", recovered.scan.failedFiles, 0)
            reporter.equal("恢复后统计正确", recovered.stats.today.total, withLocked + 1)
        }

        reporter.group("Claude 缓存 · 跨 collector 复用同一缓存")
        let liveRoot = rootDirectory + "/rootLive"
        let liveNow = Date()
        try? SelfTestFixture.write([SelfTestFixture.line(session: "LIVE", date: liveNow, input: 123, output: 0)], to: liveRoot + "/p/live.jsonl", trailingNewline: true)
        var config = AppConfig.defaultValue
        config.paths.claudeProjects = liveRoot
        config.sources.chromeBrowserUsage = false
        let semaphore = DispatchSemaphore(value: 0)
        var firstDetails: [String] = []
        var secondDetails: [String] = []
        Task {
            firstDetails = await QuotaCollector(config: config).claudeCodeLocalUsageCard().details
            secondDetails = await QuotaCollector(config: config).claudeCodeLocalUsageCard().details
            semaphore.signal()
        }
        semaphore.wait()
        let firstCacheLine = firstDetails.first { $0.hasPrefix("缓存: ") } ?? ""
        let secondCacheLine = secondDetails.first { $0.hasPrefix("缓存: ") } ?? ""
        reporter.check("第一次 collector 读取了文件", firstCacheLine.contains("读取 1"), firstCacheLine)
        reporter.check("第二次 collector 命中缓存", secondCacheLine.contains("读取 0 ·"), secondCacheLine)
        reporter.check("第二次 collector 零解析", secondCacheLine.contains("解析 0 行"), secondCacheLine)
        reporter.check("统计值一致", firstDetails.first == secondDetails.first, "\(String(describing: firstDetails.first))")
    }

    // MARK: 交付前审查修复回归

    private static func testReviewFixes(_ reporter: TestReporter, rootDirectory: String) {
        let timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 5, hour: 15, minute: 30))!
        let moment = calendar.startOfDay(for: now).addingTimeInterval(9 * 3600)

        // ---- 1. 身份包含 ctime：原地等长改写并回拨 mtime ----
        reporter.group("审查修复 1 · 原地等长改写 + 回拨 mtime 仍被检出（ctime）")
        let ctimeRoot = rootDirectory + "/fixCtime"
        let ctimeFile = ctimeRoot + "/p/inplace.jsonl"
        let storeCtime = ClaudeCodeUsageStore(persistenceURL: nil)
        let before = SelfTestFixture.line(session: "IP", date: moment, input: 111, output: 0)
        let after = SelfTestFixture.line(session: "IP", date: moment, input: 222, output: 0)
        reporter.equal("改写前后等长", before.utf8.count, after.utf8.count)
        try? SelfTestFixture.write([before], to: ctimeFile, trailingNewline: true)

        do {
            let warm = try storeCtime.usage(rootPath: ctimeRoot, now: now, timeZone: timeZone)
            reporter.equal("预热值", warm.stats.today.total, 111)
            var originalStat = stat()
            _ = lstat(ctimeFile, &originalStat)
            let savedMtime = originalStat.st_mtimespec

            SelfTestFixture.writeInPlace(after + "\n", to: ctimeFile)
            SelfTestFixture.setModificationTime(savedMtime, at: ctimeFile)

            var replacedStat = stat()
            _ = lstat(ctimeFile, &replacedStat)
            reporter.equal("inode 未变", UInt64(replacedStat.st_ino), UInt64(originalStat.st_ino))
            reporter.equal("size 未变", Int64(replacedStat.st_size), Int64(originalStat.st_size))
            reporter.equal("mtime 秒已回拨", Int64(replacedStat.st_mtimespec.tv_sec), Int64(savedMtime.tv_sec))
            reporter.equal("mtime 纳秒已回拨", Int64(replacedStat.st_mtimespec.tv_nsec), Int64(savedMtime.tv_nsec))
            reporter.check("ctime 已前进（无法回拨）",
                           replacedStat.st_ctimespec.tv_sec > originalStat.st_ctimespec.tv_sec
                            || (replacedStat.st_ctimespec.tv_sec == originalStat.st_ctimespec.tv_sec
                                && replacedStat.st_ctimespec.tv_nsec > originalStat.st_ctimespec.tv_nsec))

            let detected = try storeCtime.usage(rootPath: ctimeRoot, now: now, timeZone: timeZone)
            reporter.equal("原地改写被检出并重读", detected.scan.readFiles, 1)
            reporter.equal("统计已更新", detected.stats.today.total, 222)
        } catch {
            reporter.check("ctime 回归", false, "\(error)")
        }

        // ---- 1b. 仅 chmod（内容不变）也必须重新校验 ----
        reporter.group("审查修复 1b · 仅撤销读权限也会被检出")
        if getuid() == 0 {
            reporter.skip("chmod 000 检出", "以 root 运行时 chmod 000 无效")
        } else {
            let permRoot = rootDirectory + "/fixPerm"
            let permFile = permRoot + "/p/perm.jsonl"
            let storePerm = ClaudeCodeUsageStore(persistenceURL: nil)
            try? SelfTestFixture.write([SelfTestFixture.line(session: "PM", date: moment, input: 22, output: 0)], to: permFile, trailingNewline: true)
            do {
                let warm = try storePerm.usage(rootPath: permRoot, now: now, timeZone: timeZone)
                reporter.equal("预热值", warm.stats.today.total, 22)
                chmod(permFile, 0o000)
                let revoked = try storePerm.usage(rootPath: permRoot, now: now, timeZone: timeZone)
                reporter.equal("权限撤销后读取失败", revoked.scan.failedFiles, 1)
                reporter.equal("不再沿用旧缓存值", revoked.stats.today.total, 0)
                reporter.equal("文件数仍计入", revoked.stats.fileCount, 1)
                chmod(permFile, 0o644)
                let restored = try storePerm.usage(rootPath: permRoot, now: now, timeZone: timeZone)
                reporter.equal("恢复权限后重新读取", restored.scan.readFiles, 1)
                reporter.equal("恢复后统计正确", restored.stats.today.total, 22)
            } catch {
                reporter.check("权限回归", false, "\(error)")
            }
        }

        // ---- 2. 符号链接不重复计数 ----
        reporter.group("审查修复 2 · 符号链接按旧版语义排除")
        let linkRoot = rootDirectory + "/fixLink"
        let realFile = linkRoot + "/p/real.jsonl"
        let linkFile = linkRoot + "/p/link.jsonl"
        let storeLink = ClaudeCodeUsageStore(persistenceURL: nil)
        try? SelfTestFixture.write([SelfTestFixture.line(session: "LN", date: moment, input: 22, output: 0)], to: realFile, trailingNewline: true)
        reporter.equal("创建符号链接", symlink(realFile, linkFile), 0)
        do {
            let result = try storeLink.usage(rootPath: linkRoot, now: now, timeZone: timeZone)
            reporter.equal("符号链接不计入文件数", result.stats.fileCount, 1)
            reporter.equal("token 不翻倍", result.stats.today.total, 22)
            reporter.equal("消息数不翻倍", result.stats.today.messageCount, 1)
        } catch {
            reporter.check("符号链接回归", false, "\(error)")
        }

        // ---- 3. 持久化缓存权限 ----
        reporter.group("审查修复 3 · 缓存文件 0600、专用目录 0700")
        let secureRoot = rootDirectory + "/fixPerms"
        let dataRoot = secureRoot + "/data"
        try? SelfTestFixture.write([SelfTestFixture.line(session: "SEC", date: moment, input: 5, output: 0)], to: dataRoot + "/p/a.jsonl", trailingNewline: true)

        let ownedDirectory = secureRoot + "/owned"
        let ownedCache = ownedDirectory + "/claude-usage-cache.json"
        let ownedStore = ClaudeCodeUsageStore(persistenceURL: URL(fileURLWithPath: ownedCache), ownsDirectory: true)
        _ = try? ownedStore.usage(rootPath: dataRoot, now: now, timeZone: timeZone)
        reporter.check("缓存文件已写出", FileManager.default.fileExists(atPath: ownedCache))
        reporter.equal("缓存文件权限 0600", SelfTestFixture.permissions(of: ownedCache), 0o600)
        reporter.equal("专用目录权限 0700", SelfTestFixture.permissions(of: ownedDirectory), 0o700)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: ownedDirectory))?.filter { $0.hasSuffix(".tmp") } ?? []
        reporter.equal("没有残留临时文件", leftovers.count, 0)

        let externalDirectory = secureRoot + "/external"
        try? FileManager.default.createDirectory(atPath: externalDirectory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: NSNumber(value: Int16(0o755))])
        let externalCache = externalDirectory + "/cache.json"
        let externalStore = ClaudeCodeUsageStore(persistenceURL: URL(fileURLWithPath: externalCache), ownsDirectory: false)
        _ = try? externalStore.usage(rootPath: dataRoot, now: now, timeZone: timeZone)
        reporter.equal("自定义路径的文件仍是 0600", SelfTestFixture.permissions(of: externalCache), 0o600)
        reporter.equal("不修改用户指定的祖先目录权限", SelfTestFixture.permissions(of: externalDirectory), 0o755)

        // 覆盖持久化往返（含 ctime / incomplete 字段）
        let reloadStore = ClaudeCodeUsageStore(persistenceURL: URL(fileURLWithPath: ownedCache), ownsDirectory: true)
        do {
            let restored = try reloadStore.usage(rootPath: dataRoot, now: now, timeZone: timeZone)
            reporter.check("从磁盘缓存恢复", restored.scan.loadedPersistedCache)
            reporter.equal("磁盘缓存命中零读取", restored.scan.bytesRead, 0)
            reporter.equal("磁盘缓存统计一致", restored.stats.today.total, 5)
        } catch {
            reporter.check("持久化往返", false, "\(error)")
        }

        // ---- 4. 超长行 ----
        reporter.group("审查修复 4 · 超长行不再静默漏计")
        let longRoot = rootDirectory + "/fixLong"
        let longFile = longRoot + "/p/long.jsonl"
        // 4a：人为把上限压到很小，验证「跳过 + 显式报告不完整」，且不会被当成完整成功。
        let normalLine = SelfTestFixture.line(session: "OK", date: moment, input: 32, output: 0)
        SelfTestFixture.writeOversizeLine(
            to: longFile,
            fillerBytes: 2 << 20,
            session: "BIG",
            date: moment,
            input: 22,
            output: 0,
            trailingLines: [normalLine]
        )
        let cappedStore = ClaudeCodeUsageStore(persistenceURL: nil, maxLineBytes: 4096)
        do {
            let capped = try cappedStore.usage(rootPath: longRoot, now: now, timeZone: timeZone)
            reporter.equal("超长行被跳过后其余仍计入", capped.stats.today.total, 32)
            reporter.check("记录了超长行", capped.scan.oversizeLines >= 1, "oversize=\(capped.scan.oversizeLines)")
            reporter.equal("显式标记不完整文件数", capped.scan.incompleteFiles, 1)
            reporter.check("不算完整成功", !capped.scan.isComplete)
            reporter.check("摘要行说明不完整", capped.scan.summaryLine.contains("不完整"), capped.scan.summaryLine)
            let cachedAgain = try cappedStore.usage(rootPath: longRoot, now: now, timeZone: timeZone)
            reporter.check("命中缓存后仍报告不完整", !cachedAgain.scan.isComplete)
            reporter.equal("命中缓存后不完整文件数保持", cachedAgain.scan.incompleteFiles, 1)
        } catch {
            reporter.check("超长行上限回归", false, "\(error)")
        }

        // 4b：生产上限下，65 MiB 的合法 usage 行必须被正确解析。
        reporter.equal("生产单行上限 256 MB", ClaudeCodeUsageStore.defaultMaxLineBytes, 256 << 20)
        let hugeRoot = rootDirectory + "/fixHuge"
        let hugeFile = hugeRoot + "/p/huge.jsonl"
        SelfTestFixture.writeOversizeLine(
            to: hugeFile,
            fillerBytes: 65 << 20,
            session: "BIG",
            date: moment,
            input: 22,
            output: 0,
            trailingLines: [normalLine]
        )
        let hugeStore = ClaudeCodeUsageStore(persistenceURL: nil)
        do {
            let huge = try hugeStore.usage(rootPath: hugeRoot, now: now, timeZone: timeZone)
            reporter.equal("65 MB 合法行被正确解析", huge.stats.today.total, 54)
            reporter.equal("两条消息都计入", huge.stats.today.messageCount, 2)
            reporter.check("结果是完整成功", huge.scan.isComplete)
            reporter.equal("没有超长行", huge.scan.oversizeLines, 0)
        } catch {
            reporter.check("65 MB 行回归", false, "\(error)")
        }
        try? FileManager.default.removeItem(atPath: hugeRoot)

        // ---- 5. Chrome 稳定 ID 对象寻址 ----
        // 0.2.14 起 AppleScript 已移除；等价行为断言（reload/探测/读取都发给 tab id … of window id …、
        // 发送前复核 URL、寻址失败显式上报、找不到目标跳过）见 ChromeSelfTests.swift「读取流程」各组。
    }

    // MARK: 时间戳

    private static func testTimestampParsing(_ reporter: TestReporter) {
        reporter.group("时间戳快路径与 ISO8601DateFormatter 一致")
        let samples = [
            "2026-09-05T00:00:00Z",
            "2026-09-05T23:59:59.999Z",
            "2024-02-29T12:00:00.500Z",
            "2000-01-01T00:00:00.000Z",
            "1970-01-01T00:00:00Z",
            "2100-03-01T05:06:07.123Z",
            "2026-12-31T23:59:59Z",
            "1999-12-31T23:59:59.001Z"
        ]
        for sample in samples {
            let fast = ISO8601Fast.fastPath(sample)
            let slow = ISO8601Fast.formatterDate(from: sample)
            guard let fast, let slow else {
                reporter.check("快路径解析 \(sample)", false, "fast=\(String(describing: fast)) slow=\(String(describing: slow))")
                continue
            }
            reporter.check("快路径 == formatter \(sample)", abs(fast.timeIntervalSince1970 - slow.timeIntervalSince1970) < 1e-6,
                           "\(fast.timeIntervalSince1970) vs \(slow.timeIntervalSince1970)")
        }
        for fallback in ["2026-09-05T10:00:00+08:00", "2026-09-05T10:00:00.123456Z", "not-a-date", "2026-02-30T00:00:00Z", "2026-09-05T10:00:00"] {
            reporter.check("非标准格式回落 formatter: \(fallback)", ISO8601Fast.fastPath(fallback) == nil)
        }
        reporter.check("带时区偏移仍能解析", ISO8601Fast.date(from: "2026-09-05T10:00:00+08:00") != nil)
    }

    // MARK: 自动刷新调度策略

    private static func testScheduler(_ reporter: TestReporter) {
        reporter.group("自动刷新调度策略")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let normal = RefreshSchedulerPolicy(baseInterval: 300, powerSavingEnabled: true)

        reporter.equal("默认间隔 5 分钟", normal.effectiveInterval, 300)
        reporter.equal("从未刷新时立即刷新", normal.decide(now: now, lastRefreshStartedAt: nil), .fire)
        reporter.equal("过期后触发", normal.decide(now: now, lastRefreshStartedAt: now.addingTimeInterval(-400)), .fire)
        reporter.equal("未过期时等待剩余时间", normal.decide(now: now, lastRefreshStartedAt: now.addingTimeInterval(-100)), .wait(200))
        reporter.equal("手动刷新后自动顺延", normal.nextDelay(now: now, lastRefreshStartedAt: now.addingTimeInterval(-5)), 295)
        reporter.equal("刚刷新完顺延整个间隔", normal.nextDelay(now: now, lastRefreshStartedAt: now), 300)
        reporter.equal("临界处不小于最小延迟", normal.nextDelay(now: now, lastRefreshStartedAt: now.addingTimeInterval(-299.9)),
                       RefreshSchedulerPolicy.minimumDelay)
        reporter.equal("过期后 nextDelay 也不为 0", normal.nextDelay(now: now, lastRefreshStartedAt: now.addingTimeInterval(-9999)),
                       RefreshSchedulerPolicy.minimumDelay)

        let lowPower = RefreshSchedulerPolicy(baseInterval: 300, powerSavingEnabled: true, lowPowerModeEnabled: true)
        reporter.equal("低电量至少 10 分钟", lowPower.effectiveInterval, 600)
        reporter.check("低电量标记为已放宽", lowPower.isLowPowerRelaxed)
        reporter.equal("低电量下 400 秒未到期", lowPower.decide(now: now, lastRefreshStartedAt: now.addingTimeInterval(-400)), .wait(200))

        let lowPowerOff = RefreshSchedulerPolicy(baseInterval: 300, powerSavingEnabled: false, lowPowerModeEnabled: true)
        reporter.equal("关闭节能模式不放宽", lowPowerOff.effectiveInterval, 300)

        let tenMinute = RefreshSchedulerPolicy(baseInterval: 600, powerSavingEnabled: true, lowPowerModeEnabled: true)
        reporter.equal("10 分钟档取较大值不叠加", tenMinute.effectiveInterval, 600)

        let asleep = RefreshSchedulerPolicy(baseInterval: 300, powerSavingEnabled: true, systemAsleep: true)
        reporter.equal("系统睡眠暂停", asleep.decide(now: now, lastRefreshStartedAt: nil), .paused)
        reporter.equal("系统睡眠停表", asleep.nextDelay(now: now, lastRefreshStartedAt: nil), nil)
        reporter.equal("暂停原因", asleep.pauseReason, "系统睡眠")

        let screenOff = RefreshSchedulerPolicy(baseInterval: 300, powerSavingEnabled: true, screensAsleep: true)
        reporter.equal("屏幕关闭暂停", screenOff.decide(now: now, lastRefreshStartedAt: nil), .paused)
        reporter.equal("屏幕关闭原因", screenOff.pauseReason, "屏幕关闭")

        let screenOffNoSaving = RefreshSchedulerPolicy(baseInterval: 300, powerSavingEnabled: false, screensAsleep: true)
        reporter.equal("关闭节能模式不暂停", screenOffNoSaving.pauseReason, nil)

        // 唤醒场景：睡了 2 小时 -> 只补一次；睡了 10 秒 -> 不补刷。
        let wokeLate = normal.decide(now: now, lastRefreshStartedAt: now.addingTimeInterval(-7200))
        reporter.equal("长时间睡眠后补一次", wokeLate, .fire)
        let wokeEarly = normal.decide(now: now, lastRefreshStartedAt: now.addingTimeInterval(-10))
        reporter.equal("短暂息屏后不补刷", wokeEarly, .wait(290))
    }

    // MARK: Shell

    private static func testShell(_ reporter: TestReporter) {
        reporter.group("Shell.run 大输出不死锁")
        do {
            // stdout 4MB + stderr 4MB，远超 64KB 管道缓冲：旧实现会死锁。
            let output = try Shell.run(
                "/bin/sh",
                arguments: ["-c", "dd if=/dev/zero bs=1000 count=4000 2>/dev/null; dd if=/dev/zero bs=1000 count=4000 1>&2 2>/dev/null"],
                timeout: 60
            )
            reporter.equal("stdout 完整读取", output.utf8.count, 4_000_000)
        } catch {
            reporter.check("大输出读取", false, "\(error)")
        }

        reporter.group("Shell.run 看门狗")
        let started = Date()
        do {
            _ = try Shell.run("/bin/sleep", arguments: ["30"], timeout: 1)
            reporter.check("超时应抛错", false)
        } catch {
            let elapsed = Date().timeIntervalSince(started)
            reporter.check("超时在 10 秒内返回", elapsed < 10, "elapsed=\(elapsed)")
            reporter.check("超时错误信息包含超时", "\(error)".contains("超时"), "\(error)")
        }
    }

    // MARK: 网页解析

    private static func testBrowserParsing(_ reporter: TestReporter) {
        reporter.group("网页文本解析（合成页面）")
        let codexText = """
        Codex 分析
        每周使用限额
        68% 剩余
        重置时间: 2026年9月8日 10:00
        """
        let claudeText = """
        Plan usage limits
        Current session
        23% used
        Resets in 3h 12m
        All models
        41% used
        Claude Design
        7% used
        """
        let pages = [
            BrowserTextPage(url: BrowserUsageTargets.codexUsageURL, lines: LineTools.normalize([codexText], deduplicate: false), source: "合成页面"),
            BrowserTextPage(url: BrowserUsageTargets.claudeUsageURL, lines: LineTools.normalize([claudeText], deduplicate: false), source: "合成页面")
        ]
        reporter.equal("合成两个页面", pages.count, 2)

        guard pages.count == 2 else { return }
        reporter.check("Codex URL 识别", BrowserUsageTargets.isCodexUsageURL(pages[0].url))
        reporter.check("Claude URL 识别", BrowserUsageTargets.isClaudeUsageURL(pages[1].url))

        let codexMetrics = BrowserUsageParser.parseCodex(lines: pages[0].lines)
        reporter.equal("Codex 指标数量", codexMetrics.count, 1)
        reporter.equal("Codex 周额度剩余", codexMetrics.first?.remainingPercent, 68)
        reporter.equal("Codex 指标名称未变", codexMetrics.first?.label, "每周使用限额")

        let claudeMetrics = BrowserUsageParser.parseClaude(lines: pages[1].lines)
        reporter.equal("Current session used", claudeMetrics.first(where: { $0.label == "Current session" })?.usedPercent, 23)
        reporter.equal("All models used", claudeMetrics.first(where: { $0.label == "All models" })?.usedPercent, 41)
        reporter.equal("Claude Design used", claudeMetrics.first(where: { $0.label == "Claude Design" })?.usedPercent, 7)
    }

    // MARK: 沿用上次成功

    @MainActor private static func testWebCardContinuity(_ reporter: TestReporter) {
        reporter.group("网页沿用上次成功：只信任 confirmedAt，不叠加，不吞错误")
        let delegate = AppDelegate()
        let confirmedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let goodCard = QuotaCard(
            provider: "Claude 网页额度",
            headline: "最高 41% used",
            details: ["Current session: 23% used", "All models: 41% used", "来源: Chrome DOM"],
            status: .ok,
            remainingUSD: nil,
            statusBarHint: "59%",
            progress: [QuotaProgress(label: "All models", percent: 59, valueText: "59% 剩余", detail: nil)],
            confirmedAt: confirmedAt
        )
        let unconfirmedWithProgress = QuotaCard(
            provider: "Claude 网页额度",
            headline: "未确认的进度",
            details: ["不应被沿用"],
            status: .ok,
            remainingUSD: nil,
            statusBarHint: "1%",
            progress: [QuotaProgress(label: "All models", percent: 1, valueText: "1% 剩余", detail: nil)]
        )
        let badCard = QuotaCard(
            provider: "Claude 网页额度",
            headline: "自动化权限被拒绝",
            details: ["枚举窗口失败: macOS 拒绝了对 Google Chrome 的自动化控制 [-1743]", ChromeCardBuilder.permissionHint, ChromeCardBuilder.continuityNote],
            status: .unavailable,
            remainingUSD: nil,
            statusBarHint: nil
        )

        let noHistory = delegate.applyWebCardContinuity(to: Snapshot(updatedAt: Date(), cards: [badCard]))
        reporter.equal("没有上次成功时如实显示失败", noHistory.cards[0].headline, "自动化权限被拒绝")
        reporter.check("没有上次成功时无进度无百分比", noHistory.cards[0].progress.isEmpty && noHistory.cards[0].statusBarHint == nil)

        _ = delegate.applyWebCardContinuity(to: Snapshot(updatedAt: Date(), cards: [unconfirmedWithProgress]))
        let stillNoHistory = delegate.applyWebCardContinuity(to: Snapshot(updatedAt: Date(), cards: [badCard]))
        reporter.equal("有进度但没有 confirmedAt 的卡片不会成为上次成功", stillNoHistory.cards[0].headline, "自动化权限被拒绝")

        _ = delegate.applyWebCardContinuity(to: Snapshot(updatedAt: Date(), cards: [goodCard]))
        var detailCounts: [Int] = []
        var hints: [String?] = []
        var last: Snapshot?
        for _ in 0..<4 {
            let result = delegate.applyWebCardContinuity(to: Snapshot(updatedAt: Date(), cards: [badCard], diagnosticsLines: ["候选 Chrome 主进程: 2"]))
            detailCounts.append(result.cards[0].details.count)
            hints.append(result.cards[0].statusBarHint)
            last = result
        }
        let card = last?.cards[0]
        reporter.equal("警告行数每轮固定（不累积）", Set(detailCounts).count, 1)
        reporter.equal("行数 = 本次标题 1 + 本次原因 2 + 分隔 1 + 上次 3", detailCounts.first, 7)
        reporter.check("状态栏百分比沿用", hints.allSatisfy { $0 == "59%" }, "\(hints)")
        reporter.check("保留本轮阶段与 OSStatus", card?.details.contains { $0.contains("枚举窗口失败") && $0.contains("-1743") } == true, "\(String(describing: card?.details))")
        reporter.check("保留本轮可操作原因", card?.details.contains(ChromeCardBuilder.permissionHint) == true)
        reporter.check("保留上次成功值与时间", card?.details.contains("Current session: 23% used") == true && card?.headline.contains(Formatters.clock(confirmedAt)) == true, "\(String(describing: card?.headline))")
        reporter.equal("诊断行原样保留", last?.diagnosticsLines, ["候选 Chrome 主进程: 2"])
        reporter.check("沿用卡片自身不是已确认", card?.confirmedAt == nil)
        reporter.check("面板备注说明本次失败", card?.note?.contains("自动化权限被拒绝") == true)
        reporter.equal("进度条沿用", card?.progress.count, 1)
        reporter.equal("状态降级为 warning", card?.status, .warning)

        let laterAt = confirmedAt.addingTimeInterval(600)
        let newGood = QuotaCard(
            provider: "Claude 网页额度",
            headline: "最高 50% used",
            details: ["All models: 50% used", "来源: Chrome DOM"],
            status: .ok,
            remainingUSD: nil,
            statusBarHint: "50%",
            progress: [QuotaProgress(label: "All models", percent: 50, valueText: "50% 剩余", detail: nil)],
            confirmedAt: laterAt
        )
        _ = delegate.applyWebCardContinuity(to: Snapshot(updatedAt: Date(), cards: [newGood]))
        let afterUpdate = delegate.applyWebCardContinuity(to: Snapshot(updatedAt: Date(), cards: [badCard]))
        reporter.check("真成功后沿用的是新值与新时间",
                       afterUpdate.cards[0].headline.contains("50% used") && afterUpdate.cards[0].headline.contains(Formatters.clock(laterAt)),
                       afterUpdate.cards[0].headline)
        reporter.equal("真成功后状态栏百分比更新", afterUpdate.cards[0].statusBarHint, "50%")
    }

    // MARK: 版本号一致性

    /// `--version` 打印的 `appVersion` 必须与随包 Info.plist 对齐：短版本号逐字相等、
    /// `CFBundleVersion` 是正整数 build 号。0.2.18 起钉住这一条，避免下次升版本时只改一处。
    /// 只有从 .app 包里跑自检时才有 Info.plist（`make test` 正是这样跑的）；直接跑可执行文件时跳过。
    private static func testVersionConsistency(_ reporter: TestReporter) {
        reporter.group("版本号一致性（appVersion ↔ Info.plist）")
        guard let info = Bundle.main.infoDictionary,
              let shortVersion = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String else {
            reporter.skip("appVersion 与 Info.plist 一致", "当前不是从 .app 包里运行，读不到 Info.plist")
            return
        }
        reporter.equal("CFBundleShortVersionString = appVersion", shortVersion, appVersion)
        reporter.equal("系统展示名称与应用一致", info["CFBundleDisplayName"] as? String, appName)
        reporter.equal("改名保留应用身份", info["CFBundleIdentifier"] as? String, "com.local.aiquotabar")
        reporter.equal("改名保留配置目录", ConfigStore().applicationSupportURL.lastPathComponent, "AIQuotaBar")
        reporter.check("CFBundleVersion 是正整数 build 号", (Int(build) ?? 0) > 0, build)
    }

    // MARK: 默认值

    private static func testDefaults(_ reporter: TestReporter) {
        reporter.group("默认设置")
        if UserDefaults.standard.string(forKey: "refreshCadence") == nil {
            reporter.equal("没有保存过选择时默认 5 分钟", RefreshCadence.load(), .fiveMinutes)
            reporter.check("确认未保存过", !RefreshCadence.hasStoredPreference)
        } else {
            reporter.check("已保存的刷新档位被尊重", RefreshCadence.hasStoredPreference)
            reporter.equal("加载值与保存值一致",
                           RefreshCadence.load().rawValue,
                           UserDefaults.standard.string(forKey: "refreshCadence"))
        }
        reporter.equal("1 分钟档 = 60s", RefreshCadence.oneMinute.seconds, 60)
        reporter.equal("3 分钟档 = 180s", RefreshCadence.threeMinutes.seconds, 180)
        reporter.equal("5 分钟档 = 300s", RefreshCadence.fiveMinutes.seconds, 300)
        reporter.equal("10 分钟档 = 600s", RefreshCadence.tenMinutes.seconds, 600)
        if UserDefaults.standard.object(forKey: "powerSavingEnabled") == nil {
            reporter.check("节能模式默认开启", PowerSavingSetting.load())
        } else {
            reporter.skip("节能模式默认值", "本机已保存过用户选择")
        }
        reporter.equal("低电量最小间隔 10 分钟", PowerSavingSetting.lowPowerMinimumInterval, 600)
        reporter.check("API 计费默认关闭", !AppConfig.defaultValue.sources.openAICosts && !AppConfig.defaultValue.sources.anthropicCosts)
    }
}

enum Benchmark {
    static func run(arguments: [String]) -> Int32 {
        var root = PathTools.expandTilde("~/.claude/projects")
        if let index = arguments.firstIndex(of: "--root"), index + 1 < arguments.count {
            root = PathTools.expandTilde(arguments[index + 1])
        }
        var warmRounds = 3
        if let index = arguments.firstIndex(of: "--rounds"), index + 1 < arguments.count,
           let value = Int(arguments[index + 1]), value > 0 {
            warmRounds = value
        }

        print("\(appName) Benchmark \(appVersion)")
        print("统计根目录: \(root)")
        print("说明: 只输出聚合数字与性能指标，不输出任何会话内容。")

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            print("错误: 目录不存在 \(root)")
            return 1
        }

        // 独立实例 + 不落盘：每次运行都是真正的冷缓存，结果可重复。
        let store = ClaudeCodeUsageStore(persistenceURL: nil)
        let now = Date()

        do {
            let cold = try store.usage(rootPath: root, now: now)
            print("")
            print("冷缓存: \(format(seconds: cold.scan.elapsed)) · 读取 \(format(bytes: cold.scan.bytesRead)) · 扫描 \(cold.scan.linesScanned) 行 · 解析 \(cold.scan.parsedLines) 行")
            print("        文件 \(cold.scan.fileCount) 个 · 读取 \(cold.scan.readFiles) · 失败 \(cold.scan.failedFiles) · 超长行 \(cold.scan.oversizeLines)")

            for round in 1...warmRounds {
                let warm = try store.usage(rootPath: root, now: now)
                print("热缓存 #\(round): \(format(seconds: warm.scan.elapsed)) · 读取 \(format(bytes: warm.scan.bytesRead)) · 解析 \(warm.scan.parsedLines) 行 · 命中 \(warm.scan.cachedFiles)")
            }

            let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: now) ?? now
            let crossDay = try store.usage(rootPath: root, now: nextDay)
            print("跨日重算: \(format(seconds: crossDay.scan.elapsed)) · 读取 \(format(bytes: crossDay.scan.bytesRead)) · 解析 \(crossDay.scan.parsedLines) 行")

            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print("峰值内存 maxRSS: \(format(bytes: Int64(usage.ru_maxrss)))")

            print("")
            print("汇总（聚合值）:")
            print("  今日 token \(cold.stats.today.total) · 消息 \(cold.stats.today.messageCount) · 会话 \(cold.stats.today.sessionCount)")
            print("  近 7 天 token \(cold.stats.week.total) · 消息 \(cold.stats.week.messageCount) · 会话 \(cold.stats.week.sessionCount)")
            print("  近 7 天拆分: 输入 \(cold.stats.week.input) · 输出 \(cold.stats.week.output) · Cache \(cold.stats.week.cacheTotal)")
            if let lastDate = cold.stats.lastDate {
                print("  最近事件: \(Formatters.date(lastDate))")
            }
            return 0
        } catch {
            print("错误: \(error.localizedDescription)")
            return 1
        }
    }

    private static func format(seconds: TimeInterval) -> String {
        seconds >= 1 ? String(format: "%.3f s", seconds) : String(format: "%.1f ms", seconds * 1000)
    }

    private static func format(bytes: Int64) -> String {
        if bytes >= 1_048_576 { return String(format: "%.2f MB", Double(bytes) / 1_048_576.0) }
        if bytes >= 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return "\(bytes) B"
    }
}

func runSnapshotAndExit() {
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        let config = ConfigStore().loadOrCreate()
        let snapshot = await QuotaCollector(config: config, claudeMetric: .load()).collect()
        let text = SnapshotRenderer.plainText(snapshot)
        FileHandle.standardOutput.write(Data(text.utf8))
        semaphore.signal()
    }
    semaphore.wait()
}

// Private Kimi supervisor modes are matched by position and checked first:
// their trailing argv belongs to the supervised CLI (for example `--version`)
// and must never trigger any of the app's own `contains` switches below.
if CommandLine.arguments.count > 1 && CommandLine.arguments[1] == "--kimi-supervisor" {
    KimiSupervisedProcess.supervisorMain(CommandLine.arguments)
}
if CommandLine.arguments.count > 1 && CommandLine.arguments[1] == "--kimi-supervisor-parent-fixture" {
    KimiSupervisedProcess.parentFixtureMain(CommandLine.arguments)
}

if CommandLine.arguments.contains("--version") {
    print("\(appName) \(appVersion)")
    exit(0)
}

if CommandLine.arguments.contains("--kd-self-test") {
    exit(MainActor.assumeIsolated { SelfTest.runKimiDSH() })
}

if CommandLine.arguments.contains("--local-quota-diagnostics") {
    // 与生产同一入口：开关关闭时只读被动快照；开启时组合主动通道（只输出可见百分比与来源标签，不含任何凭据）。
    let claudeEntry = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var claudeCard: QuotaCard?
    Task.detached {
        claudeCard = await LocalQuota.readClaudeCombined(metric: .allModels, force: true)
        claudeEntry.signal()
    }
    claudeEntry.wait()
    let entries: [(String, QuotaCard?)] = [
        ("Codex", LocalQuota.readCodex()), ("Claude", claudeCard)
    ]
    // Keep diagnostics limited to the same visible quota numbers and labels.
    for (name, card) in entries {
        let metrics = card?.progress.map { "\($0.label): \($0.valueText)" }.joined(separator: " · ")
        print("\(name): \(card?.quotaSourceLabel ?? "不可用")\(metrics.map { " · \($0)" } ?? "")")
    }
    exit(entries.allSatisfy { $0.1 == nil } ? 1 : 0)
}

if CommandLine.arguments.contains("--antigravity-quota-diagnostics") {
    do {
        let card = try AntigravityCLIQuota.executable() == nil ? AntigravityQuota.read() : AntigravityCLIQuota.read()
        // 原始标签逐字输出；Gemini 家族读数在其后追加 `[Gemini · 档位]` 标注，便于对照分组识别是否命中。
        for metric in card.progress {
            print("\(metric.label): \(metric.valueText)\(AntigravityGeminiFamily.diagnosticTag(metricLabel: metric.label))")
        }
        exit(0)
    } catch {
        print((error as? AntigravityQuota.Failure)?.rawValue ?? AntigravityQuota.Failure.ambiguous.rawValue)
        exit(1)
    }
}

if CommandLine.arguments.contains("--check-for-updates") {
    // Support check using the exact same production query without launching
    // the app, reading quotas, or disturbing any running instance.
    Task.detached {
        do {
            switch try await ReleaseUpdate.check(installed: appVersion) {
            case let .newer(tag, page): print("update: \(tag) \(page.absoluteString)")
            case let .noNewerStableRelease(tag): print("no newer stable release: \(tag) (installed \(appVersion))")
            case .noPublicStableRelease: print("no public stable release found")
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Unable to check GitHub releases.\n".utf8))
            exit(1)
        }
    }
    dispatchMain()
}

if CommandLine.arguments.contains("--self-test") {
    exit(MainActor.assumeIsolated { SelfTest.run() })
}

if CommandLine.arguments.contains("--surface-smoke-test") {
    exit(MainActor.assumeIsolated { QuotaSurfaceSmoke.run() })
}

if CommandLine.arguments.contains("--benchmark") {
    exit(Benchmark.run(arguments: CommandLine.arguments))
}

if CommandLine.arguments.contains("--browser-diagnostics") || CommandLine.arguments.contains("--managed-login-smoke-test") {
    print("Browser quota reading was removed. Use --local-quota-diagnostics.")
    exit(2)
}

if CommandLine.arguments.contains("--print-snapshot") {
    runSnapshotAndExit()
    exit(0)
}

let singleInstanceLock = SingleInstanceLock.acquire()
if singleInstanceLock == nil {
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime((singleInstanceLock, delegate)) {
        app.run()
    }
}
