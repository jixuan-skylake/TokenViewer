import AppKit

/// Display the system's local app icon, never a bundled vendor asset. Cache
/// only local matches and keep the original colors for installed applications.
enum ProviderAppIcon {
    private static var cache: [String: NSImage] = [:]

    static func invalidate() { cache.removeAll(keepingCapacity: true) }

    static func installed(_ bundleID: String) -> NSImage? {
        if let image = cache[bundleID] { return image }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        cache[bundleID] = image
        return image
    }
}

/// The rail and its detail card share provider identity, but the detail
/// always reads all supported limits for that provider from the same snapshot.
enum QuotaRailProvider: String, CaseIterable {
    case claude, codex, antigravity, kimiCode

    var name: String { QuotaProvider(rawValue: rawValue)?.title ?? rawValue }
    var key: String {
        switch self {
        case .antigravity: return AntigravityQuota.cardKey
        case .kimiCode: return KimiCodeQuota.cardKey
        default: return "\(name) 网页额度"
        }
    }
    var symbol: String {
        switch self {
        case .claude: return "asterisk"
        case .codex: return "terminal.fill"
        case .antigravity: return "sparkle"
        case .kimiCode: return "chevron.left.forwardslash.chevron.right"
        }
    }
    /// Kimi Code is a CLI without an app bundle; it always uses its symbol.
    var bundleID: String {
        switch self {
        case .claude: return "com.anthropic.claudefordesktop"
        case .codex: return "com.openai.codex"
        case .antigravity: return AntigravityQuota.bundleID
        case .kimiCode: return ""
        }
    }
    /// Providers whose card lists several selectable windows of its own.
    var selectsOwnWindows: Bool { self == .antigravity || self == .kimiCode }
    var accent: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            if self == .claude {
                return dark ? NSColor(srgbRed: 1, green: 0.52, blue: 0.42, alpha: 1)
                    : NSColor(srgbRed: 0.73, green: 0.21, blue: 0.12, alpha: 1)
            }
            if self == .antigravity {
                return dark ? NSColor(srgbRed: 0.49, green: 0.68, blue: 1, alpha: 1)
                    : NSColor(srgbRed: 0.17, green: 0.34, blue: 0.74, alpha: 1)
            }
            if self == .kimiCode {
                return dark ? NSColor(srgbRed: 0.76, green: 0.62, blue: 1, alpha: 1)
                    : NSColor(srgbRed: 0.42, green: 0.25, blue: 0.75, alpha: 1)
            }
            return dark ? NSColor(srgbRed: 0.23, green: 0.88, blue: 0.81, alpha: 1)
                : NSColor(srgbRed: 0.0, green: 0.39, blue: 0.36, alpha: 1)
        }
    }

    func configureIcon(_ view: NSImageView) {
        if !bundleID.isEmpty, let image = ProviderAppIcon.installed(bundleID) {
            view.image = image
            view.contentTintColor = nil
        } else {
            let fallback = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            view.image = fallback?.withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
            view.contentTintColor = accent
        }
        view.imageScaling = .scaleProportionallyDown
    }

    func metrics(in snapshot: Snapshot?) -> [QuotaProgress] {
        // Use the supported status-metric labels, but never invent rows for
        // missing data or borrow a different card's similarly named quota.
        let supported = Set(self == .claude ? ClaudeStatusMetric.allCases.map(\.label) : [CodexStatusMetric.weekly.label])
        let progress = snapshot?.cards.first { $0.provider == key }?.progress ?? []
        var seen: Set<String> = []
        return progress.filter { (selectsOwnWindows || supported.contains($0.label))
            && $0.percent.isFinite && (0...100).contains($0.percent) && seen.insert($0.label).inserted }
    }

    func preferredMetric(in snapshot: Snapshot?, label: String?) -> QuotaProgress? {
        let items = metrics(in: snapshot)
        return items.first { $0.label == label } ?? items.first { $0.label == "Gemini · 五小时" } ?? items.first
    }
}

/// On-demand detail; no collectors, timers, expensive effects or extra
/// background window. The native popover positions the card inward.
final class QuotaRailDetail: NSObject, NSPopoverDelegate {
    let popover = NSPopover()
    private let dismissal = QuotaPopoverDismissal()
    var isDismissalMonitoring: Bool { dismissal.isMonitoring }
    private(set) var provider: QuotaRailProvider?
    private var appearance: QuotaAppearance = .system
    private var appearanceObservation: NSKeyValueObservation?
    private var rendered: RenderKey?
    private let selectMetric: ((QuotaRailProvider, String) -> Void)?

    private struct RenderKey: Equatable {
        let provider: QuotaRailProvider
        let stale: Bool
        let sourceBadge: String
        let selectedMetricLabel: String?
        let credits: String?
        let creditsPromoted: Bool
        let readings: [[String]]
    }

    /// Exercise exact-label dispatch and state updates on synthetic metrics.
    /// No popover is shown and no app preference is changed.
    static func metricSelectionSelfTest() -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if !condition { failures.append(name) }
        }
        var clicked: [(QuotaRailProvider, String)] = []
        let detail = QuotaRailDetail(selectMetric: { clicked.append(($0, $1)) })
        let claudeLabels = ClaudeStatusMetric.allCases.map(\.label)
        let codexLabel = CodexStatusMetric.weekly.label
        func makeMetric(_ label: String) -> QuotaProgress {
            QuotaProgress(label: label, percent: 0, valueText: "0%", detail: "Synthetic reset")
        }
        func card(_ provider: QuotaRailProvider, metrics: [QuotaProgress]) -> QuotaCard {
            QuotaCard(provider: provider.key, headline: "", details: [], status: .ok,
                      remainingUSD: nil, statusBarHint: nil, progress: metrics)
        }
        let orderedClaude = Array(claudeLabels.reversed())
        let snapshot = Snapshot(updatedAt: Date(), cards: [
            card(.claude, metrics: (orderedClaude + ["Unknown metric"] + orderedClaude.prefix(1)).map(makeMetric)),
            card(.codex, metrics: [makeMetric("Unsupported Codex metric"), makeMetric(codexLabel)])
        ])
        func buttons() -> [NSButton] {
            detail.popover.contentViewController?.view.subviews.compactMap { $0 as? NSButton } ?? []
        }
        detail.provider = .claude
        detail.update(snapshot: snapshot, appearance: .light, selectedMetricLabel: orderedClaude.first)
        let initial = buttons()
        check(initial.count == orderedClaude.count, "Claude rail shows supported present metrics once")
        check(initial.first?.accessibilityValue() as? String == "已选为浮条指标" &&
              initial.dropFirst().allSatisfy { $0.accessibilityValue() as? String == "未选为浮条指标" },
              "rail marks the exact selected label")
        for button in initial {
            let hit = detail.popover.contentViewController?.view.hitTest(NSPoint(x: button.frame.midX, y: button.frame.midY))
            check(hit === button, "whole rail metric row accepts a click")
            button.performClick(nil)
        }
        check(clicked.map(\.1) == orderedClaude && clicked.allSatisfy { $0.0 == .claude },
              "Claude rail actions dispatch the original metric labels in display order")
        for reused in [false, true] {
            let reading = QuotaProgress(label: claudeLabels[0], percent: 89, valueText: "89%", detail: nil)
            let received = Snapshot(updatedAt: Date(), cards: [
                QuotaCard(provider: QuotaRailProvider.claude.key, headline: "", details: [], status: .warning,
                          remainingUSD: nil, statusBarHint: nil, progress: [reading],
                          reusedAt: reused ? Date(timeIntervalSince1970: 60) : nil, note: "Synthetic",
                          quotaSourceLabel: reused ? nil : LocalQuota.claudeLabel)
            ])
            for mode in [QuotaAppearance.light, .dark] {
                detail.update(snapshot: received, appearance: mode)
                let views = detail.popover.contentViewController?.view.subviews ?? []
                let labels = views.compactMap { ($0 as? NSTextField)?.stringValue }
                let track = views.compactMap { $0 as? QuotaRailTrack }.first
                check(labels.contains("89%") && !labels.contains { $0.hasPrefix("≈") },
                      "plain percentage for local and reused quota")
                check(track?.progressColor == track?.accent && track?.fraction == 0.89,
                      "provider accent for valid local and reused quota")
                check(labels.contains { reused ? $0.hasPrefix("沿用 ") : $0 == LocalQuota.claudeLabel },
                      "source remains clear without a percentage prefix")
            }
        }
        detail.update(snapshot: snapshot, appearance: .light, selectedMetricLabel: orderedClaude.last)
        check(buttons().last?.accessibilityValue() as? String == "已选为浮条指标", "selection-only update refreshes checkmark")
        detail.update(snapshot: nil, appearance: .light, selectedMetricLabel: orderedClaude.last)
        check(buttons().isEmpty, "missing readings have no selectable rows")
        detail.provider = .codex
        detail.update(snapshot: snapshot, appearance: .light, selectedMetricLabel: codexLabel)
        check(buttons().count == 1, "Codex rail remains weekly-only")
        buttons().first?.performClick(nil)
        check(clicked.last?.0 == .codex && clicked.last?.1 == codexLabel, "Codex rail dispatches its weekly label")
        return failures
    }

    init(selectMetric: ((QuotaRailProvider, String) -> Void)? = nil) {
        self.selectMetric = selectMetric
        super.init()
        // The nonactivating rail may not get AppKit's transient close in
        // another app. Keep the anchor's ordinary click toggle authoritative.
        popover.behavior = .applicationDefined
        popover.delegate = self
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = NSView(frame: .zero)
        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            guard let self, self.popover.isShown, self.appearance == .system else { return }
            self.popover.appearance = NSApp.effectiveAppearance
        }
    }

    func open(_ provider: QuotaRailProvider, snapshot: Snapshot?, appearance: QuotaAppearance,
              from rect: NSRect, in view: NSView, edge: NSRectEdge, selectedMetricLabel: String? = nil) {
        if popover.isShown {
            let wasSameProvider = self.provider == provider
            close()
            if wasSameProvider { return }
        }
        self.provider = provider
        // An app may have been installed or replaced since the previous open.
        rendered = nil
        update(snapshot: snapshot, appearance: appearance, selectedMetricLabel: selectedMetricLabel)
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.show(relativeTo: rect, of: view, preferredEdge: edge)
        dismissal.start(popover: popover, anchor: view, anchorRect: rect)
    }

    func close() {
        dismissal.stop()
        guard popover.isShown else { return }
        popover.animates = false
        popover.close()
    }

    func popoverDidClose(_ notification: Notification) {
        if !popover.isShown { dismissal.stop() }
    }

    func update(snapshot: Snapshot?, appearance: QuotaAppearance, selectedMetricLabel: String? = nil) {
        guard let provider else { return }
        let metrics = provider.metrics(in: snapshot)
        let source = snapshot?.cards.first { $0.provider == provider.key }
        let reusedAt = source?.reusedAt
        let stale = reusedAt != nil
        let badge = source?.quotaSourceLabel ?? reusedAt.map { "沿用 \(Formatters.clock($0))" }
            ?? (metrics.isEmpty ? "未读取" : "订阅额度")
        self.appearance = appearance
        popover.appearance = appearance.override ?? NSApp.effectiveAppearance
        let credits = provider == .codex ? source?.codexCreditsText : nil
        let promoted = provider == .codex && source?.codexCreditsTakeover != nil
        let key = RenderKey(provider: provider, stale: stale, sourceBadge: badge, selectedMetricLabel: selectedMetricLabel,
                            credits: credits, creditsPromoted: promoted, readings: metrics.map {
            [$0.label, String($0.clampedPercent), $0.detail ?? ""]
        })
        // Refresh state can arrive repeatedly without newer quota data.
        guard rendered != key else { return }
        rendered = key
        let height = CGFloat(65 + max(1, metrics.count) * 58 + (credits == nil || promoted ? 0 : 29))
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 262, height: height))
        let icon = NSImageView()
        provider.configureIcon(icon)
        icon.frame = NSRect(x: 16, y: height - 37, width: 18, height: 18)
        view.addSubview(icon)
        addText(provider.name, x: 44, y: height - 39, width: 116, size: 16, weight: .semibold, to: view)
        addText(badge, x: 158, y: height - 38, width: 88, size: 10,
                color: .secondaryLabelColor, alignment: .right, to: view)
        if metrics.isEmpty {
            addText(credits == nil ? "暂无可显示的额度" : "周额度未读到", x: 16, y: height - 81, width: 230, size: 13,
                    color: .secondaryLabelColor, to: view)
        }
        if let credits, !promoted {
            addText("额外额度", x: 16, y: 14, width: 66, size: 11, color: .secondaryLabelColor, to: view)
            addText(credits, x: 82, y: 14, width: 164, size: 12, weight: .semibold, alignment: .right, to: view)
        }
        for (index, metric) in metrics.enumerated() {
            let y = height - 75 - CGFloat(index * 58)
            if promoted, metric.label == CodexStatusMetric.weekly.label, let credits {
                // A credit balance has no subscription progress track or
                // selectable period. Preserve reset information separately.
                addText("额外额度", x: 16, y: y, width: 66, size: 12, weight: .medium, to: view)
                addText(credits, x: 82, y: y, width: 164, size: 13, weight: .semibold, alignment: .right, to: view)
                let context = ["周额度已用尽", metric.detail].compactMap { $0 }.filter { !$0.isEmpty }
                addText(context.joined(separator: " · "), x: 16, y: y - 29, width: 230, size: 10,
                        color: .secondaryLabelColor, to: view)
                continue
            }
            let title: String
            switch metric.label {
            case ClaudeStatusMetric.currentSession.label: title = "当前会话"
            case ClaudeStatusMetric.allModels.label: title = "本周 · 所有模型"
            default: title = metric.label
            }
            let selected = metric.label == selectedMetricLabel
            if selected {
                let mark = NSImageView(frame: NSRect(x: 164, y: y + 4, width: 12, height: 12))
                mark.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
                mark.contentTintColor = provider.accent
                mark.setAccessibilityElement(false)
                view.addSubview(mark)
            }
            let selectable = selectMetric != nil
            addText(title, x: 16, y: y, width: selected ? 143 : 157, size: 12, weight: .medium,
                    accessible: !selectable, to: view)
            let value = "\(Formatters.percentCompact(metric.clampedPercent))%"
            addText(value, x: 178, y: y, width: 68, size: 13, weight: .semibold,
                    alignment: .right, accessible: !selectable, to: view)
            let track = QuotaRailTrack(frame: NSRect(x: 16, y: y - 9, width: 230, height: 3))
            track.fraction = metric.clampedPercent / 100
            track.accent = provider.accent
            track.setAccessibilityElement(false)
            view.addSubview(track)
            if let reset = metric.detail, !reset.isEmpty {
                addText(reset, x: 16, y: y - 33, width: 230, size: 10, color: .secondaryLabelColor,
                        accessible: !selectable, to: view)
            }
            if let selectMetric {
                // The button sits above all visual elements in the row, so
                // text, meter and reset all route to the same native action.
                let button = QuotaSurfaceButton("", icon: "") { selectMetric(provider, metric.label) }
                button.frame = NSRect(x: 12, y: y - 36, width: 238, height: 56)
                button.isBordered = false
                button.imagePosition = .noImage
                let command = "将\(title)设为\(provider.name)浮条指标"
                var spoken = [command, stale ? "\(badge) 的成功值 \(value)" : value]
                if let reset = metric.detail, !reset.isEmpty { spoken.append(reset) }
                button.toolTip = spoken.joined(separator: "，")
                button.setAccessibilityLabel(spoken.joined(separator: "，"))
                button.setAccessibilityValue(selected ? "已选为浮条指标" : "未选为浮条指标")
                view.addSubview(button)
            }
        }
        if let current = popover.contentViewController?.view,
           current.frame.size == view.frame.size {
            current.subviews = view.subviews
        } else {
            popover.contentViewController?.view = view
        }
        popover.contentSize = view.frame.size
    }

    private func addText(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat, size: CGFloat,
                         weight: NSFont.Weight = .regular, color: NSColor = .labelColor,
                         alignment: NSTextAlignment = .left, accessible: Bool = true, to view: NSView) {
        let label = NSTextField(labelWithString: text)
        label.frame = NSRect(x: x, y: y, width: width, height: 20)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.alignment = alignment
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = text
        label.setAccessibilityElement(accessible)
        view.addSubview(label)
    }
}
