import AppKit

@MainActor
private final class UsageTrendConsentButton: NSButton {
    private let selectionChanged: (Bool) -> Void

    init(source: UsageTrendSource, enabled: Bool, selectionChanged: @escaping (Bool) -> Void) {
        self.selectionChanged = selectionChanged
        super.init(frame: .zero)
        setButtonType(.switch)
        title = source.title
        setAccessibilityLabel(L("history.agents.optInSource", source.title))
        controlSize = .small
        state = enabled ? .on : .off
        target = self
        action = #selector(toggle(_:))
    }

    required init?(coder: NSCoder) { nil }
    @objc private func toggle(_ sender: NSButton) { selectionChanged(sender.state == .on) }
}

/// The V3 Pen artboard fixes the popover at 380 pt with a 20 pt inset.
/// This view renders only saved quota data; sources absent from the installed
/// collector are explicitly marked as not connected rather than mocked.
final class PenQuotaView: NSView {
    enum Page: String, CaseIterable {
        case quotas = "额度", usage = "用量", billing = "账单"

        var title: String {
            switch self {
            case .quotas: return L("common.quota")
            case .usage: return L("common.usage")
            case .billing: return L("common.billing")
            }
        }
    }
    static let width: CGFloat = 380
    /// Kimi Code and the DSH wallet use fixed rows, so a reading never moves
    /// the surrounding layout.
    static let contentHeight: CGFloat = 392
    /// “用量”页来源开关的列数。380pt 宽的弹窗在 20pt 边距内只放得下两列原生开关。
    static let usageToggleColumns = 2
    private let snapshot: Snapshot?
    private let page: Page
    private let style: VisualizationStyle
    private let installed: Set<QuotaSetupWindow.DesktopProvider>
    private let kimiMetric: String?
    private let usageHistory: UsageHistorySession?
    private let usageControlsHeight: CGFloat
    /// Strings drawn in the last pass; lets tests verify on-canvas content.
    private(set) var drawnText: [String] = []

    init(snapshot: Snapshot?, page: Page, style: VisualizationStyle, installed: Set<QuotaSetupWindow.DesktopProvider>,
         kimiMetric: String? = nil, usageHistory: UsageHistorySession? = nil, usageTrend: UsageTrendController? = nil) {
        self.snapshot = snapshot
        self.page = page
        self.style = style
        self.installed = installed
        self.kimiMetric = kimiMetric
        self.usageHistory = page == .usage ? usageHistory : nil
        let sources = page == .usage && usageHistory != nil
            ? UsageTrendSource.allCases.filter { usageTrend?.supported.contains($0) == true } : []
        // 来源开关按 2 列网格折行：每行 24pt，外加 4pt 与图表的间距。
        // 1 行（≤ 2 个来源）= 28pt，与 v1.0.x 单行布局像素级一致；
        // 2 行（3 个来源）= 52pt，47 + 52 + 图表 242 = 341 ≤ contentHeight 392，
        // 不需要额外滚动，也不需要把开关包进卡片。
        let rows = (sources.count + Self.usageToggleColumns - 1) / Self.usageToggleColumns
        usageControlsHeight = rows == 0 ? 0 : CGFloat(rows) * 24 + 4
        let extra = page == .quotas ? Self.additionalQuotaHeight(snapshot) : 0
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.contentHeight + extra))
        setAccessibilityElement(self.usageHistory == nil)
        // The mounted history view provides its own accessibility elements.
        if self.usageHistory == nil { setAccessibilityLabel(accessibleSummary()) }
        if let history = self.usageHistory {
            let enabled = sources.contains { usageTrend?.enabled.contains($0) == true }
            history.setEmptyState(sources.isEmpty ? .unsupported : (enabled ? .noRecords : .optInRequired))
            history.captureFocusForReparenting()
            let chart = history.view
            chart.removeFromSuperview()
            chart.frame = NSRect(x: 20, y: 47 + usageControlsHeight,
                                 width: Self.width - 40, height: UsageHistoryView.height)
            addSubview(chart)
            for (index, source) in sources.enumerated() {
                let toggle = UsageTrendConsentButton(source: source, enabled: usageTrend?.enabled.contains(source) == true) {
                    [weak usageTrend] enabled in usageTrend?.setEnabled(source, enabled)
                }
                // 先行后列：第 0、1 个在第一行左右两列，第 2 个换到第二行左列。
                // 列宽 163pt + 2pt 间隔，第二列右缘 20 + 165 + 163 = 348 ≤ 380 - 20。
                let column = index % Self.usageToggleColumns, row = index / Self.usageToggleColumns
                toggle.frame = NSRect(x: 20 + 165 * CGFloat(column), y: 47 + 24 * CGFloat(row), width: 163, height: 22)
                addSubview(toggle)
            }
        }
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private var dark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private var coral: NSColor { dark ? rgb(0xFF896C) : rgb(0xB83D20) }
    private var teal: NSColor { dark ? rgb(0x43E0CA) : rgb(0x00786A) }
    private var amber: NSColor { dark ? rgb(0xF3CB83) : rgb(0x89590D) }

    private func rgb(_ value: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    private func card(_ provider: String) -> QuotaCard? {
        snapshot?.cards.first { $0.provider == provider }
    }

    private var claude: QuotaCard? { card("Claude 网页额度") }
    private var codex: QuotaCard? { card("Codex 网页额度") }
    private var antigravity: QuotaCard? { AntigravityQuota.card(in: snapshot) }
    private var kimiCode: QuotaCard? { card(KimiCodeQuota.cardKey) }
    private var wallet: QuotaCard? { card(DSHWalletQuota.cardKey) }

    /// The rail-selected Kimi Code window, else the first reported one.
    private var kimiWindow: QuotaProgress? {
        kimiCode?.progress.first { $0.label == kimiMetric } ?? kimiCode?.progress.first
    }
    private var kimiValue: String {
        if let kimiWindow { return "\(Formatters.percentCompact(kimiWindow.clampedPercent))%" }
        return kimiCode.map(QuotaDisplay.headline) ?? L("common.disconnected")
    }
    private var kimiSubtitle: String {
        if let kimiWindow { return "\(QuotaDisplay.metric(kimiWindow.label)) · \(kimiCode.flatMap(QuotaDisplay.source) ?? L("source.kimi"))" }
        return kimiCode == nil ? L("popover.officialRolling") : L("common.rollingUnavailable")
    }

    static func additionalQuotaHeight(_ snapshot: Snapshot?) -> CGFloat {
        let groups = AntigravityQuota.card(in: snapshot).map(AntigravityQuota.summaries)?.count ?? 0
        let credits = snapshot?.codexCard?.codexSupplementalCreditsText
        return CGFloat(max(0, groups - 2) * 17) + (credits == nil ? 0 : 20)
    }
    private var usage: [QuotaCard] {
        snapshot?.cards.filter { $0.provider.hasSuffix("本机记录") } ?? []
    }

    private func accessibleSummary() -> String {
        switch page {
        case .quotas:
            let metrics = [claude, codex, antigravity].compactMap { $0 }.flatMap { entry in
                [QuotaDisplay.provider(entry), QuotaDisplay.headline(entry)] + entry.progress.map {
                    "\(QuotaDisplay.metric($0.label)) \(Formatters.percentCompact($0.clampedPercent))%"
                }
                    + (entry.codexCreditsText.map { [L("popover.creditsValue", $0)] } ?? [])
            }
            let clients = QuotaSetupWindow.DesktopProvider.allCases
                .filter { ($0 != .antigravity || antigravity == nil) && ($0 != .deepSeek || wallet == nil) }
                .map { "\($0.rawValue) \($0.availability(in: installed))" }
            let walletSummary = wallet.map { ["DeepSeek Harness", L("common.experimental"), QuotaDisplay.headline($0)] + QuotaDisplay.walletLines($0) } ?? []
            return ([L("common.quota")] + metrics + clients + walletSummary + ["Kimi Code", kimiSubtitle, kimiValue]).joined(separator: "，")
        case .usage: return ([L("popover.localUsage")] + usage.map { "\(QuotaDisplay.provider($0)) \($0.headline)" }).joined(separator: "，")
        case .billing: return L("popover.billingAX")
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        switch page {
        case .quotas: drawQuotas()
        case .usage: drawUsage()
        case .billing: text(L("popover.noBilling"), x: 20, y: 23, width: 340, size: 13, color: .secondaryLabelColor)
        }
    }

    /// Y coordinates use the Pen artboard minus the fixed 81 pt tab header.
    private func drawQuotas() {
        drawnText.removeAll()
        icon("asterisk", x: 20, y: 17, color: coral, bundleID: QuotaRailProvider.claude.bundleID)
        text("Claude", x: 43, y: 17, width: 110, size: 14, weight: .semibold)
        let source = claude.flatMap(QuotaDisplay.source) ?? (claude?.note != nil ? L("common.previousValue") : L("common.notRead"))
        text(source, x: 214, y: 19, width: 139, size: 10, color: .secondaryLabelColor, align: .right)
        hero(L("common.currentSession"), metric: claude?.progress.first { $0.label == ClaudeStatusMetric.currentSession.label }, x: 20)
        hero(L("common.thisWeek"), metric: claude?.progress.first { $0.label == ClaudeStatusMetric.allModels.label }, x: 196)
        rule(y: 135)
        let promoted = codex?.codexCreditsTakeover != nil
        let subtitle = promoted ? L("common.exhaustedCredits") : codex.flatMap(QuotaDisplay.source).map { L("popover.weeklySource", $0) } ??
            (codex?.note == nil ? L("popover.weeklyNotRead") : L("popover.weeklyPrevious"))
        row("Codex", subtitle: subtitle, value: snapshot?.codexDisplayHint(metric: .weekly) ?? L("common.notRead"),
            iconName: "terminal", y: 151, color: teal, bundleID: QuotaRailProvider.codex.bundleID, credits: promoted)
        let creditsOffset: CGFloat = codex?.codexSupplementalCreditsText == nil ? 0 : 20
        if let credits = codex?.codexSupplementalCreditsText {
            text(L("common.credits"), x: 44, y: 184, width: 100, size: 10, color: .secondaryLabelColor)
            text(credits, x: 151, y: 182, width: 209, size: 12, weight: .medium, align: .right, mono: true)
        }
        let gravityBundle = installed.contains(.antigravity) ? AntigravityQuota.bundleID : nil
        if let antigravity {
            icon("square.3.layers.3d", x: 20, y: 199 + creditsOffset, color: amber, bundleID: gravityBundle)
            text("Antigravity", x: 44, y: 197 + creditsOffset, width: 134, size: 13, weight: .semibold)
            text(QuotaDisplay.headline(antigravity), x: 44, y: 216 + creditsOffset, width: 136, size: 9, color: .secondaryLabelColor)
            for (index, group) in QuotaDisplay.antigravitySummaries(antigravity).enumerated() {
                text(group,
                     x: 183, y: 196 + creditsOffset + CGFloat(index) * 17, width: 177, size: 11, color: amber,
                     align: .right, mono: true)
            }
        } else {
            row("Antigravity", subtitle: L("common.modelQuota"),
                value: QuotaSetupWindow.DesktopProvider.antigravity.availability(in: installed),
                iconName: "square.3.layers.3d", y: 197 + creditsOffset, color: amber, bundleID: gravityBundle)
        }
        let extra = Self.additionalQuotaHeight(snapshot)
        row("Kimi Work", subtitle: L("common.sharedAllowance"), value: QuotaSetupWindow.DesktopProvider.kimi.availability(in: installed),
            iconName: "moon", y: 243 + extra, color: .secondaryLabelColor,
            bundleID: installed.contains(.kimi) ? QuotaSetupWindow.DesktopProvider.kimi.bundleID : nil)
        rule(y: 287 + extra)
        let walletBundle = installed.contains(.deepSeek) ? QuotaSetupWindow.DesktopProvider.deepSeek.bundleID : nil
        if let wallet {
            // Exact amounts only; no percentage or denominator for a wallet.
            // Recharge on the first line, bonus on the second, both exact.
            row("DeepSeek Harness", subtitle: L("dsh.badge", QuotaDisplay.headline(wallet)), value: QuotaDisplay.walletValue(wallet),
                iconName: "wallet.bifold", y: 300 + extra, color: .labelColor, bundleID: walletBundle, emphasized: true,
                secondary: QuotaDisplay.walletBonus(wallet))
        } else {
            row("DeepSeek Harness", subtitle: L("common.wallet"),
                value: QuotaSetupWindow.DesktopProvider.deepSeek.availability(in: installed),
                iconName: "wallet.bifold", y: 300 + extra, color: .secondaryLabelColor, bundleID: walletBundle)
        }
        row("Kimi Code", subtitle: kimiSubtitle, value: kimiValue, iconName: QuotaRailProvider.kimiCode.symbol,
            y: 346 + extra, color: QuotaRailProvider.kimiCode.accent)
    }

    private func hero(_ title: String, metric: QuotaProgress?, x: CGFloat) {
        text(title, x: x, y: 46, width: 157, size: 10, color: .secondaryLabelColor)
        text(metric.map { "\(Formatters.percentCompact($0.clampedPercent))%" } ?? "—",
             x: x, y: 57, width: 157, size: 26, weight: .semibold, mono: true)
        if style == .rings, let metric {
            let ring = NSBezierPath(ovalIn: NSRect(x: x + 126, y: 55, width: 22, height: 22))
            ring.lineWidth = 2.5
            NSColor.separatorColor.setStroke()
            ring.stroke()
            let part = NSBezierPath()
            part.appendArc(withCenter: NSPoint(x: x + 137, y: 66), radius: 11, startAngle: -90,
                           endAngle: -90 + metric.clampedPercent * 3.6, clockwise: false)
            part.lineWidth = 2.5
            coral.setStroke()
            if metric.clampedPercent > 0 { part.stroke() }
        } else {
            let track = NSRect(x: x, y: 94, width: 157, height: 4)
            LinearQuotaMeter.draw(in: track, fraction: metric.map { $0.clampedPercent / 100 },
                                  vertical: false, style: style, color: coral)
        }
        text(metric.flatMap { QuotaDisplay.detail($0) } ?? (metric == nil ? L("common.notRead") : ""), x: x, y: 107, width: 157,
             size: 10, color: .secondaryLabelColor)
    }

    private func row(_ title: String, subtitle: String, value: String, iconName: String, y: CGFloat, color: NSColor,
                     bundleID: String? = nil, credits: Bool = false, emphasized: Bool = false, secondary: String? = nil) {
        icon(iconName, x: 20, y: y + 2, color: color, bundleID: bundleID)
        text(title, x: 44, y: y, width: 195, size: 13, weight: .semibold)
        text(subtitle, x: 44, y: y + 18, width: secondary == nil ? 195 : 150, size: 10, color: .secondaryLabelColor)
        if let secondary {
            text(secondary, x: 198, y: y + 20, width: 162, size: 10, weight: .medium, align: .right, mono: true)
        }
        let numeric = credits || emphasized || value.hasSuffix("%")
        text(value, x: credits ? 120 : 250, y: y + 3, width: credits ? 240 : 110, size: 14,
             color: numeric ? color : .secondaryLabelColor, weight: .semibold, align: .right, mono: numeric)
    }

    private func drawUsage() {
        drawnText.removeAll()
        if usageHistory != nil {
            // Legacy summary cards (including thread totals) are not daily
            // Agent observations. Never present them beside the trend chart.
            text(UsageHistoryLabel.localized("history.agents.title", "每日 Token 用量 · 按 Agent"),
                 x: 20, y: 19, width: 340, size: 15, weight: .semibold)
            return
        }
        text(L("popover.localToken"), x: 20, y: 19, width: 340, size: 15, weight: .semibold)
        if usage.isEmpty {
            text(L("popover.noLocal"), x: 20, y: 53, width: 340, size: 12, color: .secondaryLabelColor)
        }
        for (index, entry) in usage.prefix(2).enumerated() {
            let y = CGFloat(52 + 108 * index)
            text(QuotaDisplay.provider(entry), x: 20, y: y, width: 340, size: 13, weight: .semibold)
            text(entry.headline, x: 20, y: y + 23, width: 340, size: 14, mono: true)
            for (line, detail) in entry.details.prefix(2).enumerated() {
                text(detail, x: 20, y: y + 47 + CGFloat(line * 16), width: 340, size: 11, color: .secondaryLabelColor)
            }
        }
    }

    private func text(_ content: String, x: CGFloat, y: CGFloat, width: CGFloat, size: CGFloat,
                      color: NSColor = .labelColor, weight: NSFont.Weight = .regular,
                      align: NSTextAlignment = .left, mono: Bool = false) {
        drawnText.append(content)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = align
        paragraph.lineBreakMode = .byTruncatingTail
        let font = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        (content as NSString).draw(in: NSRect(x: x, y: y, width: width, height: size + 6), withAttributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph
        ])
    }

    private func rule(y: CGFloat) {
        NSColor.separatorColor.withAlphaComponent(0.65).setFill()
        NSBezierPath(rect: NSRect(x: 20, y: y, width: 340, height: 1)).fill()
    }

    private func icon(_ name: String, x: CGFloat, y: CGFloat, color: NSColor, bundleID: String? = nil) {
        let rect = NSRect(x: x, y: y, width: 16, height: 16)
        if let bundleID, let image = ProviderAppIcon.installed(bundleID) {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [color])) else { return }
        symbol.draw(in: rect)
    }
}
