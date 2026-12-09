import AppKit
import QuartzCore

/// Both new surfaces are clients of the saved snapshot. They never collect,
/// read credentials, schedule refreshes, or infer an unavailable quota.
final class QuotaGlassView: NSVisualEffectView {
    init(material: NSVisualEffectView.Material) {
        super.init(frame: .zero)
        self.material = material
        blendingMode = .behindWindow
        state = .active
    }

    required init?(coder: NSCoder) { nil }
}

final class QuotaSurfaceButton: NSButton {
    private let invoke: () -> Void

    init(_ title: String, icon: String, iconOnly: Bool = false, action: @escaping () -> Void) {
        invoke = action
        super.init(frame: .zero)
        self.title = iconOnly ? "" : title
        image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        imagePosition = iconOnly ? .imageOnly : .imageLeading
        bezelStyle = .recessed
        toolTip = title
        setAccessibilityLabel(title)
        target = self
        self.action = #selector(activate)
    }

    required init?(coder: NSCoder) { nil }
    @objc private func activate() { invoke() }
}

private final class QuotaPopoverChrome: NSView {
    override var isFlipped: Bool { true }
}

/// Native popover anchored by AppKit to the real status item.
/// Refreshes replace only the dashboard; the scroll offset and controls stay.
@MainActor
final class QuotaPopover: NSObject {
    static let width: CGFloat = PenQuotaView.width
    let popover = NSPopover()
    // NSPopover supplies its own behind-window glass. A second effect view
    // here would stack materials and can make the surface look opaque.
    private let content = QuotaPopoverChrome()
    private let scroll = NSScrollView()
    private let railToggle: QuotaSurfaceButton
    private let selection = NSBox()
    private var tabButtons: [QuotaSurfaceButton] = []
    private var page: PenQuotaView.Page = .quotas
    private var savedSnapshot: Snapshot?
    private var installedDesktopProviders: Set<QuotaSetupWindow.DesktopProvider> = []
    private var savedStyle: VisualizationStyle = .bars
    private let orderDefaults: UserDefaults
    private let readingState = NSTextField(labelWithString: "")
    private let usageHistory = UsageHistorySession()
    private var usageTrend: UsageTrendController?
    private var mountedConsent: Set<UsageTrendSource> = []
    private var appearance: QuotaAppearance = .system
    private var appearanceObservation: NSKeyValueObservation?

    init(refresh: @escaping () -> Void, settings: @escaping () -> Void,
         toggleRail: @escaping () -> Void, orderDefaults: UserDefaults = .standard) {
        railToggle = QuotaSurfaceButton(L("rail.toggle"), icon: "sidebar.right", action: toggleRail)
        self.orderDefaults = orderDefaults
        super.init()
        let controller = NSViewController()
        // AppKit resolves the view controller's preferred size during the
        // first presentation. Seed both it and the initially empty view so
        // the header cannot size itself to just the left-side controls.
        let initialSize = NSSize(width: Self.width, height: PenQuotaView.contentHeight + 134)
        content.frame = NSRect(origin: .zero, size: initialSize)
        controller.view = content
        controller.preferredContentSize = initialSize
        popover.contentViewController = controller
        popover.contentSize = initialSize
        // Dismissal is managed explicitly so the status item can toggle the
        // popover without a system close on mouse-down reopening on mouse-up.
        popover.behavior = .applicationDefined
        popover.animates = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none

        // Match Pen V3: title at (21,16), header actions on the right, tabs
        // and underline at y=54/77, full-width material without nested cards.
        let title = NSTextField(labelWithString: appName)
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.frame = NSRect(x: 21, y: 16, width: 180, height: 24)
        content.addSubview(title)
        let header = [
            QuotaSurfaceButton(L("common.refresh"), icon: "arrow.clockwise", iconOnly: true, action: refresh),
            QuotaSurfaceButton(L("common.settings"), icon: "slider.horizontal.3", iconOnly: true, action: settings)
        ]
        for (index, button) in header.enumerated() {
            button.isBordered = false
            button.frame = NSRect(x: 297 + CGFloat(index) * 36, y: 14, width: 29, height: 26)
            content.addSubview(button)
        }
        let rule = NSBox(frame: NSRect(x: 20, y: 80, width: 340, height: 1))
        rule.boxType = .separator
        content.addSubview(rule)
        for (index, item) in PenQuotaView.Page.allCases.enumerated() {
            let button = QuotaSurfaceButton(item.title, icon: "") { [weak self] in self?.select(item) }
            button.isBordered = false
            button.imagePosition = .noImage
            button.font = .systemFont(ofSize: 13)
            button.alignment = .left
            button.frame = NSRect(x: 19 + CGFloat(index) * 72, y: 48, width: 66, height: 29)
            tabButtons.append(button)
            content.addSubview(button)
        }
        selection.boxType = .custom
        selection.borderWidth = 0
        selection.fillColor = .labelColor
        content.addSubview(selection)
        railToggle.isBordered = false
        railToggle.font = .systemFont(ofSize: 11)
        railToggle.alignment = .left
        readingState.alignment = .right
        readingState.lineBreakMode = .byTruncatingTail
        readingState.textColor = .secondaryLabelColor
        readingState.font = .systemFont(ofSize: 10)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        railToggle.translatesAutoresizingMaskIntoConstraints = false
        readingState.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)
        content.addSubview(railToggle)
        content.addSubview(readingState)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 81),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -53),
            railToggle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            railToggle.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -15),
            railToggle.widthAnchor.constraint(equalToConstant: 115),
            railToggle.heightAnchor.constraint(equalToConstant: 26),
            readingState.leadingAnchor.constraint(equalTo: railToggle.trailingAnchor, constant: 8),
            readingState.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            readingState.centerYAnchor.constraint(equalTo: railToggle.centerYAnchor)
        ])
        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.popover.isShown else { return }
                self.applyAppearance(self.appearance, system: NSApp.effectiveAppearance)
            }
        }
        updateTabs()
        readingState.stringValue = L("common.pending")
        updateDocument(offset: 0)
    }

    private func select(_ page: PenQuotaView.Page) {
        guard page != self.page else { return }
        self.page = page
        updateTabs()
        updateDocument(offset: 0)
        usageVisibilityChanged()
    }

    /// External navigation uses the same selection and visibility transition
    /// as the native tab button; it never changes the trend opt-in state.
    func selectUsage() { select(.usage) }

    /// The host supplies admitted snapshots independently of quota refreshes.
    /// The current chart stays mounted and keeps its presentation state.
    func applyUsageHistory(_ snapshot: UsageHistorySnapshot?) {
        usageHistory.update(snapshot: snapshot)
    }

    func prepareUsageTrend(_ trend: UsageTrendController) {
        // Attach once to share a single decoder even when cancellation of a
        // running request is cooperative. Reloads replace only snapshots.
        guard usageTrend == nil else { return }
        usageTrend = trend
        mountedConsent = trend.enabled
        trend.didChange = { [weak self, weak trend] in
            guard let self, let trend else { return }
            self.applyUsageHistory(trend.snapshot())
            if self.mountedConsent != trend.enabled {
                self.mountedConsent = trend.enabled
                if self.page == .usage { self.updateDocument(offset: self.scroll.contentView.bounds.minY) }
            }
        }
        applyUsageHistory(trend.snapshot())
        if page == .usage { updateDocument(offset: scroll.contentView.bounds.minY) }
        usageVisibilityChanged()
    }

    func usageVisibilityChanged(closing: Bool = false) {
        usageTrend?.setVisible(!closing && page == .usage && popover.isShown)
    }

    func requestUsageTrend() { usageTrend?.request() }

    private func updateTabs() {
        guard let index = PenQuotaView.Page.allCases.firstIndex(of: page) else { return }
        selection.frame = NSRect(x: 21 + CGFloat(index) * 72, y: 77, width: 25, height: 2)
        for (i, button) in tabButtons.enumerated() {
            button.font = .systemFont(ofSize: 13, weight: i == index ? .semibold : .regular)
            button.setAccessibilityValue(i == index ? L("popover.selected") : "")
            button.contentTintColor = i == index ? .labelColor : .secondaryLabelColor
        }
    }

    /// Resolve the system appearance explicitly: the standalone popover
    /// chrome has its own appearance rather than inheriting from a window.
    func applyAppearance(_ appearance: QuotaAppearance, system: NSAppearance) {
        self.appearance = appearance
        popover.appearance = appearance.override ?? system
    }

    func update(snapshot: Snapshot?, style: VisualizationStyle, refreshing: Bool,
                cadence: String, railEnabled: Bool, appearance: QuotaAppearance,
                maximumHeight: CGFloat, installed: Set<QuotaSetupWindow.DesktopProvider> = []) {
        let offset = scroll.contentView.bounds.minY
        savedSnapshot = snapshot
        savedStyle = style
        installedDesktopProviders = installed
        applyAppearance(appearance, system: NSApplication.shared.effectiveAppearance)
        let railTitle = railEnabled ? L("rail.hide") : L("rail.show")
        railToggle.title = railTitle
        railToggle.setAccessibilityLabel(railTitle)
        railToggle.toolTip = railTitle
        readingState.stringValue = refreshing ? L("common.refreshing") : (snapshot == nil ? L("common.pending") : "")
        readingState.toolTip = cadence
        let extra = page == .quotas ? PenQuotaView.additionalQuotaHeight(snapshot) : 0
        let height = min(PenQuotaView.contentHeight + extra + 134, max(155, maximumHeight))
        let size = NSSize(width: Self.width, height: height)
        popover.contentViewController?.preferredContentSize = size
        if !popover.isShown { content.frame.size = size }
        if popover.contentSize != size { popover.contentSize = size }
        content.layoutSubtreeIfNeeded()
        updateDocument(offset: offset)
    }

    /// Settings calls this after saving. Usage and Billing do not change.
    func rebuildProviderOrder() {
        guard page == .quotas else { return }
        updateDocument(offset: scroll.contentView.bounds.minY)
    }

    private func updateDocument(offset: CGFloat) {
        let dashboard: NSView
        let providers = page == .quotas ? QuotaProviderOrder.load(from: orderDefaults).providers : []
        let kimiMetric = orderDefaults.string(forKey: KimiCodeQuota.railMetricKey)
        if let featured = providers.first, providers != QuotaProvider.allCases {
            dashboard = RankedQuotaView(featured: featured, compact: providers.dropFirst(),
                                        snapshot: savedSnapshot, style: savedStyle, installed: installedDesktopProviders,
                                        kimiMetric: kimiMetric)
        } else {
            // Keep the original Pen artboard for the default ranking and other tabs.
            dashboard = PenQuotaView(snapshot: savedSnapshot, page: page, style: savedStyle,
                                     installed: installedDesktopProviders, kimiMetric: kimiMetric,
                                     usageHistory: page == .usage ? usageHistory : nil, usageTrend: usageTrend)
        }
        scroll.documentView = dashboard
        let maxOffset = max(0, dashboard.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(offset, maxOffset)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Test the actual document selection and accessibility reading order with
    /// isolated defaults and synthetic data, without showing the popover.
    static func providerOrderSelfTest(defaults: UserDefaults) -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if !condition { failures.append(name) }
        }
        let surface = QuotaPopover(refresh: {}, settings: {}, toggleRail: {}, orderDefaults: defaults)
        func document() -> NSView? { surface.scroll.documentView }
        func summary() -> [String] {
            (document()?.accessibilityLabel() ?? "").components(separatedBy: "，")
        }
        func update(_ snapshot: Snapshot? = nil) {
            surface.update(snapshot: snapshot, style: .rings, refreshing: false, cadence: "",
                           railEnabled: false, appearance: .light, maximumHeight: 600, installed: [.kimi])
        }
        update()
        check(document() is PenQuotaView, "default quota artboard")
        let titles = Set(QuotaProvider.allCases.map(\.title))
        check(surface.tabButtons.allSatisfy { $0.fittingSize.width <= $0.frame.width },
              "localized tab titles fit their fixed frames")
        for featured in QuotaProvider.allCases {
            // Reverse the remaining rows to distinguish preference order from
            // a renderer that only swaps the featured slot.
            let order = [featured] + QuotaProvider.allCases.reversed().filter { $0 != featured }
            defaults.set(order.map(\.rawValue), forKey: QuotaProviderOrder.preferenceKey)
            surface.rebuildProviderOrder()
            update()
            check(summary().filter(titles.contains) == order.map(\.title), "nil-snapshot ranking: \(featured.title)")
            let status = summary().dropFirst(2).first
            let expected = featured == .kimi ? L("setup.installed") : featured == .kimiCode ? L("common.disconnected") :
                (featured == .claude || featured == .codex ? L("common.notRead") : L("common.notDetected"))
            check(status == expected && !summary().contains { $0.hasSuffix("%") },
                  "nil-snapshot availability: \(featured.title)")
        }
        defaults.set(["codex"], forKey: QuotaProviderOrder.preferenceKey)
        update(Snapshot(updatedAt: Date(), cards: [
            QuotaCard(provider: "Codex 网页额度", headline: "", details: [], status: .ok,
                      remainingUSD: nil, statusBarHint: "0%", progress: [
                        QuotaProgress(label: CodexStatusMetric.weekly.label, percent: 0, valueText: "0%", detail: nil)
                      ])
        ]))
        check(summary().prefix(5) == [L("common.quota"), "Codex", L("common.subscription"), L("common.weekly"), "0%"], "zero is a real featured value")
        update(Snapshot(updatedAt: Date(), cards: [
            QuotaCard(provider: QuotaRailProvider.codex.key, headline: "", details: [], status: .ok,
                      remainingUSD: nil, statusBarHint: nil, quotaSourceLabel: LocalQuota.codexLabel, codexCreditsBalance: 14779)
        ]))
        check(summary().prefix(5) == [L("common.quota"), "Codex", L("source.codex"), L("common.weekly"), L("common.notRead")] &&
              summary().contains { $0 == L("popover.creditsValue", "14,779 Credits") },
              "credit-only card keeps its source and labels only weekly as unread")
        for page in [PenQuotaView.Page.usage, .billing] {
            surface.select(page)
            let existing = document()
            surface.rebuildProviderOrder()
            check(existing is PenQuotaView && existing === document(), "ranking does not rebuild \(page.rawValue)")
        }
        QuotaProviderOrder.reset(in: defaults)
        surface.select(.quotas)
        check(document() is PenQuotaView, "reset restores the original quota artboard")
        func historyView() -> UsageHistoryView? {
            document()?.subviews.compactMap { $0 as? UsageHistoryView }.first
        }
        check(historyView() == nil, "history is not installed in the quota tab")
        surface.selectUsage()
        let firstHistory = historyView()
        check(firstHistory != nil, "usage tab mounts native history above the local summaries")
        check(surface.usageHistory.presentation.selected == nil, "an empty reader does not invent zero usage")
        let calendar = Calendar(identifier: .gregorian)
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_796_180_000))
        let provider = UsageHistorySnapshot.Provider(id: "claude", label: "Claude Code", enabled: true)
        let fixture = UsageHistorySnapshot(calendar: calendar, providers: [provider], days: [
            .init(date: day, providers: ["claude": .init(coverage: .partial, staleSince: nil,
                                                        parts: [.init(model: "fixture-model", tokens: 123)])])
        ])
        surface.applyUsageHistory(fixture)
        let wanted = UsageHistorySnapshot.Series(providerID: "claude", model: "fixture-model")
        surface.usageHistory.change { $0.style = .heatmap; $0.range = .month; $0.providerID = "claude"; $0.model = wanted }
        update()
        check(firstHistory != nil && historyView() === firstHistory, "quota refresh retains the native history view")
        check(surface.usageHistory.selection.style == .heatmap && surface.usageHistory.selection.range == .month &&
              surface.usageHistory.presentation.selected?.total == 123 &&
              surface.usageHistory.presentation.selected?.status == .partial,
              "quota refresh leaves admitted counts, coverage and chart selection intact")
        surface.select(.billing)
        check(historyView() == nil, "billing does not mount history")
        surface.select(.usage)
        check(firstHistory != nil && historyView() === firstHistory, "tab round trip retains the native history view")
        surface.applyUsageHistory(nil)
        check(surface.usageHistory.presentation.selected == nil, "cleared history removes old measurements in the mounted view")
        check(surface.usageHistory.selection.model == wanted, "intermediate unknown snapshot keeps the model filter")
        surface.applyUsageHistory(fixture)
        check(surface.usageHistory.selection.model == wanted, "replacement snapshot restores the retained model filter")
        // 三个来源的偏好键都先清空，确保每次自测都从“全部未勾选”起步。
        for source in UsageTrendSource.allCases { defaults.removeObject(forKey: source.preferenceKey) }
        // 与 App 入口相同的准入组合：Claude + Codex rollout + Antigravity transcript。
        let previewSources = UsageTrendReaderAdapter.standard(admitCodexRolloutV171Response: true,
                                                              admitAntigravityTranscriptV1: true).supported
        let trend = UsageTrendController(defaults: defaults, supported: previewSources) { _, _, _, _ in nil }
        surface.prepareUsageTrend(trend)
        let replacement = UsageTrendController(defaults: defaults, supported: [.codex]) { _, _, _, _ in nil }
        surface.prepareUsageTrend(replacement)
        func consent(_ title: String) -> NSButton? {
            document()?.subviews.compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        check(previewSources == Set(UsageTrendSource.allCases), "app admission set covers Claude Code, Codex and Antigravity")
        check(consent("Claude Code")?.state == .off && consent("Codex")?.state == .off &&
              consent("Antigravity")?.state == .off && trend.snapshot() == nil,
              "all three admitted sources have separate unchecked native controls")
        consent("Antigravity")?.performClick(nil)
        check(trend.enabled == [.antigravity] && defaults.bool(forKey: UsageTrendSource.antigravity.preferenceKey) &&
              !defaults.bool(forKey: UsageTrendSource.claude.preferenceKey) &&
              !defaults.bool(forKey: UsageTrendSource.codex.preferenceKey) && trend.snapshot() == nil,
              "native Antigravity opt-in is independent and fabricates no data")
        consent("Antigravity")?.performClick(nil)
        check(trend.enabled.isEmpty && !defaults.bool(forKey: UsageTrendSource.antigravity.preferenceKey),
              "native Antigravity opt-out revokes just that source")
        consent("Codex")?.performClick(nil)
        check(trend.enabled == [.codex] && defaults.bool(forKey: UsageTrendSource.codex.preferenceKey) &&
              !defaults.bool(forKey: UsageTrendSource.claude.preferenceKey) && trend.snapshot() == nil,
              "native Codex opt-in is independent and fabricates no data")
        consent("Codex")?.performClick(nil)
        check(trend.enabled.isEmpty && !defaults.bool(forKey: UsageTrendSource.codex.preferenceKey),
              "native Codex opt-out revokes just that source")
        consent("Claude Code")?.performClick(nil)
        check(trend.enabled == [.claude] && defaults.bool(forKey: UsageTrendSource.claude.preferenceKey) &&
              surface.usageHistory.presentation.selected?.total == nil, "explicit opt-in alone never fabricates a reading")
        consent("Claude Code")?.performClick(nil)
        check(trend.enabled.isEmpty && trend.snapshot() == nil && !defaults.bool(forKey: UsageTrendSource.claude.preferenceKey),
              "switching off clears the mounted trend")
        return failures
    }
}

extension QuotaPopover {
    /// Kimi Code and DSH wallet presentation in both the default artboard and
    /// a custom ranking, from synthetic cards only. Returns failures.
    static func kimiDSHSurfaceSelfTest(defaults: UserDefaults) -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }
        let surface = QuotaPopover(refresh: {}, settings: {}, toggleRail: {}, orderDefaults: defaults)
        func summary() -> [String] { (surface.scroll.documentView?.accessibilityLabel() ?? "").components(separatedBy: "，") }
        func update(_ cards: [QuotaCard]) {
            surface.update(snapshot: cards.isEmpty ? nil : Snapshot(updatedAt: Date(), cards: cards), style: .bars,
                           refreshing: false, cadence: "", railEnabled: false, appearance: .light, maximumHeight: 900)
        }
        let kimi = QuotaCard(provider: KimiCodeQuota.cardKey, headline: "读取于 12:00", details: [], status: .ok,
                             remainingUSD: nil, statusBarHint: nil, progress: [
                                QuotaProgress(label: "5 小时", percent: 70, valueText: "70%", detail: nil),
                                QuotaProgress(label: "本月 Code", percent: 0, valueText: "0%", detail: "重置 测试")
                             ], quotaSourceLabel: KimiCodeQuota.sourceLabel)
        let kimiFailure = KimiCodeQuota.card(reading: nil, failure: .authorization)!
        let receipt = DSHWalletReceipt(status: .ready, observedAt: Date(), recharge: [
            DSHWalletBucket(currency: .CNY, balance: Decimal(string: "12.34")!), DSHWalletBucket(currency: .USD, balance: 0)
        ], bonus: [DSHWalletBucket(currency: .CNY, balance: 1)])
        let wallet = DSHWalletQuota.card(receipt)

        QuotaProviderOrder.reset(in: defaults)
        update([])
        check(surface.scroll.documentView is PenQuotaView, "default artboard without readings")
        check(summary().suffix(3) == ["Kimi Code", L("popover.officialRolling"), L("common.disconnected")], "default artboard: Kimi Code not connected")
        check(!summary().contains("Kimi Work \(L("common.disconnected"))"), "Kimi Code is never labelled Kimi Work")
        update([kimi, wallet])
        let pen = summary()
        check(pen.suffix(3) == ["Kimi Code", "\(L("metric.fiveNumeric")) · \(L("source.kimi"))", "70%"], "default artboard: Kimi Code reading")
        check(pen.contains(L("wallet.recharge", "¥12.34")) && pen.contains(L("wallet.recharge", "US$0")) && pen.contains(L("wallet.bonus", "¥1")),
              "default artboard: exact separate wallets")
        check(pen.contains(L("common.experimental")) && !pen.contains { $0.contains("¥") && $0.hasSuffix("%") }, "wallet is experimental, no percentage")
        // Bonus-only wallet in the default artboard, without reordering.
        let bonusOnly = DSHWalletQuota.card(DSHWalletReceipt(status: .ready, observedAt: Date().addingTimeInterval(-180),
                                                            recharge: [], bonus: [DSHWalletBucket(currency: .USD, balance: 2)]))
        update([bonusOnly])
        if let view = surface.scroll.documentView as? PenQuotaView,
           let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            check(view.drawnText.contains(L("wallet.noRecharge")) && view.drawnText.contains(L("wallet.bonus", "US$2")),
                  "default artboard draws a bonus-only wallet exactly")
            check(view.drawnText.contains { $0.contains(L("wallet.historical")) && $0.contains(L("wallet.age", "3")) },
                  "default artboard shows source and age")
            check(!view.drawnText.contains { $0.contains("US$") && $0.contains("%") }, "no wallet denominator")
        } else {
            check(false, "default artboard renders offscreen")
        }
        check(summary().contains(L("wallet.bonus", "US$2")), "bonus-only wallet is accessible")
        update([wallet])
        if let view = surface.scroll.documentView as? PenQuotaView,
           let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            check(view.drawnText.contains("¥12.34 · US$0") && view.drawnText.contains(L("wallet.bonus", "¥1")),
                  "default artboard draws recharge and bonus together")
        }
        defaults.set("本月 Code", forKey: KimiCodeQuota.railMetricKey)
        update([kimi])
        check(summary().suffix(1) == ["0%"], "default artboard follows the selected Kimi period, zero is real")
        defaults.removeObject(forKey: KimiCodeQuota.railMetricKey)
        update([kimiFailure])
        check(summary().suffix(3) == ["Kimi Code", L("common.rollingUnavailable"), L("kimiError.authorization")],
              "default artboard: failure is unavailable, not 0%")

        defaults.set(["kimiCode", "deepSeek"], forKey: QuotaProviderOrder.preferenceKey)
        update([kimi, wallet])
        let ranked = summary()
        check(!(surface.scroll.documentView is PenQuotaView), "custom ranking view")
        check(Array(ranked.prefix(3)) == [L("common.quota"), "Kimi Code", L("source.kimi")] && ranked.contains(L("metric.fiveNumeric")) &&
              ranked.contains("70%"), "ranked: featured Kimi Code windows")
        check(ranked.contains("DeepSeek Harness") && ranked.contains("¥12.34 · US$0") && ranked.contains(L("wallet.bonus", "¥1")),
              "ranked: compact exact recharge and bonus wallets")
        update([kimiFailure])
        check(Array(summary().prefix(3)) == [L("common.quota"), "Kimi Code", L("kimiError.authorization")], "ranked: Kimi failure")
        defaults.set(["deepSeek", "kimiCode"], forKey: QuotaProviderOrder.preferenceKey)
        update([wallet])
        let featured = summary()
        check(featured.contains(L("wallet.recharge", "¥12.34")) && featured.contains(L("wallet.bonus", "¥1")) && featured.contains { $0.contains(L("wallet.historical")) },
              "ranked: featured DSH wallet lines")
        check(featured.contains("Kimi Code") && featured.contains(L("common.disconnected")), "ranked: unconnected Kimi Code row")
        QuotaProviderOrder.reset(in: defaults)
        return failures
    }
}

/// A custom ranking uses the Pen dashboard footprint. Card positions come
/// exclusively from preferences; card contents come exclusively from readings
/// or desktop-app discovery, so missing data cannot move or connect a provider.
private final class RankedQuotaView: NSView {
    private struct Entry {
        let provider: QuotaProvider
        let installed: Set<QuotaSetupWindow.DesktopProvider>
        let snapshot: Snapshot?
        var kimiMetric: String?

        var web: QuotaRailProvider? {
            switch provider {
            case .claude: return .claude
            case .codex: return .codex
            default: return nil
            }
        }
        var desktop: QuotaSetupWindow.DesktopProvider? {
            switch provider {
            case .antigravity: return .antigravity
            case .kimi: return .kimi
            case .deepSeek: return .deepSeek
            default: return nil
            }
        }
        var card: QuotaCard? {
            switch provider {
            case .antigravity: return AntigravityQuota.card(in: snapshot)
            case .kimiCode: return snapshot?.cards.first { $0.provider == KimiCodeQuota.cardKey }
            case .deepSeek: return snapshot?.cards.first { $0.provider == DSHWalletQuota.cardKey }
            default: return web.flatMap { source in snapshot?.cards.first { $0.provider == source.key } }
            }
        }
        /// Kimi Code windows, the rail-selected period first.
        var kimiWindows: [QuotaProgress] {
            guard provider == .kimiCode else { return [] }
            let windows = card?.progress ?? []
            return windows.filter { $0.label == kimiMetric } + windows.filter { $0.label != kimiMetric }
        }
        var metricSlots: [(title: String, label: String)] {
            switch provider {
            case .claude: return [(L("common.currentSession"), ClaudeStatusMetric.currentSession.label),
                                  (L("common.thisWeek"), ClaudeStatusMetric.allModels.label)]
            case .codex: return [(L("common.weekly"), CodexStatusMetric.weekly.label)]
            case .kimiCode: return kimiWindows.prefix(2).map { (QuotaDisplay.metric($0.label), $0.label) }
            default: return []
            }
        }
        func metric(_ label: String) -> QuotaProgress? {
            card?.progress.first { $0.label == label }
        }
        var status: String {
            if provider == .kimiCode {
                guard let card else { return L("common.disconnected") }
                return card.progress.isEmpty ? QuotaDisplay.headline(card) : (QuotaDisplay.source(card) ?? L("source.kimi"))
            }
            if let desktop { return card.map(QuotaDisplay.headline) ?? desktop.availability(in: installed) }
            let hasCredits = provider == .codex && card?.codexCreditsBalance != nil
            guard hasCredits || metricSlots.contains(where: { metric($0.label) != nil }) else { return L("common.notRead") }
            return card.flatMap(QuotaDisplay.source) ?? (card?.note != nil ? L("common.previousValue") : L("common.subscription"))
        }
        var compactValue: String {
            if provider == .kimiCode {
                return kimiWindows.first.map { "\(Formatters.percentCompact($0.clampedPercent))%" } ?? status
            }
            if provider == .deepSeek, let card { return QuotaDisplay.walletValue(card) }
            if desktop != nil { return status }
            if card?.codexCreditsTakeover != nil, let credits = card?.codexCreditsText { return credits }
            return metricSlots.last.flatMap { metric($0.label) }.map { "\(Formatters.percentCompact($0.clampedPercent))%" }
                ?? L("common.notRead")
        }
        var subtitle: String {
            if card?.codexCreditsTakeover != nil { return L("common.exhaustedCredits") }
            switch provider {
            case .antigravity: return card == nil ? L("common.modelQuota") : L("popover.antigravityStatus", status)
            case .kimi: return L("common.sharedAllowance")
            case .deepSeek: return card == nil ? L("common.wallet") : L("dsh.badge", status)
            case .kimiCode:
                guard let window = kimiWindows.first else { return card == nil ? L("common.rollingQuota") : L("common.rollingUnavailable") }
                return "\(QuotaDisplay.metric(window.label)) · \(status)"
            default: return L("popover.weeklySource", metricSlots.last.flatMap { metric($0.label) } == nil ? L("common.notRead") : status)
            }
        }
    }

    init(featured: QuotaProvider, compact: ArraySlice<QuotaProvider>, snapshot: Snapshot?, style: VisualizationStyle,
         installed: Set<QuotaSetupWindow.DesktopProvider>, kimiMetric: String? = nil) {
        let growth = PenQuotaView.additionalQuotaHeight(snapshot)
        let creditsGrowth: CGFloat = snapshot?.codexCard?.codexSupplementalCreditsText == nil ? 0 : 20
        super.init(frame: NSRect(x: 0, y: 0, width: PenQuotaView.width, height: PenQuotaView.contentHeight + growth))
        func entry(_ provider: QuotaProvider) -> Entry {
            Entry(provider: provider, installed: installed, snapshot: snapshot, kimiMetric: kimiMetric)
        }
        let first = entry(featured)
        addIcon(first, y: 17)
        addText(featured.title, x: 43, y: 16, width: 190, size: 14, weight: .semibold)
        if first.desktop != nil {
            addText(first.subtitle, x: 20, y: 52, width: 340, size: 11, color: .secondaryLabelColor)
            if first.provider == .antigravity, let card = first.card {
                for (index, group) in QuotaDisplay.antigravitySummaries(card).enumerated() {
                    addText(group, x: 20, y: 75 + CGFloat(index) * 17, width: 340, size: 14, weight: .semibold)
                }
            } else if first.provider == .deepSeek, let card = first.card, !DSHWalletQuota.walletLines(card).isEmpty {
                // Exact per-currency amounts; recharge and bonus stay separate.
                for (index, line) in QuotaDisplay.walletLines(card).prefix(4).enumerated() {
                    addText(line, x: 20, y: 72 + CGFloat(index) * 16, width: 340, size: 13, weight: .semibold, mono: true)
                }
            } else {
                addText(first.status, x: 20, y: 71, width: 340, size: 18, weight: .medium)
            }
        } else {
            addText(first.status, x: 235, y: 19, width: 125, size: 10, color: .secondaryLabelColor, align: .right)
        }
        var summary = [L("common.quota"), featured.title, first.status]
        if first.desktop != nil { summary.append(first.subtitle) }
        if first.provider == .antigravity, let card = first.card {
            summary += card.progress.map { "\(QuotaDisplay.metric($0.label)) \(Formatters.percentCompact($0.clampedPercent))%" }
        }
        if first.provider == .deepSeek, let card = first.card { summary += QuotaDisplay.walletLines(card) }
        for (index, slot) in first.metricSlots.enumerated() {
            let x: CGFloat = 20 + CGFloat(index) * 176
            let reading = first.metric(slot.label)
            if first.card?.codexCreditsTakeover != nil, let credits = first.card?.codexCreditsText {
                addText(L("common.credits"), x: x, y: 46, width: 157, size: 10, color: .secondaryLabelColor)
                addText(credits, x: x, y: 57, width: 340, size: 18, weight: .semibold, mono: true)
                addText(L("common.exhausted"), x: x, y: 107, width: 157, size: 10, color: .secondaryLabelColor)
                summary += [L("common.exhausted"), L("common.credits"), credits]
                continue
            }
            let value = reading.map { "\(Formatters.percentCompact($0.clampedPercent))%" }
            addText(slot.title, x: x, y: 46, width: 157, size: 10, color: .secondaryLabelColor)
            addText(value ?? "—", x: x, y: 57, width: 115, size: 26, weight: .semibold, mono: true)
            if let reading {
                let track = QuotaRailTrack(frame: style == .rings
                    ? NSRect(x: x + 126, y: 55, width: 24, height: 24)
                    : NSRect(x: x, y: 94, width: 157, height: 4))
                track.style = style
                track.ringWeight = .thin
                track.fraction = reading.clampedPercent / 100
                track.accent = first.web?.accent ?? (first.provider == .kimiCode ? QuotaRailProvider.kimiCode.accent : .labelColor)
                addSubview(track)
            }
            addText(reading.flatMap { QuotaDisplay.detail($0) } ?? (reading == nil ? L("common.notRead") : ""), x: x, y: 107, width: 157,
                    size: 10, color: .secondaryLabelColor)
            summary += [slot.title, value ?? L("common.notRead")]
        }
        func addCredits(_ value: String, at y: CGFloat) {
            addText(L("common.credits"), x: 44, y: y, width: 100, size: 10, color: .secondaryLabelColor)
            addText(value, x: 151, y: y, width: 209, size: 11, weight: .medium, align: .right, mono: true)
        }
        if let credits = first.card?.codexSupplementalCreditsText {
            addCredits(credits, at: 128)
            summary.append(L("popover.creditsValue", credits))
        }
        var offset = featured == .antigravity ? growth - creditsGrowth : (featured == .codex ? creditsGrowth : 0)
        let separator = NSBox(frame: NSRect(x: 20, y: 135 + offset, width: 340, height: 1))
        separator.boxType = .separator
        addSubview(separator)
        for (index, provider) in compact.enumerated() {
            let item = entry(provider)
            let y = CGFloat(151 + index * 45) + offset
            addIcon(item, y: y + 2)
            addText(provider.title, x: 44, y: y, width: 192, size: 13, weight: .semibold)
            let bonus = provider == .deepSeek ? QuotaDisplay.walletBonus(item.card) : nil
            addText(item.subtitle, x: 44, y: y + 16, width: bonus == nil ? 192 : 150, size: 10, color: .secondaryLabelColor)
            if let bonus {
                addText(bonus, x: 198, y: y + 19, width: 162, size: 10, weight: .medium, align: .right, mono: true)
                summary.append(bonus)
            }
            let value = item.compactValue
            if provider == .antigravity, let card = item.card {
                for (row, group) in QuotaDisplay.antigravitySummaries(card).enumerated() {
                    addText(group, x: 201, y: y + CGFloat(row) * 16, width: 159, size: 10,
                            weight: .medium, align: .right, mono: true)
                }
                offset += growth - creditsGrowth
                summary += card.progress.map { "\(QuotaDisplay.metric($0.label)) \(Formatters.percentCompact($0.clampedPercent))%" }
            } else {
                let promoted = item.card?.codexCreditsTakeover != nil
                let numeric = promoted || value.hasSuffix("%")
                addText(value, x: promoted ? 144 : 247, y: y + 3, width: promoted ? 216 : 113, size: 13,
                        weight: .semibold, color: numeric ? (item.web?.accent ?? (provider == .kimiCode
                            ? QuotaRailProvider.kimiCode.accent : .labelColor))
                            : (provider == .deepSeek && item.card != nil ? .labelColor : .secondaryLabelColor),
                        align: .right, mono: numeric)
            }
            summary += [provider.title, item.subtitle, value]
            if let credits = item.card?.codexSupplementalCreditsText {
                addCredits(credits, at: y + 32)
                summary.append(L("popover.creditsValue", credits))
                offset += creditsGrowth
            }
        }
        setAccessibilityElement(true)
        setAccessibilityLabel(summary.joined(separator: "，"))
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    private func addIcon(_ entry: Entry, y: CGFloat) {
        let icon = NSImageView(frame: NSRect(x: 20, y: y, width: 16, height: 16))
        if let web = entry.web {
            web.configureIcon(icon)
        } else if entry.provider == .kimiCode {
            QuotaRailProvider.kimiCode.configureIcon(icon)
        } else if let desktop = entry.desktop {
            let symbol: String
            switch desktop {
            case .antigravity: symbol = "square.3.layers.3d"
            case .kimi: symbol = "moon"
            case .deepSeek: symbol = "wallet.bifold"
            }
            let image = entry.installed.contains(desktop) ? ProviderAppIcon.installed(desktop.bundleID) : nil
            icon.image = image ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            if image == nil { icon.contentTintColor = .secondaryLabelColor }
        }
        icon.setAccessibilityElement(false)
        addSubview(icon)
    }

    private func addText(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat, size: CGFloat,
                         weight: NSFont.Weight = .regular, color: NSColor = .labelColor,
                         align: NSTextAlignment = .left, mono: Bool = false) {
        let label = NSTextField(labelWithString: text)
        label.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        label.frame = NSRect(x: x, y: y, width: width, height: size + 6)
        label.textColor = color
        label.alignment = align
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        addSubview(label)
    }
}

/// Presentation and landing geometry. The versioned record excludes size
/// and style so a restored rail can be laid out on a different display.
struct QuotaRailPlacement {
    enum Edge: String, CaseIterable {
        case top, bottom, left, right

        var horizontal: Bool { self == .top || self == .bottom }

        var inward: NSRectEdge {
            switch self {
            case .top: return .minY
            case .bottom: return .maxY
            case .left: return .maxX
            case .right: return .minX
            }
        }

        var title: String {
            switch self {
            case .top: return L("rail.top")
            case .bottom: return L("rail.bottom")
            case .left: return L("rail.left")
            case .right: return L("rail.right")
            }
        }
    }

    var edge: Edge = .right
    var fraction: CGFloat = 0.5
    var style: VisualizationStyle = .bars
    var textSize: QuotaRailTextSize = .standard
    var providerCount = 2
    var freeOrigin: CGPoint? = nil
    enum FreeOrientation: String, CaseIterable {
        case horizontal, vertical
        var title: String { self == .horizontal ? L("rail.horizontal") : L("rail.vertical") }
        var inferredValue: String { "last:" + rawValue }

        static func restored(_ raw: String?) -> Self {
            guard let raw else { return .horizontal }
            if let explicit = Self(rawValue: raw) { return explicit }
            return Self.allCases.first { $0.inferredValue == raw } ?? .horizontal
        }
    }
    var freeOrientation: FreeOrientation = .horizontal
    var horizontal: Bool { freeOrigin == nil ? edge.horizontal : freeOrientation == .horizontal }

    mutating func apply(_ stored: RailPlacement) {
        switch stored {
        case let .docked(dock):
            edge = Edge(rawValue: dock.edge.rawValue) ?? .right
            fraction = CGFloat(dock.fraction)
            freeOrigin = nil
        case let .free(x, y):
            edge = .top // Free orientation is separate from the dock edge.
            freeOrigin = CGPoint(x: x, y: y)
        }
    }

    var recordPlacement: RailPlacement? {
        if let freeOrigin { return .free(x: Double(freeOrigin.x), y: Double(freeOrigin.y)) }
        return LegacyDock(edgeKey: edge.rawValue, fraction: Double(fraction)).map(RailPlacement.docked)
    }

    var size: NSSize {
        let extra = CGFloat(textSize.rawValue - 11)
        let additional = CGFloat(max(1, providerCount) - 2)
        switch (horizontal, style) {
        case (true, .bars), (true, .segments), (true, .ruler): return NSSize(width: 250 + extra * 10 + additional * (115 + extra * 5), height: 52)
        case (false, .bars), (false, .segments), (false, .ruler): return NSSize(width: 56 + extra * 4, height: 216 + additional * 100)
        case (true, .rings): return NSSize(width: 200 + extra * 10 + additional * (90 + extra * 5), height: 52)
        case (false, .rings): return NSSize(width: 58 + extra * 4, height: 160 + additional * 72)
        }
    }

    /// Compatibility for the existing dock-layout self-test; live drags
    /// select eligible finite edge segments before calculating the landing.
    static func snapped(_ panel: NSRect, near pointer: NSPoint, in visible: NSRect,
                        style: VisualizationStyle = .bars, textSize: QuotaRailTextSize = .standard, providerCount: Int = 2) -> Self {
        let distances: [(Edge, CGFloat)] = [
            (.top, abs(pointer.y - visible.maxY)), (.bottom, abs(pointer.y - visible.minY)),
            (.left, abs(pointer.x - visible.minX)), (.right, abs(pointer.x - visible.maxX))
        ]
        guard let edge = distances.min(by: { $0.1 < $1.1 })?.0 else { return Self() }
        return Self(style: style, textSize: textSize, providerCount: providerCount)
            .landing(around: panel, edge: edge, in: visible)
    }

    /// Invert the frame's clamped travel so layout and persistence share the
    /// same margins, including narrow screens with zero available travel.
    func landing(around panel: NSRect, edge: Edge?, in visible: NSRect) -> Self {
        var result = Self(edge: edge ?? .top, fraction: 0, style: style,
                          textSize: textSize, providerCount: providerCount, freeOrientation: freeOrientation)
        if edge == nil { result.freeOrigin = .zero }
        let minimum = result.frame(in: visible)
        result.fraction = 1
        if edge == nil { result.freeOrigin = CGPoint(x: 1, y: 1) }
        let maximum = result.frame(in: visible)
        func fraction(_ position: CGFloat, _ start: CGFloat, _ end: CGFloat) -> CGFloat {
            guard end > start else { return 0.5 }
            return min(1, max(0, (position - start) / (end - start)))
        }
        let x = fraction(panel.midX, minimum.midX, maximum.midX)
        let y = fraction(panel.midY, minimum.midY, maximum.midY)
        if let edge { result.fraction = edge.horizontal ? x : y }
        else { result.freeOrigin = CGPoint(x: x, y: y) }
        return result
    }

    func frame(in visible: NSRect) -> NSRect {
        let margin: CGFloat = 8
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let xInset = min(margin, (visible.width - width) / 2)
        let yInset = min(margin, (visible.height - height) / 2)
        if let freeOrigin {
            return NSRect(x: visible.minX + xInset + (visible.width - width - 2 * xInset) * freeOrigin.x,
                          y: visible.minY + yInset + (visible.height - height - 2 * yInset) * freeOrigin.y,
                          width: width, height: height)
        }
        let relative = min(1, max(0, fraction))
        let x = edge.horizontal
            ? visible.minX + xInset + (visible.width - width - 2 * xInset) * relative
            : (edge == .right ? visible.maxX - width - xInset : visible.minX + xInset)
        let y = edge.horizontal
            ? (edge == .top ? visible.maxY - height - yInset : visible.minY + yInset)
            : visible.minY + yInset + (visible.height - height - 2 * yInset) * relative
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

/// Let AppKit mask the behind-window material itself. Layer clipping only
/// clips the view's own drawing; it is not the backdrop compositor mask.
enum QuotaRailMask {
    static let radius: CGFloat = 14
    static let image: NSImage = {
        let mask = NSImage(size: NSSize(width: 33, height: 33), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: 15, left: 15, bottom: 15, right: 15)
        mask.resizingMode = .stretch
        return mask
    }()
}

/// A light tint steadies foreground contrast without hiding the blurred
/// material below. The parent clips both to the same rounded mask.
final class QuotaRailTint: NSView {
    static func color(isDark: Bool) -> NSColor {
        isDark ? NSColor(srgbRed: 0.09, green: 0.11, blue: 0.12, alpha: 0.30)
            : NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 0.26)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        Self.color(isDark: dark).setFill()
        dirtyRect.fill()
    }
}

/// The orientation and fraction are independent of presentation. This lets
/// the horizontal dashboard and four-edge rail use the same meter math.
enum LinearQuotaMeter {
    static func portion(of rect: NSRect, fraction: CGFloat, vertical: Bool) -> NSRect {
        let value = fraction.isFinite ? min(1, max(0, fraction)) : 0
        return NSRect(x: rect.minX, y: rect.minY,
                      width: vertical ? rect.width : rect.width * value,
                      height: vertical ? rect.height * value : rect.height)
    }

    static func draw(in rect: NSRect, fraction: Double?, vertical: Bool, style: VisualizationStyle, color: NSColor) {
        guard rect.width > 0, rect.height > 0 else { return }
        let accent = fraction.map { CGFloat(min(1, max(0, $0))) }
        let length = vertical ? rect.height : rect.width
        func fill(_ box: NSRect, with color: NSColor) {
            guard box.width > 0, box.height > 0 else { return }
            color.setFill()
            let radius = min(box.width, box.height) / 2
            NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius).fill()
        }
        if style == .segments || style == .ruler {
            let count = 8
            let segmentStep = length / CGFloat(count)
            let tick = style == .ruler ? min(1.5, segmentStep) : max(0.5, segmentStep - 2)
            let step = style == .ruler ? (length - tick) / CGFloat(count - 1) : segmentStep
            for index in 0..<count {
                let offset = CGFloat(index) * step
                let cell = vertical
                    ? NSRect(x: rect.minX, y: rect.minY + offset, width: rect.width, height: tick)
                    : NSRect(x: rect.minX + offset, y: rect.minY, width: tick, height: rect.height)
                fill(cell, with: .separatorColor)
                if style == .segments, let accent {
                    let cellFraction = (accent * length - offset) / tick
                    fill(portion(of: cell, fraction: cellFraction, vertical: vertical), with: color)
                }
            }
            if style == .ruler, let accent {
                let tip = min(3, length)
                let offset = accent * (length - tip)
                let marker = vertical
                    ? NSRect(x: rect.minX, y: rect.minY + offset, width: rect.width, height: tip)
                    : NSRect(x: rect.minX + offset, y: rect.minY, width: tip, height: rect.height)
                fill(marker, with: color)
            }
        } else {
            fill(rect, with: .separatorColor)
            if let accent { fill(portion(of: rect, fraction: accent, vertical: vertical), with: color) }
        }
    }
}

/// The S3 Pixel Scan mark uses the design's top-left coordinates on an
/// 18-point template so macOS can tint it for the current menu bar.
enum QuotaMenuGlyph {
    static func make() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            func stroke(_ points: [NSPoint], width: CGFloat) {
                guard let start = points.first else { return }
                let path = NSBezierPath()
                path.lineWidth = width
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.move(to: start)
                for point in points.dropFirst() { path.line(to: point) }
                path.stroke()
            }
            NSColor.black.setStroke()
            stroke([.init(x: 10.05, y: 2.15), .init(x: 13.1, y: 2.15),
                    .init(x: 15.85, y: 4.9), .init(x: 15.85, y: 12.65),
                    .init(x: 12.65, y: 15.85), .init(x: 5, y: 15.85),
                    .init(x: 2.2, y: 13.05), .init(x: 2.2, y: 11.45)], width: 1.85)
            NSColor.black.setFill()
            for x in [1.9, 6.1] {
                NSBezierPath(roundedRect: NSRect(x: x, y: 3.5, width: 2.75, height: 2.75),
                             xRadius: 0.3, yRadius: 0.3).fill()
            }
            stroke([.init(x: 5.85, y: 11.6), .init(x: 7.75, y: 11.6),
                    .init(x: 9.35, y: 9.2), .init(x: 11, y: 10.55),
                    .init(x: 12.7, y: 8.5)], width: 1.65)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = appName
        return image
    }
}

/// The accessory app may never become active, so resign-active alone does not
/// cover clicks in another app. Observe only mouse-down and only while shown.
/// The original click is always delivered to its intended window.
final class QuotaPopoverDismissal {
    private weak var popover: NSPopover?
    private weak var anchor: NSView?
    private var anchorRect: NSRect?
    private var local: Any?
    private var global: Any?
    var isMonitoring: Bool { local != nil || global != nil }
    fileprivate var monitorsBothRoutes: Bool { local != nil && global != nil }

    func start(popover: NSPopover, anchor: NSView, anchorRect: NSRect? = nil) {
        stop()
        guard popover.isShown else { return }
        self.popover = popover
        self.anchor = anchor
        self.anchorRect = anchorRect
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        local = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            self?.handleLocalClick(event)
            return event
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] event in
            guard let self else { return }
            let screenPoint = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
            guard !self.isOnAnchor(screenPoint: screenPoint) else { return }
            self.dismiss()
        }
    }

    func stop() {
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        local = nil
        global = nil
        popover = nil
        anchor = nil
        anchorRect = nil
    }

    deinit { stop() }

    fileprivate func handleLocalClick(_ event: NSEvent) {
        if let eventWindow = event.window {
            if eventWindow === popover?.contentViewController?.view.window { return }
            if let anchor, eventWindow === anchor.window,
               (anchorRect ?? anchor.bounds).contains(anchor.convert(event.locationInWindow, from: nil)) {
                // The anchor's ordinary mouse-up action owns the toggle.
                return
            }
        } else if isOnAnchor(screenPoint: event.locationInWindow) {
            return
        }
        dismiss()
    }

    private func isOnAnchor(screenPoint: NSPoint) -> Bool {
        guard let anchor, let window = anchor.window else { return false }
        return window.convertToScreen(anchor.convert(anchorRect ?? anchor.bounds, to: nil)).contains(screenPoint)
    }

    private func dismiss() {
        let shown = popover
        stop()
        // An outside click should immediately hand off to the underlying
        // window, not leave a closing popover absorbing the next click.
        shown?.animates = false
        shown?.close()
    }
}

/// Preserve the currently selected metrics and label continuity readings.
/// Missing cards and missing metrics are never synthesized as zero.
struct QuotaRailReadings {
    struct Value: Equatable {
        let text: String
        let isPrevious: Bool
        var rawFraction: Double? = nil
        /// Full non-percentage balance for the tooltip and VoiceOver.
        var exactCredits: String? = nil

        var fraction: Double? {
            if let rawFraction { return rawFraction }
            guard text.hasSuffix("%"), let number = Double(text.dropLast()), number.isFinite,
                  (0...100).contains(number) else { return nil }
            return number / 100
        }
    }

    let claude: Value?
    let codex: Value?

    init(snapshot: Snapshot, claude: ClaudeStatusMetric, codex: CodexStatusMetric) {
        func value(_ hint: String?, provider: String) -> Value? {
            guard let hint, let card = snapshot.cards.first(where: { $0.provider == provider }) else { return nil }
            return Value(text: hint, isPrevious: card.reusedAt != nil)
        }
        self.claude = value(snapshot.claudeHint(metric: claude), provider: "Claude 网页额度")
        if let card = snapshot.codexCard, let compact = card.codexCompactCreditsText {
            self.codex = Value(text: compact, isPrevious: card.reusedAt != nil, exactCredits: card.codexCreditsText)
        } else {
            self.codex = value(snapshot.codexHint(metric: codex), provider: QuotaRailProvider.codex.key)
        }
    }
}

/// Tiny non-animated progress mark. It is decorative; the adjacent value
/// exposes the same information as accessible text.
final class QuotaRailTrack: NSView {
    var fraction: Double? { didSet { if oldValue != fraction { needsDisplay = true } } }
    var style: VisualizationStyle = .bars { didSet { if oldValue != style { needsDisplay = true } } }
    var vertical = false { didSet { if oldValue != vertical { needsDisplay = true } } }
    var ring: Bool { style == .rings }
    var ringWeight: QuotaRailRingWeight = .standard { didSet { if oldValue != ringWeight { needsDisplay = true } } }
    var accent: NSColor = .systemTeal { didSet { if oldValue != accent { needsDisplay = true } } }
    /// Color encodes the remaining quota, not where the reading came from.
    var progressColor: NSColor { (fraction ?? 1) <= 0.15 ? .systemRed : accent }

    override var intrinsicContentSize: NSSize { NSSize(width: 46, height: 4) }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = progressColor
        if ring {
            let weight = CGFloat(ringWeight.rawValue)
            let radius = max(0, min(bounds.width, bounds.height) / 2 - weight / 2 - 1.5)
            guard radius > 0 else { return }
            let ringRect = NSRect(x: bounds.midX - radius, y: bounds.midY - radius,
                                  width: radius * 2, height: radius * 2)
            let base = NSBezierPath(ovalIn: ringRect)
            base.lineWidth = weight
            if fraction == nil { base.setLineDash([2, 2], count: 2, phase: 0) }
            NSColor.separatorColor.setStroke()
            base.stroke()
            guard let fraction, fraction > 0 else { return }
            let arc = fraction == 1 ? NSBezierPath(ovalIn: ringRect) : NSBezierPath()
            if fraction < 1 {
                arc.appendArc(withCenter: NSPoint(x: bounds.midX, y: bounds.midY), radius: radius,
                              startAngle: 90, endAngle: 90 - fraction * 360, clockwise: true)
            }
            arc.lineCapStyle = .round
            // A second vector stroke gives a soft edge without a filtered
            // surface, blur buffer or per-frame renderer.
            arc.lineWidth = weight + 2
            color.withAlphaComponent(0.12).setStroke()
            arc.stroke()
            arc.lineWidth = weight
            color.setStroke()
            arc.stroke()
            return
        }
        LinearQuotaMeter.draw(in: bounds, fraction: fraction, vertical: vertical, style: style, color: color)
    }
}

/// Move from AppKit's ordinary mouse tracking rather than performDrag(with:),
/// which returns before the WindowServer-managed drag has finished.
private final class QuotaRailGrip: NSView {
    var didDrag: ((NSPoint) -> Void)?
    var didMoveDrag: ((NSPoint) -> Void)?
    var didStartDrag: (() -> Void)?
    var didClick: ((NSPoint, NSPoint) -> Void)?
    var didHover: ((NSPoint?) -> Void)?
    private var hoverArea: NSTrackingArea?
    private var startMouse: NSPoint?
    private var startPoint = NSPoint.zero
    private var startOrigin = NSPoint.zero
    private var moved = false

    func cancelDrag() {
        startMouse = nil
        moved = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited,
                                                         .mouseMoved], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) { didHover?(convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { didHover?(nil) }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        startMouse = window.convertPoint(toScreen: event.locationInWindow)
        startPoint = convert(event.locationInWindow, from: nil)
        startOrigin = window.frame.origin
        moved = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startMouse, let window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        if !moved {
            guard hypot(point.x - startMouse.x, point.y - startMouse.y) >= 5 else { return }
            didStartDrag?()
            didHover?(nil)
        }
        window.setFrameOrigin(NSPoint(x: startOrigin.x + point.x - startMouse.x,
                                     y: startOrigin.y + point.y - startMouse.y))
        moved = true
        didMoveDrag?(point)
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = startMouse else { return }
        startMouse = nil
        if moved {
            if let window {
                let point = window.convertPoint(toScreen: event.locationInWindow)
                // Release can carry a different point from the last drag sample.
                window.setFrameOrigin(NSPoint(x: startOrigin.x + point.x - start.x,
                                              y: startOrigin.y + point.y - start.y))
                didDrag?(point)
            }
        } else {
            let end = convert(event.locationInWindow, from: nil)
            if hypot(end.x - startPoint.x, end.y - startPoint.y) < 5 { didClick?(startPoint, end) }
        }
        moved = false
    }
}

private final class QuotaRailPanel: NSPanel {
    // Only smoke installs the witness, to detect even a synchronous
    // orderOut/orderFront pair that a final isVisible check would miss.
    var willOrderOut: (() -> Void)?
    override func orderOut(_ sender: Any?) {
        willOrderOut?()
        super.orderOut(sender)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The transparent child follows the rail's display/Space without moving
/// pointer tracking off the real rail. Only this panel ever borrows keys.
private final class QuotaRailDragKeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// A compact two-cell readout. Its entire face is draggable; right-click
/// offers precise placement and hide without permanent utility buttons.
final class QuotaRail: NSObject {
    /// Each known quota provider has the same native renderer; layout and hit
    /// testing only include providers with a reading in the current snapshot.
    private final class Cell {
        let name: NSTextField
        let value = NSTextField(labelWithString: "")
        let track = QuotaRailTrack()
        let icon = NSImageView()
        var views: [NSView] { [name, value, track, icon] }

        init(_ provider: QuotaRailProvider) {
            name = NSTextField(labelWithString: provider.name)
            name.lineBreakMode = .byTruncatingTail
            name.textColor = .secondaryLabelColor
            name.font = .systemFont(ofSize: 10, weight: .medium)
            track.accent = provider.accent
            provider.configureIcon(icon)
        }
    }
    let panel: NSPanel
    private let material = QuotaGlassView(material: .hudWindow)
    private let tint = QuotaRailTint()
    private let cells = Dictionary(uniqueKeysWithValues: QuotaRailProvider.allCases.map { ($0, Cell($0)) })
    private(set) var activeProviders: [QuotaRailProvider] = [.claude, .codex]
    private let defaults: UserDefaults
    private var placement: QuotaRailPlacement
    fileprivate static let placementKey = "quotaRailPlacementRecord"
    fileprivate static let freeOrientationKey = "quotaRailFreeOrientation"
    private var explicitFreeOrientation: QuotaRailPlacement.FreeOrientation?
    private var committedDisplayUUID: UUID?
    fileprivate let face = QuotaRailGrip(frame: .zero)
    private let handle = NSView()
    private let dividers = (1..<QuotaRailProvider.allCases.count).map { _ in NSView() }
    private let hover = NSView()
    private var hovered: QuotaRailProvider?
    fileprivate private(set) var hitRects: [QuotaRailProvider: NSRect] = [:]
    fileprivate private(set) var detail: QuotaRailDetail?
    private var snapshot: Snapshot?
    private var selectedMetricLabels: [QuotaRailProvider: String] = [:]
    private var appearance: QuotaAppearance = .system
    // Allocate a clone only during drag. It shares the real rail renderer
    // and never receives clicks or writes preferences.
    private var dragPreview: QuotaRail?
    private var targetState = RailDragTargetState()
    private var dragOrigin: NSRect?
    private var escapeMonitor: Any?
    fileprivate private(set) var dragKeyPanel: NSPanel?
    fileprivate private(set) var previewFlight: RailPreviewFlight?
    fileprivate private(set) var previewFrame: NSRect?
    private let reduceMotion: () -> Bool
    private let allowsDragKeyFocus: Bool
    fileprivate var visiblePreviewPanel: NSPanel? {
        guard let panel = dragPreview?.panel, panel.isVisible else { return nil }
        return panel
    }
    private let selectMetric: ((QuotaRailProvider, String) -> Void)?
    private let closeRail: () -> Void

    init(defaults: UserDefaults = .standard, selectMetric: ((QuotaRailProvider, String) -> Void)? = nil,
         allowsDragKeyFocus: Bool = true, presentationOnly: Bool = false,
         reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
         close: @escaping () -> Void) {
        self.defaults = defaults
        self.selectMetric = selectMetric
        self.allowsDragKeyFocus = allowsDragKeyFocus && !presentationOnly
        self.reduceMotion = reduceMotion
        closeRail = close
        var initial = QuotaRailPlacement()
        if !presentationOnly {
            let orientation = defaults.string(forKey: Self.freeOrientationKey)
            explicitFreeOrientation = orientation.flatMap(QuotaRailPlacement.FreeOrientation.init(rawValue:))
            initial.freeOrientation = QuotaRailPlacement.FreeOrientation.restored(orientation)
            let legacy = Self.legacyDock(defaults)
            let data = defaults.data(forKey: Self.placementKey)
            if case let .stored(record) = RailPlacementRecord.restore(recordData: data, legacy: nil, migrationDisplayUUID: nil) {
                initial.apply(record.placement)
                committedDisplayUUID = record.displayUUID
            } else if let legacy {
                // Legacy has no screen identity; bind in memory on first show.
                initial.apply(.docked(legacy))
            }
        }
        placement = initial
        panel = QuotaRailPanel(contentRect: NSRect(origin: .zero, size: initial.size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        // Public AppKit behavior for utility overlays. Keep the floating
        // level; never promote above system or exclusive full-screen UI.
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = material
        material.maskImage = QuotaRailMask.image
        material.wantsLayer = true
        material.layer?.cornerRadius = QuotaRailMask.radius
        material.layer?.borderWidth = 0.5
        material.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        material.layer?.masksToBounds = true
        material.autoresizingMask = [.width, .height]
        tint.frame = material.bounds
        tint.autoresizingMask = [.width, .height]
        material.addSubview(tint)

        face.didDrag = { [weak self] point in self?.snapAfterDrag(at: point) }
        face.didMoveDrag = { [weak self] point in self?.previewDrag(at: point) }
        face.didStartDrag = { [weak self] in self?.beginDrag() }
        face.didClick = { [weak self] start, end in
            guard let self, let provider = self.provider(at: start), self.provider(at: end) == provider else { return }
            self.openDetails(provider)
        }
        face.didHover = { [weak self] point in
            guard let self else { return }
            self.highlight(point.flatMap { self.provider(at: $0) })
        }
        panel.acceptsMouseMovedEvents = true
        material.addSubview(face)
        hover.wantsLayer = true
        hover.layer?.cornerRadius = 7
        hover.layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.20).cgColor
        hover.alphaValue = 0
        material.addSubview(hover, positioned: .below, relativeTo: face)
        for view in [handle] + dividers + cells.values.flatMap(\.views) {
            view.setAccessibilityElement(view is NSTextField)
            material.addSubview(view, positioned: .below, relativeTo: face)
        }
        handle.wantsLayer = true
        handle.layer?.cornerRadius = 1
        handle.layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.6).cgColor
        for divider in dividers {
            divider.wantsLayer = true
            divider.layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.26).cgColor
        }
        if !presentationOnly { updateContextMenu() }
    }

    /// The side rail gives each provider an icon, a vertical instrument,
    /// and its numeric reading, without a second column or inset card.
    private func layoutFace(size: NSSize) {
        let horizontal = placement.horizontal
        let rings = placement.style == .rings
        let textPoints = CGFloat(placement.textSize.rawValue)
        let labelHeight = textPoints + 6
        face.frame = NSRect(origin: .zero, size: size)
        let count = CGFloat(max(1, activeProviders.count))
        let cellWidth = max(0, horizontal ? (size.width - 20) / count : size.width - 10)
        let cellHeight = max(0, horizontal ? size.height - 8 : (size.height - 15) / count)
        hitRects.removeAll(keepingCapacity: true)
        for (provider, cell) in cells { cell.views.forEach { $0.isHidden = !activeProviders.contains(provider) } }
        for (index, provider) in activeProviders.enumerated() {
            guard let entry = cells[provider] else { continue }
            let (name, value, track, icon) = (entry.name, entry.value, entry.track, entry.icon)
            value.font = .monospacedDigitSystemFont(ofSize: textPoints, weight: .bold)
            let x = horizontal ? 14 + CGFloat(index) * cellWidth : 5
            let y = horizontal ? 4 : size.height - 10 - CGFloat(index + 1) * cellHeight
            let cell = NSRect(x: x, y: y, width: cellWidth, height: cellHeight)
            hitRects[provider] = cell
            name.isHidden = rings || !horizontal
            track.style = placement.style
            track.vertical = !horizontal
            value.alignment = horizontal ? .right : .center
            if rings {
                let diameter = horizontal ? 40.0 : 42.0
                let ringX = horizontal ? x + 2 : cell.midX - diameter / 2
                let ringY = horizontal ? cell.midY - diameter / 2 : cell.maxY - diameter - 5
                track.frame = NSRect(x: ringX, y: ringY, width: diameter, height: diameter)
                let iconSize: CGFloat = horizontal ? 15 : 17
                icon.frame = NSRect(x: track.frame.midX - iconSize / 2, y: track.frame.midY - iconSize / 2,
                                    width: iconSize, height: iconSize)
                let valueX = horizontal ? ringX + diameter : x
                value.frame = NSRect(x: valueX, y: horizontal ? cell.midY - labelHeight / 2 : y + 2,
                                     width: max(0, cell.maxX - valueX - (horizontal ? 3 : 0)), height: labelHeight)
            } else if horizontal {
                let valueWidth = 46 + (textPoints - 11) * 4.5
                icon.frame = NSRect(x: x + 4, y: cell.midY - 3, width: 16, height: 16)
                name.frame = NSRect(x: x + 22, y: cell.midY - 3,
                                    width: max(0, cellWidth - 26 - valueWidth), height: 14)
                value.frame = NSRect(x: cell.maxX - valueWidth - 4, y: cell.midY - labelHeight / 2 + 4,
                                     width: valueWidth, height: labelHeight)
                track.frame = NSRect(x: x + 4, y: cell.midY - 12, width: max(0, cellWidth - 10), height: 4)
            } else {
                icon.frame = NSRect(x: cell.midX - 9, y: cell.maxY - 23, width: 18, height: 18)
                value.frame = NSRect(x: x, y: y + 2, width: cellWidth, height: labelHeight)
                track.frame = NSRect(x: cell.midX - 4, y: y + 24, width: 8, height: max(0, cellHeight - 51))
            }
        }
        handle.frame = horizontal
            ? NSRect(x: 7, y: size.height / 2 - 5, width: 2, height: 10)
            : NSRect(x: size.width / 2 - 6, y: size.height - 7, width: 12, height: 2)
        for (index, divider) in dividers.enumerated() {
            let boundary = CGFloat(index + 1)
            divider.isHidden = index + 1 >= activeProviders.count
            divider.frame = horizontal
                ? NSRect(x: 14 + cellWidth * boundary, y: 13, width: 1, height: size.height - 26)
                : NSRect(x: 12, y: size.height - 10 - cellHeight * boundary, width: max(0, size.width - 24), height: 1)
        }
        if let hovered, let rect = hitRects[hovered] { hover.frame = rect.insetBy(dx: 1, dy: 1) }
    }

    func update(claude: QuotaRailReadings.Value?, codex: QuotaRailReadings.Value?, appearance: QuotaAppearance,
                style: VisualizationStyle = .bars, snapshot: Snapshot? = nil,
                textSize: QuotaRailTextSize = .standard, ringWeight: QuotaRailRingWeight = .standard,
                selectedMetricLabels: [QuotaRailProvider: String] = [:]) {
        self.snapshot = snapshot
        // The selected label is not derived from a percentage; it remains
        // exact when the reading is missing or several metrics share a value.
        self.selectedMetricLabels = selectedMetricLabels
        self.appearance = appearance
        panel.appearance = appearance.override
        let previousProviders = activeProviders
        let detected = QuotaProviderOrder.load(from: defaults).providers.compactMap { QuotaRailProvider(rawValue: $0.rawValue) }
            .filter { provider in
                !provider.metrics(in: snapshot).isEmpty || (provider == .claude && claude != nil)
                    || (provider == .codex && (codex != nil || snapshot?.cards.contains {
                        $0.provider == provider.key && $0.codexCreditsBalance != nil
                    } == true))
            }
        activeProviders = detected.isEmpty ? [.claude, .codex] : detected
        if placement.style != style || placement.textSize != textSize || activeProviders != previousProviders {
            cancelDrag()
            closeDetails()
            placement.style = style
            placement.textSize = textSize
            placement.providerCount = activeProviders.count
            if panel.isVisible { show(on: panel.screen) }
            if panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                for provider in activeProviders where !previousProviders.contains(provider) {
                    guard let cell = cells[provider] else { continue }
                    cell.views.forEach { $0.alphaValue = 0 }
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.20
                        cell.views.forEach { $0.animator().alphaValue = 1 }
                    }
                }
            }
        }
        let antigravity = QuotaRailProvider.antigravity.preferredMetric(in: snapshot, label: selectedMetricLabels[.antigravity])
            .map { QuotaRailReadings.Value(text: $0.valueText, isPrevious: AntigravityQuota.card(in: snapshot)?.reusedAt != nil,
                                          rawFraction: $0.clampedPercent / 100) }
        // Kimi Code has no last-value fallback, so its reading is never "previous".
        let kimiCode = QuotaRailProvider.kimiCode.preferredMetric(in: snapshot, label: selectedMetricLabels[.kimiCode])
            .map { QuotaRailReadings.Value(text: $0.valueText, isPrevious: false, rawFraction: $0.clampedPercent / 100) }
        for (provider, reading) in [(QuotaRailProvider.claude, claude), (.codex, codex), (.antigravity, antigravity),
                                    (.kimiCode, kimiCode)] {
            guard let cell = cells[provider] else { continue }
            let (name, label, track) = (provider.name, cell.value, cell.track)
            let previous = reading?.isPrevious == true
            let text = reading?.text ?? "—"
            label.stringValue = text
            label.textColor = previous ? .secondaryLabelColor : .labelColor
            let spoken = reading?.exactCredits ?? reading?.text ?? L("common.notRead")
            label.toolTip = reading?.exactCredits.map { L("rail.exhaustedValue", $0) }
            label.setAccessibilityLabel(L("rail.accessibility", name, previous ? L("rail.previousReading", spoken) : spoken))
            track.fraction = reading?.fraction
            track.ringWeight = ringWeight
        }
        if let preview = dragPreview { copyReadings(to: preview) }
        if let detail, detail.popover.isShown, let provider = detail.provider {
            detail.update(snapshot: snapshot, appearance: appearance, selectedMetricLabel: selectedMetricLabels[provider])
        }
    }

    func hide() {
        cancelDrag()
        closeDetails()
        highlight(nil)
        panel.orderOut(nil)
    }

    private func provider(at point: NSPoint) -> QuotaRailProvider? {
        QuotaRailProvider.allCases.first { hitRects[$0]?.contains(point) == true }
    }

    private func highlight(_ provider: QuotaRailProvider?) {
        guard hovered != provider else { return }
        hovered = provider
        if let provider, let rect = hitRects[provider] { hover.frame = rect.insetBy(dx: 1, dy: 1) }
        let opacity: CGFloat = provider == nil ? 0 : 1
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            hover.alphaValue = opacity
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                hover.animator().alphaValue = opacity
            }
        }
    }

    private func openDetails(_ provider: QuotaRailProvider) {
        guard let rect = hitRects[provider] else { return }
        refreshProviderIcons()
        if detail == nil { detail = QuotaRailDetail(selectMetric: selectMetric) }
        detail?.open(provider, snapshot: snapshot, appearance: appearance, from: rect, in: face,
                     edge: placement.freeOrigin == nil ? placement.edge.inward : (placement.horizontal ? .minY : .maxX),
                     selectedMetricLabel: selectedMetricLabels[provider])
    }

    /// Re-resolve only on user interaction, not while polling quotas or
    /// repainting. Keep the rail and newly opened detail on the same icon.
    func refreshProviderIcons() {
        ProviderAppIcon.invalidate()
        for (provider, cell) in cells { provider.configureIcon(cell.icon) }
    }

    private func closeDetails() {
        detail?.close()
    }

    func show(on preferredScreen: NSScreen?) {
        let display = committedDisplayUUID.flatMap { saved in NSScreen.screens.first { Self.displayUUID($0) == saved } }
            ?? preferredScreen ?? NSScreen.main
        guard let display else { return }
        // Fallback clamps the window without overwriting the unavailable
        // display's durable identity; reconnect can restore the old layout.
        if committedDisplayUUID == nil { committedDisplayUUID = Self.displayUUID(display) }
        showPlacement(on: display)
    }

    private func showPlacement(on display: NSScreen) {
        let frame = placement.frame(in: display.visibleFrame)
        panel.setFrame(frame, display: false)
        layoutFace(size: frame.size)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// A display reconfiguration invalidates the grip's captured origin
    /// and the target monitor. Keep the last committed placement instead.
    func screenLayoutChanged(on preferredScreen: NSScreen?) {
        cancelDrag()
        show(on: preferredScreen)
    }

    private func beginDrag() {
        closeDetails()
        dragOrigin = panel.frame
        targetState = RailDragTargetState()
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let window = event.window ?? NSApp.keyWindow, window === self.dragKeyPanel || window === self.panel,
                  self.handleDragKey(event) else { return event }
            return nil
        }
        if allowsDragKeyFocus {
            let grip = QuotaRailDragKeyPanel(
                contentRect: NSRect(x: panel.frame.midX - 2, y: panel.frame.midY - 2, width: 4, height: 4),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
            )
            grip.isOpaque = false
            grip.backgroundColor = .clear
            grip.hasShadow = false
            grip.ignoresMouseEvents = true
            grip.isReleasedWhenClosed = false
            grip.hidesOnDeactivate = false
            grip.animationBehavior = .none
            grip.level = panel.level
            grip.collectionBehavior = panel.collectionBehavior
            grip.setAccessibilityHidden(true)
            dragKeyPanel = grip
            panel.addChildWindow(grip, ordered: .above)
            grip.makeKey()
        }
    }

    @discardableResult
    fileprivate func handleDragKey(_ event: NSEvent) -> Bool {
        guard dragOrigin != nil, event.keyCode == 53 else { return false }
        cancelDrag()
        return true
    }

    /// Resolve full-frame ownership and visible-frame proximity for the same
    /// sample. A pointer in a display gap must not acquire a phantom edge.
    private func dragDestination(at point: NSPoint) -> (NSScreen, RailDragDisplay, QuotaRailPlacement)? {
        let screens = NSScreen.screens.compactMap { screen -> (NSScreen, RailDragDisplay)? in
            guard let uuid = Self.displayUUID(screen) else { return nil }
            return (screen, RailDragDisplay(uuid: uuid, frame: screen.frame, usable: screen.visibleFrame))
        }
        let display = RailDragDisplay.containing(point, among: screens.map(\.1))
        targetState.update(pointer: point, railFrame: panel.frame, display: display)
        guard let display, let (screen, _) = screens.first(where: { $0.1 == display }) else { return nil }
        let edge = targetState.active.flatMap { QuotaRailPlacement.Edge(rawValue: $0.edge.rawValue) }
        var shape = placement
        if edge == nil {
            shape.freeOrientation = explicitFreeOrientation ?? (placement.horizontal ? .horizontal : .vertical)
        }
        return (screen, display, shape.landing(around: panel.frame, edge: edge, in: display.usable))
    }

    private func previewDrag(at point: NSPoint) {
        guard dragOrigin != nil else { return }
        let prior = targetState.active
        guard let (_, display, destination) = dragDestination(at: point), let target = targetState.active else {
            hideDragPreview()
            return
        }
        let preview: QuotaRail
        if let existing = dragPreview { preview = existing }
        else {
            preview = QuotaRail(defaults: defaults, presentationOnly: true, close: {})
            preview.panel.ignoresMouseEvents = true
            preview.panel.setAccessibilityHidden(true)
            preview.panel.alphaValue = 0.72
            preview.material.layer?.borderWidth = 1.5
            preview.material.layer?.borderColor = NSColor.controlAccentColor.cgColor
            dragPreview = preview
        }
        let ending = destination.frame(in: display.usable)
        let firstFrame = !preview.panel.isVisible
        // The acquired hysteresis mode is internal state, not a visual retarget.
        let transition = firstFrame || prior?.edge != target.edge || prior?.display != target.display
        let start = firstFrame ? panel.frame : preview.panel.frame
        let styleChanged = transition || preview.placement.style != destination.style
        preview.placement = destination
        previewFrame = ending
        copyReadings(to: preview)
        if reduceMotion() {
            stopPreviewFlight()
            paintPreview(preview, frame: ending, relayout: styleChanged)
        } else if transition {
            stopPreviewFlight()
            paintPreview(preview, frame: start, relayout: true)
            if firstFrame { preview.panel.order(.above, relativeTo: panel.windowNumber) }
            if start != ending { startPreviewFlight(from: start) }
            return
        } else if previewFlight == nil {
            paintPreview(preview, frame: ending, relayout: styleChanged)
        }
        // Same-edge updates during flight only replace previewFrame above,
        // never the animation clock. The real rail remains under the grip.
        if firstFrame { preview.panel.order(.above, relativeTo: panel.windowNumber) }
    }

    private func copyReadings(to preview: QuotaRail) {
        preview.panel.appearance = panel.appearance
        preview.activeProviders = activeProviders
        for provider in activeProviders {
            guard let original = cells[provider], let copy = preview.cells[provider] else { continue }
            copy.value.stringValue = original.value.stringValue
            copy.value.textColor = original.value.textColor
            copy.track.fraction = original.track.fraction
            copy.track.ringWeight = original.track.ringWeight
        }
    }

    private func paintPreview(_ preview: QuotaRail, frame: NSRect, relayout: Bool = false) {
        let resized = preview.panel.frame.size != frame.size
        preview.panel.setFrame(frame, display: false)
        if relayout || resized { preview.layoutFace(size: frame.size) }
    }

    private func startPreviewFlight(from start: NSRect) {
        let clock = RailPreviewFlight(duration: RailPreviewFlight.length, animationCurve: .easeOut)
        clock.animationBlockingMode = .nonblocking
        clock.tick = { [weak self] flight, progress in
            guard let self, self.previewFlight === flight, let preview = self.dragPreview,
                  let ending = self.previewFrame else { return }
            let finished = progress >= 1 || self.reduceMotion()
            self.paintPreview(preview, frame: finished ? ending : RailPreviewFlight.frame(from: start, to: ending, progress: progress))
            if progress >= 1 { self.previewFlight = nil }
            else if finished { self.stopPreviewFlight() }
        }
        previewFlight = clock
        clock.start()
    }

    private func stopPreviewFlight() {
        let old = previewFlight
        previewFlight = nil
        old?.stop()
    }

    private func hideDragPreview() {
        stopPreviewFlight()
        dragPreview?.panel.orderOut(nil)
        previewFrame = nil
    }

    private func cancelDrag() {
        if let dragOrigin { panel.setFrame(dragOrigin, display: false) }
        finishDrag()
    }

    private func finishDrag() {
        face.cancelDrag()
        dragOrigin = nil
        targetState = RailDragTargetState()
        hideDragPreview()
        dragPreview = nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        let grip = dragKeyPanel
        dragKeyPanel = nil
        // AppKit releases the nonactivating key window and removes it from
        // its parent. Never hide or reorder the real panel to return focus.
        grip?.orderOut(nil)
    }

    private func snapAfterDrag(at point: NSPoint) {
        guard dragOrigin != nil else { return }
        guard let (screen, display, destination) = dragDestination(at: point),
              commit(destination, displayUUID: display.uuid) else {
            cancelDrag()
            return
        }
        finishDrag()
        showPlacement(on: screen)
    }

    /// Validate and encode the whole active record before mutating anything.
    /// The old dock is for rollback only and is not touched by a free drop.
    @discardableResult
    private func commit(_ destination: QuotaRailPlacement, displayUUID: UUID) -> Bool {
        guard let payload = destination.recordPlacement,
              let record = RailPlacementRecord(displayUUID: displayUUID, placement: payload),
              let write = try? record.preparedWrite() else { return false }
        defaults.set(write.activeRecord, forKey: Self.placementKey)
        if case let .replace(dock) = write.legacy {
            defaults.set(dock.edge.rawValue, forKey: "quotaRailEdge")
            defaults.set(dock.fraction, forKey: "quotaRailFraction")
        } else if explicitFreeOrientation == nil {
            // Restore this free instance in the same orientation, but let a
            // later dock-to-free drag inherit its dock until explicitly set.
            defaults.set(destination.freeOrientation.inferredValue, forKey: Self.freeOrientationKey)
        }
        placement = destination
        committedDisplayUUID = displayUUID
        updateContextMenu()
        return true
    }

    private func updateContextMenu() {
        let menu = NSMenu()
        for edge in QuotaRailPlacement.Edge.allCases {
            let item = NSMenuItem(title: edge.title, action: #selector(selectEdge(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = edge.rawValue
            item.state = placement.freeOrigin == nil && edge == placement.edge ? .on : .off
            menu.addItem(item)
        }
        if placement.freeOrigin != nil {
            menu.addItem(.separator())
            for orientation in QuotaRailPlacement.FreeOrientation.allCases {
                let item = NSMenuItem(title: orientation.title, action: #selector(selectFreeOrientation(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = orientation.rawValue
                item.state = placement.freeOrientation == orientation ? .on : .off
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        for provider in QuotaRailProvider.allCases {
            let item = NSMenuItem(title: L("rail.details", provider.name), action: #selector(openDetailsFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = provider.name
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let hide = NSMenuItem(title: L("rail.hide"), action: #selector(hideFromMenu(_:)), keyEquivalent: "")
        hide.target = self
        menu.addItem(hide)
        face.menu = menu
    }

    @objc private func selectEdge(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let edge = QuotaRailPlacement.Edge(rawValue: raw),
              placement.freeOrigin != nil || edge != placement.edge,
              let display = panel.screen ?? NSScreen.main, let uuid = Self.displayUUID(display) else { return }
        cancelDrag()
        closeDetails()
        let destination = QuotaRailPlacement(edge: edge, style: placement.style, textSize: placement.textSize,
                                             providerCount: activeProviders.count)
        if commit(destination, displayUUID: uuid) { showPlacement(on: display) }
    }

    @objc private func selectFreeOrientation(_ sender: NSMenuItem) {
        guard placement.freeOrigin != nil, let raw = sender.representedObject as? String,
              let orientation = QuotaRailPlacement.FreeOrientation(rawValue: raw),
              let display = panel.screen ?? NSScreen.main, let uuid = Self.displayUUID(display) else { return }
        cancelDrag()
        closeDetails()
        if placement.freeOrientation != orientation {
            if let owner = committedDisplayUUID, owner != uuid {
                // The visible fallback is not a deliberate move to another
                // screen. Preserve the original UUID and normalized origin;
                // recompute only the presentation on the available screen.
                placement.freeOrientation = orientation
                updateContextMenu()
                show(on: display)
            } else {
                var shape = placement
                shape.freeOrientation = orientation
                let destination = shape.landing(around: panel.frame, edge: nil, in: display.visibleFrame)
                guard commit(destination, displayUUID: uuid) else { return }
                showPlacement(on: display)
            }
        }
        explicitFreeOrientation = orientation
        defaults.set(orientation.rawValue, forKey: Self.freeOrientationKey)
    }

    @objc private func hideFromMenu(_ sender: NSMenuItem) { closeRail() }

    @objc private func openDetailsFromMenu(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let provider = QuotaRailProvider.allCases.first(where: { $0.name == name }) else { return }
        openDetails(provider)
    }

    private static func legacyDock(_ defaults: UserDefaults) -> LegacyDock? {
        guard let edge = defaults.string(forKey: "quotaRailEdge") else { return nil }
        let raw = (defaults.object(forKey: "quotaRailFraction") as? NSNumber)?.doubleValue ?? 0.5
        return LegacyDock(edgeKey: edge, fraction: raw.isFinite ? min(1, max(0, raw)) : 0.5)
    }

    fileprivate static func displayUUID(_ screen: NSScreen) -> UUID? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return UUID(uuidString: CFUUIDCreateString(nil, uuid) as String)
    }
}

/// GUI packaging smoke test. It uses a separate process, ephemeral synthetic
/// readings and only app-local appearance changes. It intentionally skips the
/// app delegate, production singleton, preferences writes and collectors.
enum QuotaSurfaceSmoke {
    @MainActor static func run() -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        #if RAIL_FOCUS_PROOF
        if let flag = CommandLine.arguments.first(where: { $0.hasPrefix("--rail-focus-witness=") }) {
            guard let pid = Int32(flag.dropFirst("--rail-focus-witness=".count)), pid > 1 else { return 2 }
            return runFocusProof(app, witness: pid)
        }
        #endif
        guard let screen = NSScreen.main,
              let light = NSAppearance(named: .aqua),
              let dark = NSAppearance(named: .darkAqua) else { return 2 }
        // A status item may be hidden by menu-bar crowding or a notch. Use a
        // dedicated visible anchor for repeatable material/appearance testing.
        let anchor = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        anchor.title = "\(appName) · 界面测试"
        anchor.isReleasedWhenClosed = false
        anchor.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - 140, y: screen.visibleFrame.maxY - 180))
        let button = NSButton(title: "合成额度", target: nil, action: nil)
        button.frame = NSRect(x: 22, y: 20, width: 105, height: 38)
        anchor.contentView?.addSubview(button)
        defer { anchor.orderOut(nil) }
        let surface = QuotaPopover(refresh: {}, settings: {}, toggleRail: {})
        let dismissal = QuotaPopoverDismissal()
        let suite = "com.local.aiquotabar.surface-test.\(ProcessInfo.processInfo.processIdentifier)"
        guard let defaults = UserDefaults(suiteName: suite) else { return 2 }
        let rail = QuotaRail(defaults: defaults, allowsDragKeyFocus: false, reduceMotion: { false }, close: {})
        defer {
            dismissal.stop()
            surface.popover.close()
            rail.panel.orderOut(nil)
            defaults.removePersistentDomain(forName: suite)
        }

        let sample = Snapshot(updatedAt: Date(), cards: [
            QuotaCard(provider: "Claude 网页额度", headline: "合成测试数据", details: [], status: .ok,
                      remainingUSD: nil, statusBarHint: "91%",
                      progress: [.init(label: "All models", percent: 91, valueText: "91%", detail: "测试数据")])
        ])
        let withAntigravity = Snapshot(updatedAt: sample.updatedAt, cards: sample.cards + [
            QuotaCard(provider: QuotaRailProvider.codex.key, headline: "合成测试数据", details: [], status: .ok,
                      remainingUSD: nil, statusBarHint: nil,
                      progress: [.init(label: CodexStatusMetric.weekly.label, percent: 0, valueText: "0%", detail: "测试重置")],
                      codexCreditsBalance: 14779),
            QuotaCard(provider: AntigravityQuota.cardKey, headline: "合成测试数据", details: [], status: .ok,
                      remainingUSD: nil, statusBarHint: nil, progress: [
                        .init(label: "Gemini · 五小时", percent: 74, valueText: "74%", detail: nil),
                        .init(label: "Gemini 4 Argon · 每周", percent: 0, valueText: "0%", detail: "测试重置")
                      ]),
            QuotaCard(provider: KimiCodeQuota.cardKey, headline: "合成测试数据", details: [], status: .ok,
                      remainingUSD: nil, statusBarHint: nil, progress: [
                        .init(label: "5 小时", percent: 70, valueText: "70%", detail: nil),
                        .init(label: "本月 Code", percent: 0, valueText: "0%", detail: "测试重置")
                      ], quotaSourceLabel: KimiCodeQuota.sourceLabel)
        ])
        func checkColdPopover() -> Bool {
            let cold = QuotaPopover(refresh: {}, settings: {}, toggleRail: {})
            cold.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            defer { cold.popover.close() }
            guard let root = cold.popover.contentViewController?.view,
                  let scroll = root.subviews.compactMap({ $0 as? NSScrollView }).first else { return false }
            root.layoutSubtreeIfNeeded()
            let width = abs(root.bounds.width - QuotaPopover.width) <= 1
            let dashboard = scroll.documentView is PenQuotaView
            let showsContent = scroll.bounds.height > 100 && scroll.documentVisibleRect.height > 100
            let showsPending = root.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == L("common.pending") }
            print("surface-smoke cold-first-open width=\(width) dashboard=\(dashboard) visible=\(showsContent) pending=\(showsPending)")
            return cold.popover.isShown && width && dashboard && showsContent && showsPending
        }
        func check(_ name: NSAppearance.Name) -> Bool {
            let window = surface.popover.contentViewController?.view.window
            let popupVisible = surface.popover.isShown && window?.isVisible == true
            let popupTheme = surface.popover.appearance?.bestMatch(from: [.aqua, .darkAqua]) == name
            let railVisible = rail.panel.isVisible && !rail.panel.isKeyWindow
            let railTheme = rail.panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name
            let inside = screen.visibleFrame.contains(rail.panel.frame)
            print("surface-smoke \(name.rawValue) popup=\(popupVisible)/\(popupTheme) rail=\(railVisible)/\(railTheme) inside=\(inside)")
            return popupVisible && popupTheme && railVisible && railTheme && inside
        }

        // Exercise the actual edge actions and measure the text cells with
        // a widest-case stale reading. This does not synthesize a pointer drag.
        func checkEdges(_ style: VisualizationStyle, textSize: QuotaRailTextSize, ringWeight: QuotaRailRingWeight) -> Bool {
            var passed = true
            let count = rail.activeProviders.count
            for edge in QuotaRailPlacement.Edge.allCases {
                let views = rail.panel.contentView?.subviews ?? []
                guard let menu = views.compactMap(\.menu).first,
                      let index = menu.items.firstIndex(where: { $0.representedObject as? String == edge.rawValue })
                else { return false }
                menu.performActionForItem(at: index)
                let frame = rail.panel.frame
                let expected = QuotaRailPlacement(edge: edge, style: style, textSize: textSize, providerCount: count).frame(in: screen.visibleFrame)
                let labels = views.compactMap { $0 as? NSTextField }.filter { !$0.isHidden && !$0.stringValue.isEmpty }
                let fits = labels.count == count * (style == .rings || !edge.horizontal ? 1 : 2) && labels.allSatisfy { label in
                    guard let font = label.font else { return false }
                    let textWidth = ((label.lineBreakMode == .byTruncatingTail ? "…" : label.stringValue) as NSString)
                        .size(withAttributes: [.font: font]).width
                    return ceil(textWidth) <= label.frame.width && (rail.panel.contentView?.bounds.contains(label.frame) ?? false)
                }
                let tracks = views.compactMap { $0 as? QuotaRailTrack }.filter { !$0.isHidden }
                let icons = views.compactMap { $0 as? NSImageView }.filter { !$0.isHidden }
                let centered = style != .rings || tracks.allSatisfy { track in
                    let opening = min(track.frame.width, track.frame.height) / 2 - CGFloat(ringWeight.rawValue) - 2.5
                    return icons.contains { $0.image != nil && $0.frame.midX == track.frame.midX &&
                        $0.frame.midY == track.frame.midY && hypot($0.frame.width, $0.frame.height) / 2 <= opening }
                }
                // WindowServer rounds coordinates onto display pixels.
                let positioned = frame.size == expected.size &&
                    abs(frame.minX - expected.minX) <= 1 && abs(frame.minY - expected.minY) <= 1
                print("surface-smoke style=\(style.rawValue) font=\(textSize.rawValue) ring=\(ringWeight.rawValue) edge=\(edge.rawValue) positioned=\(positioned) labelsFit=\(fits) centered=\(centered)")
                if !positioned || !fits {
                    print("surface-smoke expected=\(expected) actual=\(frame) labelWidths=\(labels.map { $0.frame.width })")
                }
                passed = passed && positioned && fits && centered && tracks.count == count && tracks.allSatisfy {
                    $0.style == style && $0.ringWeight == ringWeight && $0.vertical == !edge.horizontal &&
                        ($0.ring || (edge.horizontal ? $0.frame.width > $0.frame.height : $0.frame.height > $0.frame.width))
                }
            }
            return passed
        }

        // Route window mouse events into the real grip without touching the
        // system pointer. The opened detail must belong to the clicked cell.
        func checkClick(_ provider: QuotaRailProvider) -> Bool {
            guard let rect = rail.hitRects[provider] else { return false }
            let location = rail.face.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                   windowNumber: rail.panel.windowNumber, context: nil,
                                   eventNumber: 0, clickCount: 1, pressure: 1)
            }
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return false }
            rail.face.mouseDown(with: down)
            rail.face.mouseUp(with: up)
            let shown = rail.detail?.popover.isShown == true && rail.detail?.provider == provider
            let labels = (rail.detail?.popover.contentViewController?.view.subviews ?? [])
                .compactMap { $0 as? NSTextField }.map(\.stringValue)
            let content: Bool
            switch provider {
            case .claude: content = labels.contains("91%")
            case .codex: content = labels.contains(L("common.exhausted") + " · 测试重置") && labels.contains(L("common.credits"))
                && labels.filter { $0.hasSuffix(" Credits") }.count == 1 && !labels.contains("0%")
                && !(rail.detail?.popover.contentViewController?.view.subviews.contains { $0 is QuotaRailTrack } ?? true)
            case .antigravity: content = labels.contains("74%") && labels.contains(QuotaDisplay.metric("Gemini 4 Argon · 每周")) && labels.contains("0%")
            case .kimiCode: content = labels.contains(L("metric.fiveNumeric")) && labels.contains("70%")
            }
            print("surface-smoke click=\(provider.name) detail=\(shown) correctContent=\(content)")
            return shown && content
        }

        func checkRailDetailDismissal() -> Bool {
            guard let detail = rail.detail, detail.popover.isShown,
                  let insideWindow = detail.popover.contentViewController?.view.window else { return false }
            let popup = detail.popover
            let monitoring = detail.isDismissalMonitoring
            func down(in window: NSWindow) -> NSEvent? {
                NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 4, y: 4),
                                   modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            }
            guard let inside = down(in: insideWindow), let outside = down(in: anchor) else { return false }
            NSApp.sendEvent(inside)
            let insideKept = popup.isShown
            NSApp.sendEvent(outside)
            let outsideClosed = !popup.isShown
            let stopped = !detail.isDismissalMonitoring
            print("surface-smoke rail-detail dismissal monitoring=\(monitoring) insideKept=\(insideKept) outsideClosed=\(outsideClosed) stopped=\(stopped)")
            return popup.behavior == .applicationDefined && monitoring && insideKept && outsideClosed && stopped
        }

        // Drive only the app-owned grip. A release while flying is expected
        // to land at the target, not at the ghost's intermediate rectangle.
        func railEvent(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: rail.panel.convertPoint(fromScreen: point),
                               modifierFlags: [], timestamp: 0, windowNumber: rail.panel.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        func sameFrame(_ a: NSRect, _ b: NSRect) -> Bool {
            abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 &&
                abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
        }
        func currentPlacement(_ store: UserDefaults) -> RailPlacementRecord? {
            guard let data = store.data(forKey: QuotaRail.placementKey) else { return nil }
            return try? JSONDecoder().decode(RailPlacementRecord.self, from: data)
        }
        func checkDragPreview() -> Bool {
            let visible = screen.visibleFrame
            return QuotaRailPlacement.Edge.allCases.allSatisfy { edge in
                let width = rail.panel.frame.width / 2, height = rail.panel.frame.height / 2
                let point: NSPoint
                switch edge {
                case .top: point = NSPoint(x: visible.midX, y: visible.maxY - height - 10)
                case .bottom: point = NSPoint(x: visible.midX, y: visible.minY + height + 10)
                case .left: point = NSPoint(x: visible.minX + width + 10, y: visible.midY)
                case .right: point = NSPoint(x: visible.maxX - width - 10, y: visible.midY)
                }
                let origin = NSPoint(x: rail.panel.frame.midX, y: rail.panel.frame.midY)
                guard let down = railEvent(.leftMouseDown, origin), let drag = railEvent(.leftMouseDragged, point) else { return false }
                let before = defaults.data(forKey: QuotaRail.placementKey)
                rail.face.mouseDown(with: down)
                rail.face.mouseDragged(with: drag)
                guard let preview = rail.visiblePreviewPanel, let up = railEvent(.leftMouseUp, point),
                      let expected = rail.previewFrame else { return false }
                let unchanged = before == defaults.data(forKey: QuotaRail.placementKey)
                // AppKit may constrain a panel along the menu-bar edge;
                // the grip must remain under the pointer, not be centred on it.
                let followsGrip = rail.panel.frame.insetBy(dx: -1, dy: -1).contains(point)
                if !followsGrip { print("surface-smoke grip actual=\(rail.panel.frame) mouse=\(point)") }
                if let flight = rail.previewFlight { flight.currentProgress = 0.35 }
                let tracks = preview.contentView?.subviews.compactMap { $0 as? QuotaRailTrack }.filter { !$0.isHidden } ?? []
                let oriented = tracks.count == rail.activeProviders.count && tracks.allSatisfy { $0.vertical == !edge.horizontal }
                let nowShowing = !preview.isKeyWindow && preview.ignoresMouseEvents && visible.contains(expected)
                rail.face.mouseUp(with: up)
                let matched = sameFrame(rail.panel.frame, expected) && rail.visiblePreviewPanel == nil && rail.previewFlight == nil &&
                    currentPlacement(defaults)?.displayUUID == QuotaRail.displayUUID(screen) &&
                    defaults.string(forKey: "quotaRailEdge") == edge.rawValue
                print("surface-smoke drag=\(edge.rawValue) preview=\(nowShowing) orientation=\(oriented) sameAsDrop=\(matched) writesOnReleaseOnly=\(unchanged) grip=\(followsGrip)")
                return nowShowing && oriented && matched && unchanged && followsGrip
            }
        }

        func checkProximityAndEscape() -> Bool {
            let visible = screen.visibleFrame
            // A vertical starting rail gives the top flight a clearly
            // distinguishable intermediate frame even on small displays.
            guard let menu = rail.face.menu,
                  let index = menu.items.firstIndex(where: { $0.representedObject as? String == "right" }) else { return false }
            menu.performActionForItem(at: index)
            let before = rail.panel.frame
            let data = defaults.data(forKey: QuotaRail.placementKey)
            let edge = defaults.string(forKey: "quotaRailEdge")
            let fraction = defaults.object(forKey: "quotaRailFraction") as? NSNumber
            let center = NSPoint(x: visible.midX, y: visible.midY)
            let top = visible.maxY - before.height / 2
            let right = visible.maxX - before.width / 2
            func move(_ x: CGFloat, _ y: CGFloat) -> Bool {
                guard let event = railEvent(.leftMouseDragged, NSPoint(x: x, y: y)) else { return false }
                rail.face.mouseDragged(with: event)
                return true
            }
            guard let down = railEvent(.leftMouseDown, NSPoint(x: before.midX, y: before.midY)) else { return false }
            rail.face.mouseDown(with: down)
            defer { rail.screenLayoutChanged(on: screen) }
            guard move(center.x, center.y), rail.visiblePreviewPanel == nil,
                  abs(rail.panel.frame.midX - center.x) <= 1, abs(rail.panel.frame.midY - center.y) <= 1,
                  move(center.x, top - 34), rail.visiblePreviewPanel == nil,
                  move(center.x, top - 30), let ghost = rail.visiblePreviewPanel,
                  let clock = rail.previewFlight, clock.duration == 0.160,
                  sameFrame(ghost.frame, rail.panel.frame) else { return false }
            let firstFrame = ghost.frame
            clock.currentProgress = 0.5
            let intermediate = ghost.frame != firstFrame && ghost.frame != rail.previewFrame
            if !intermediate { print("surface-smoke flight first=\(firstFrame) tick=\(ghost.frame) end=\(String(describing: rail.previewFrame)) progress=\(clock.currentProgress)") }
            guard move(right - 20, top - 46), rail.previewFlight === clock,
                  rail.visiblePreviewPanel === ghost else { return false }
            let painted = ghost.frame
            guard move(right - 20, top - 50), let retarget = rail.previewFlight,
                  retarget !== clock, sameFrame(ghost.frame, painted),
                  move(center.x, center.y), rail.visiblePreviewPanel == nil && rail.previewFlight == nil,
                  move(visible.minX + before.width / 2 + 20, center.y), rail.visiblePreviewPanel === ghost,
                  sameFrame(ghost.frame, rail.panel.frame) else { return false }
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: rail.panel.windowNumber, context: nil, characters: "\u{1b}",
                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53),
                  rail.handleDragKey(key), let stale = railEvent(.leftMouseUp, center) else { return false }
            rail.face.mouseUp(with: stale)
            let passed = intermediate && sameFrame(rail.panel.frame, before) && rail.visiblePreviewPanel == nil &&
                rail.previewFlight == nil && defaults.data(forKey: QuotaRail.placementKey) == data &&
                defaults.string(forKey: "quotaRailEdge") == edge && (defaults.object(forKey: "quotaRailFraction") as? NSNumber) == fraction
            print("surface-smoke proximity-flight-retarget-reentry-escape=\(passed) intermediate=\(intermediate) restored=\(sameFrame(rail.panel.frame, before))")
            return passed
        }

        func checkFreeRestoreAndReducedMotion() -> Bool {
            let name = suite + ".placement"
            guard let fixture = UserDefaults(suiteName: name) else { return false }
            defer { fixture.removePersistentDomain(forName: name) }
            fixture.set("right", forKey: "quotaRailEdge")
            fixture.set(0.25, forKey: "quotaRailFraction")
            fixture.set(Data("invalid".utf8), forKey: QuotaRail.placementKey)
            let first = QuotaRail(defaults: fixture, reduceMotion: { true }, close: {})
            let visible = screen.visibleFrame
            let center = NSPoint(x: visible.midX, y: visible.midY)
            func send(_ kind: NSEvent.EventType, _ point: NSPoint, to subject: QuotaRail) -> Bool {
                guard let event = NSEvent.mouseEvent(with: kind, location: subject.panel.convertPoint(fromScreen: point),
                    modifierFlags: [], timestamp: 0, windowNumber: subject.panel.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1) else { return false }
                if kind == .leftMouseDown { subject.face.mouseDown(with: event) }
                if kind == .leftMouseDragged { subject.face.mouseDragged(with: event) }
                if kind == .leftMouseUp { subject.face.mouseUp(with: event) }
                return true
            }
            first.show(on: screen)
            defer { first.hide() }
            let old = first.panel.frame
            let oldExpected = QuotaRailPlacement(edge: .right, fraction: 0.25).frame(in: visible)
            var mainOrderOuts = 0
            (first.panel as? QuotaRailPanel)?.willOrderOut = { mainOrderOuts += 1 }
            guard sameFrame(old, oldExpected), send(.leftMouseDown, NSPoint(x: old.midX, y: old.midY), to: first),
                  send(.leftMouseDragged, center, to: first), first.visiblePreviewPanel == nil,
                  let keys = first.dragKeyPanel, keys.isKeyWindow, keys.parent === first.panel,
                  send(.leftMouseUp, center, to: first), let free = currentPlacement(fixture),
                  case .free = free.placement, free.displayUUID == QuotaRail.displayUUID(screen),
                  first.panel.isVisible, mainOrderOuts == 0, !keys.isKeyWindow, !keys.isVisible, keys.parent == nil,
                  first.panel.frame.height > first.panel.frame.width,
                  fixture.string(forKey: "quotaRailEdge") == "right", fixture.double(forKey: "quotaRailFraction") == 0.25 else { return false }
            let freeFrame = first.panel.frame
            first.hide()
            let second = QuotaRail(defaults: fixture, allowsDragKeyFocus: false, reduceMotion: { true }, close: {})
            second.show(on: screen)
            defer { second.hide() }
            guard sameFrame(second.panel.frame, freeFrame), let orientationMenu = second.face.menu,
                  let horizontalIndex = orientationMenu.items.firstIndex(where: { $0.representedObject as? String == "horizontal" })
            else { return false }
            orientationMenu.performActionForItem(at: horizontalIndex)
            let wide = second.panel.frame
            guard wide.width > wide.height, abs(wide.midX - freeFrame.midX) <= 1, abs(wide.midY - freeFrame.midY) <= 1,
                  fixture.string(forKey: QuotaRail.freeOrientationKey) == "horizontal" else { return false }
            second.hide()
            let wideRail = QuotaRail(defaults: fixture, allowsDragKeyFocus: false, reduceMotion: { true }, close: {})
            wideRail.show(on: screen)
            defer { wideRail.hide() }
            let far = NSPoint(x: visible.maxX - wide.width / 2 - 36, y: center.y)
            let leading = NSPoint(x: visible.maxX - wide.width / 2 - 22, y: center.y)
            guard sameFrame(wideRail.panel.frame, wide),
                  send(.leftMouseDown, NSPoint(x: wide.midX, y: wide.midY), to: wideRail),
                  send(.leftMouseDragged, far, to: wideRail), wideRail.visiblePreviewPanel == nil,
                  send(.leftMouseDragged, leading, to: wideRail), visible.maxX - leading.x > 32,
                  wideRail.visiblePreviewPanel != nil, wideRail.previewFlight == nil,
                  send(.leftMouseDragged, center, to: wideRail), wideRail.visiblePreviewPanel == nil,
                  send(.leftMouseUp, center, to: wideRail), sameFrame(wideRail.panel.frame, wide) else { return false }
            let target = NSPoint(x: center.x, y: visible.maxY - wide.height / 2 - 20)
            guard
                  send(.leftMouseDown, NSPoint(x: wide.midX, y: wide.midY), to: wideRail),
                  send(.leftMouseDragged, target, to: wideRail), wideRail.previewFlight == nil,
                  let ghost = wideRail.visiblePreviewPanel, let endpoint = wideRail.previewFrame,
                  sameFrame(ghost.frame, endpoint), send(.leftMouseUp, target, to: wideRail),
                  let docked = currentPlacement(fixture), case let .docked(dock) = docked.placement,
                  dock.edge == .top, fixture.double(forKey: "quotaRailFraction") == dock.fraction else { return false }
            let third = QuotaRail(defaults: fixture, allowsDragKeyFocus: false, close: {})
            wideRail.hide()
            third.show(on: screen)
            defer { third.hide() }
            let passed = sameFrame(third.panel.frame, endpoint) && fixture.string(forKey: "quotaRailEdge") == "top"
            print("surface-smoke legacy-free-redock-relaunch-reduce-motion-leading-edge-key-release=\(passed)")
            return passed
        }

        func checkOfflineDisplayOrientation() -> Bool {
            let name = suite + ".offline-owner"
            guard let fixture = UserDefaults(suiteName: name) else { return false }
            defer { fixture.removePersistentDomain(forName: name) }
            // Model a disconnected display without changing the real topology.
            let offline = UUID()
            let initial = RailPlacement.free(x: 0.82, y: 0.37)
            guard let record = RailPlacementRecord(displayUUID: offline, placement: initial),
                  let bytes = try? record.preparedWrite().activeRecord,
                  !NSScreen.screens.contains(where: { QuotaRail.displayUUID($0) == offline }) else { return false }
            fixture.set(bytes, forKey: QuotaRail.placementKey)
            let rail = QuotaRail(defaults: fixture, close: {})
            rail.show(on: screen)
            defer { rail.hide() }
            let legacyHorizontal = rail.panel.frame.width > rail.panel.frame.height
            guard let menu = rail.face.menu,
                  let index = menu.items.firstIndex(where: { $0.representedObject as? String == "vertical" })
            else { return false }
            menu.performActionForItem(at: index)
            let unchanged = fixture.data(forKey: QuotaRail.placementKey) == bytes && currentPlacement(fixture) == record
            let switched = rail.panel.frame.height > rail.panel.frame.width &&
                screen.visibleFrame.contains(rail.panel.frame) && fixture.string(forKey: QuotaRail.freeOrientationKey) == "vertical"
            let restored = QuotaRail(defaults: fixture, close: {})
            restored.show(on: screen)
            defer { restored.hide() }
            // On reconnect the original UUID selects that display again and
            // its original normalized coordinates must survive unchanged.
            let returningUsable = NSRect(x: -1450, y: 180, width: 1360, height: 800)
            var reconnect = QuotaRailPlacement(freeOrientation: .vertical)
            if let stored = currentPlacement(fixture), stored.displayUUID == offline { reconnect.apply(stored.placement) }
            let frame = reconnect.frame(in: returningUsable)
            let expectedX = returningUsable.minX + 8 + (returningUsable.width - frame.width - 16) * 0.82
            let expectedY = returningUsable.minY + 8 + (returningUsable.height - frame.height - 16) * 0.37
            let reconnectGeometry = abs(frame.minX - expectedX) < 0.001 && abs(frame.minY - expectedY) < 0.001
            let passed = legacyHorizontal && switched && unchanged && restored.panel.frame.height > restored.panel.frame.width && reconnectGeometry
            print("surface-smoke offline-orientation owner-and-coordinates-kept=\(unchanged) synthetic-reconnect=\(reconnectGeometry) passed=\(passed)")
            return passed
        }

        func checkDragCancelledOnScreenChange() -> Bool {
            let origin = NSPoint(x: rail.panel.frame.midX, y: rail.panel.frame.midY)
            let point = NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.minY + 2)
            func event(_ type: NSEvent.EventType, at position: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: rail.panel.convertPoint(fromScreen: position),
                                   modifierFlags: [], timestamp: 0, windowNumber: rail.panel.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            }
            let initial = rail.panel.frame
            let preference = defaults.data(forKey: QuotaRail.placementKey)
            guard let down = event(.leftMouseDown, at: origin), let drag = event(.leftMouseDragged, at: point) else { return false }
            rail.face.mouseDown(with: down)
            rail.face.mouseDragged(with: drag)
            guard rail.visiblePreviewPanel != nil else { return false }
            rail.screenLayoutChanged(on: screen)
            if let up = event(.leftMouseUp, at: point) { rail.face.mouseUp(with: up) }
            let safe = rail.visiblePreviewPanel == nil && rail.panel.frame == initial &&
                defaults.data(forKey: QuotaRail.placementKey) == preference && rail.previewFlight == nil
            print("surface-smoke display-reconfiguration during drag cancels=\(safe)")
            return safe
        }

        // Route controlled events against visible AppKit windows. This tests
        // the local policy and monitor lifecycle without moving the desktop
        // pointer or interacting with another running application's windows.
        func checkDismissal() -> Bool {
            let popup = surface.popover
            dismissal.start(popover: popup, anchor: button)
            guard dismissal.monitorsBothRoutes,
                  let popupWindow = popup.contentViewController?.view.window else { return false }
            func down(in window: NSWindow, at point: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                   windowNumber: window.windowNumber, context: nil,
                                   eventNumber: 0, clickCount: 1, pressure: 1)
            }
            let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            guard let inside = down(in: popupWindow, at: NSPoint(x: 20, y: 20)),
                  let onAnchor = down(in: anchor, at: center),
                  let outside = down(in: anchor, at: NSPoint(x: 4, y: 4)) else { return false }
            dismissal.handleLocalClick(inside)
            let insideKept = popup.isShown
            dismissal.handleLocalClick(onAnchor)
            let anchorKept = popup.isShown
            NSApp.sendEvent(outside)
            let closed = !popup.isShown && !dismissal.isMonitoring
            print("surface-smoke dismissal insideKept=\(insideKept) anchorKept=\(anchorKept) outsideClosed=\(closed)")
            return insideKept && anchorKept && closed
        }
        var code: Int32 = 1
        // Let NSApplication dispatch real window events during smoke testing.
        // Running a Foundation run loop alone doesn't service menu bar windows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
            app.appearance = light
            anchor.orderFrontRegardless()
            let coldPassed = checkColdPopover()
            var edgesPassed = true
            for data in [sample, withAntigravity] {
                for (size, weight) in zip(QuotaRailTextSize.allCases, QuotaRailRingWeight.allCases) {
                    for style in VisualizationStyle.allCases {
                        let codex = QuotaRailReadings(snapshot: data, claude: .allModels, codex: .weekly).codex
                        rail.update(claude: .init(text: "100%", isPrevious: true), codex: codex,
                                    appearance: .system, style: style, snapshot: data, textSize: size, ringWeight: weight)
                        if !rail.panel.isVisible { rail.show(on: screen) }
                        let passed = checkEdges(style, textSize: size, ringWeight: weight)
                        edgesPassed = edgesPassed && passed
                    }
                }
            }
            surface.update(snapshot: sample, style: .bars, refreshing: false,
                           cadence: "界面测试", railEnabled: true, appearance: .system, maximumHeight: 400)
            surface.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                let lightPassed = check(.aqua)
                app.appearance = dark
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    let darkPassed = check(.darkAqua)
                    app.appearance = light
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        let returnPassed = check(.aqua)
                        let dismissalPassed = checkDismissal()
                        let dragChecks = [checkDragPreview(), checkDragCancelledOnScreenChange(),
                                          checkProximityAndEscape(), checkFreeRestoreAndReducedMotion(),
                                          checkOfflineDisplayOrientation()]
                        print("surface-smoke rail-drag-checks=\(dragChecks)")
                        let dragPassed = dragChecks.allSatisfy { $0 }
                        let claudeClicked = checkClick(.claude)
                        let detailDismissed = checkRailDetailDismissal()
                        let codexClicked = checkClick(.codex)
                        let antigravityClicked = checkClick(.antigravity)
                        let kimiCodeClicked = checkClick(.kimiCode)
                        rail.hide()
                        let closed = !surface.popover.isShown && !rail.panel.isVisible &&
                            rail.detail?.popover.isShown != true
                        print("surface-smoke light=\(lightPassed) dark=\(darkPassed) return=\(returnPassed) closed=\(closed)")
                        code = coldPassed && edgesPassed && lightPassed && darkPassed && returnPassed && dismissalPassed && dragPassed &&
                            claudeClicked && detailDismissed && codexClicked && antigravityClicked && kimiCodeClicked && closed ? 0 : 1
                        app.stop(nil)
                        if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                                        timestamp: 0, windowNumber: 0, context: nil,
                                                        subtype: 0, data1: 0, data2: 0) {
                            app.postEvent(wake, atStart: true)
                        }
                    }
                }
            }
        }
        app.run()
        return code
    }

    #if RAIL_FOCUS_PROOF
    /// Offline test companion. This process never activates an app or posts
    /// OS input. The separately launched witness must remain foreground.
    @MainActor private static func runFocusProof(_ app: NSApplication, witness: pid_t) -> Int32 {
        func front() -> Bool {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == witness && !app.isActive
        }
        guard front(), let screen = NSScreen.main else { return 2 }
        let name = "local.tokenviewer.rail-focus-proof.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else { return 2 }
        let rail = QuotaRail(defaults: defaults, reduceMotion: { true }, close: {})
        defer { rail.hide(); defaults.removePersistentDomain(forName: name) }
        let manual = CommandLine.arguments.contains("--rail-focus-manual")
        let observing = CommandLine.arguments.contains("--rail-focus-observe")
        let visible = screen.visibleFrame
        let center = NSPoint(x: visible.midX, y: visible.midY)
        var outs = 0
        var result: Int32 = 1
        (rail.panel as? QuotaRailPanel)?.willOrderOut = { outs += 1 }
        func emit(_ line: String) { FileHandle.standardOutput.write(Data(("rail-focus " + line + "\n").utf8)) }
        func onScreen() -> Bool {
            guard rail.panel.isVisible, rail.panel.windowNumber > 0,
                  let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(rail.panel.windowNumber))
                    as? [[String: Any]] else { return false }
            return info.contains {
                ($0[kCGWindowNumber as String] as? Int) == rail.panel.windowNumber &&
                    ($0[kCGWindowIsOnscreen as String] as? Bool) == true
            }
        }
        func send(_ type: NSEvent.EventType, _ point: NSPoint) -> Bool {
            guard let event = NSEvent.mouseEvent(with: type, location: rail.panel.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: 0, windowNumber: rail.panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1) else { return false }
            switch type {
            case .leftMouseDown: rail.face.mouseDown(with: event)
            case .leftMouseDragged: rail.face.mouseDragged(with: event)
            default: rail.face.mouseUp(with: event)
            }
            return true
        }
        func start(_ point: NSPoint) -> NSPanel? {
            let frame = rail.panel.frame
            guard send(.leftMouseDown, NSPoint(x: frame.midX, y: frame.midY)), send(.leftMouseDragged, point)
            else { return nil }
            return rail.dragKeyPanel
        }
        func captured(_ keys: NSPanel) -> Bool {
            keys.isKeyWindow && keys.parent === rail.panel && front() && onScreen() && outs == 0
        }
        func released(_ keys: NSPanel) -> Bool {
            !keys.isKeyWindow && !keys.isVisible && keys.parent == nil && rail.dragKeyPanel == nil &&
                front() && onScreen() && outs == 0
        }
        func stop(_ passed: Bool, _ stage: String) {
            result = passed ? 0 : 1
            emit("result=\(passed) stage=\(stage) mainOrderOuts=\(outs)")
            app.stop(nil)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) { app.postEvent(wake, atStart: true) }
        }
        DispatchQueue.main.async {
            rail.show(on: screen)
            guard let keys = start(center) else { stop(false, "start-drop"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                guard captured(keys), send(.leftMouseUp, center) else { stop(false, "key-drop"); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    guard released(keys), let bytes = defaults.data(forKey: QuotaRail.placementKey),
                          let record = try? JSONDecoder().decode(RailPlacementRecord.self, from: bytes),
                          case .free = record.placement else { stop(false, "after-drop"); return }
                    emit("after-drop foreground=true mainOnscreen=true returned=true")
                    let settled = rail.panel.frame
                    DispatchQueue.main.asyncAfter(deadline: .now() + (manual ? 6 : 0.65)) {
                        let moved = NSPoint(x: center.x + 35, y: center.y + 35)
                        guard let keys = start(moved) else { stop(false, "start-escape"); return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            guard captured(keys) else { stop(false, "key-escape"); return }
                            emit("escape-ready foreground=true mainOnscreen=true helperKey=true")
                            if observing, let key = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                modifierFlags: [], timestamp: 0, windowNumber: keys.windowNumber,
                                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                isARepeat: false, keyCode: 53) {
                                app.sendEvent(key)
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + (manual ? 7 : 1.05)) {
                                guard released(keys), rail.panel.frame == settled, send(.leftMouseUp, moved),
                                      defaults.data(forKey: QuotaRail.placementKey) == bytes
                                else { stop(false, "after-escape"); return }
                                emit("after-escape foreground=true mainOnscreen=true returned=true")
                                DispatchQueue.main.asyncAfter(deadline: .now() + (manual ? 6 : 0.55)) {
                                    stop(released(keys), "complete")
                                }
                            }
                        }
                    }
                }
            }
        }
        app.run()
        return result
    }
    #endif
}
