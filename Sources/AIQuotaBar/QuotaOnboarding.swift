import AppKit

/// The same batch result drives inline settings feedback and first-run next
/// steps. A present client or an earlier cached card is not a successful read.
struct QuotaOnboardingReport: Equatable {
    enum Next: Equatable { case permission, openModels, checkAgain, localSources, finish }
    var codex = false
    var claude = false
    var antigravity = false
    var hasAntigravity = false
    var failure: AntigravityQuota.Failure?

    var count: Int { [codex, claude, antigravity].filter { $0 }.count }
    var summary: String { count == 0 ? L("onboarding.none") : L("onboarding.count", String(count)) }

    func next(trusted: Bool) -> Next {
        if hasAntigravity && !antigravity {
            if !trusted && failure == .permission { return .permission }
            if failure == .permission || failure == .notRunning || failure == .viewUnavailable { return .openModels }
            return .checkAgain
        }
        return codex && claude ? .finish : .localSources
    }

    func detail(trusted: Bool) -> String {
        switch next(trusted: trusted) {
        case .permission: return L("onboarding.permissionDetail")
        case .openModels: return L("onboarding.modelsDetail")
        case .checkAgain:
            if let failure, [.cliUnavailable, .cliInvalid, .cliMissing].contains(failure) {
                return L("onboarding.retryReason", QuotaDisplay.antigravityError(failure))
            }
            return L("onboarding.formatDetail")
        case .localSources:
            if !codex && !claude { return L("onboarding.localBoth") }
            return !codex ? L("onboarding.localCodex") : L("onboarding.localClaude")
        case .finish: return L("onboarding.ready")
        }
    }
}

/// A small native, keyboard-accessible wizard. It does not collect or grant
/// anything itself: all operations use explicit buttons and delegate actions.
@MainActor
final class QuotaOnboarding: NSWindowController, NSWindowDelegate {
    enum Step: Int, CaseIterable {
        case discover, results, finish
        var title: String {
            switch self {
            case .discover: return L("onboarding.discover")
            case .results: return L("onboarding.review")
            case .finish: return L("onboarding.showQuota")
            }
        }
    }
    private(set) var step: Step = .discover
    private var report: QuotaOnboardingReport?
    private var busy = false
    private var trusted = false
    private var content = NSStackView()
    var onCheck: (() -> Void)?
    var onReadDesktop: (() -> Void)?
    var onPermission: (() -> Void)?
    var onSources: (() -> Void)?
    var onDone: (() -> Void)?
    var onClose: (() -> Void)?
    var onFocus: (() -> Void)?

    init(appearance: QuotaAppearance) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 548),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L("onboarding.window")
        window.isReleasedWhenClosed = false
        window.appearance = appearance.override
        window.delegate = self
        window.center()
        render()
    }

    required init?(coder: NSCoder) { nil }
    func windowWillClose(_ notification: Notification) { onClose?() }
    func windowDidBecomeKey(_ notification: Notification) { onFocus?() }

    func update(checking: Bool, trusted: Bool) {
        guard checking != busy || trusted != self.trusted else { return }
        busy = checking
        self.trusted = trusted
        render()
    }

    func receive(_ report: QuotaOnboardingReport, trusted: Bool) {
        self.report = report
        self.trusted = trusted
        busy = false
        if step != .finish { step = .results }
        render()
    }

    private func render() {
        guard let window else { return }
        let root = NSView(frame: NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size))
        window.contentView = root
        content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 14
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 30),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -30),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 27),
            content.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -20)
        ])

        let appIcon = NSImageView(image: NSApplication.shared.applicationIconImage ?? NSImage())
        appIcon.imageScaling = .scaleProportionallyUpOrDown
        appIcon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        appIcon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let mast = NSStackView(views: [appIcon, label("TokenViewer", size: 16, weight: .semibold)])
        mast.alignment = .centerY
        mast.spacing = 10
        content.addArrangedSubview(mast)
        let track = NSStackView()
        track.alignment = .centerY
        track.spacing = 9
        for stage in Step.allCases {
            if stage != .discover {
                let arrow = NSImageView(image: NSImage(systemSymbolName: "arrow.right", accessibilityDescription: nil) ?? NSImage())
                arrow.contentTintColor = .tertiaryLabelColor
                track.addArrangedSubview(arrow)
            }
            let item = label("\(stage.rawValue + 1)  \(stage.title)", size: 12,
                             weight: stage == step ? .semibold : .regular,
                             color: stage == step ? .controlAccentColor : .secondaryLabelColor)
            track.addArrangedSubview(item)
        }
        track.setAccessibilityLabel(L("onboarding.step", String(step.rawValue + 1)))
        content.addArrangedSubview(track)
        let divider = NSBox()
        divider.boxType = .separator
        content.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true

        switch step {
        case .discover:
            title(L("onboarding.connect"))
            body(L("onboarding.privacy"))
            for (name, hint) in [("Codex", L("onboarding.codexHint")),
                                 ("Claude Code", L("onboarding.claudeHint")),
                                 ("Antigravity", L("onboarding.antigravityHint"))] {
                source(name, state: hint, ready: nil)
            }
            footer(primary: busy ? L("common.checking") : L("onboarding.detect"), action: #selector(check),
                   secondary: L("onboarding.skip"), secondaryAction: #selector(advance))
        case .results:
            guard let report else { return }
            title(report.summary)
            source("Codex", state: report.codex ? L("common.connectedRead") : L("common.notFound"), ready: report.codex)
            source("Claude Code", state: report.claude ? L("common.connectedRead") : L("common.notFound"), ready: report.claude)
            let state = report.antigravity ? L("common.connectedRead") : (!report.hasAntigravity ? L("common.notDetected") : L("common.notFound"))
            source("Antigravity", state: state, ready: report.antigravity)
            body(report.detail(trusted: trusted))
            switch report.next(trusted: trusted) {
            case .permission:
                body(L("onboarding.missingApp"))
                buttons([(L("onboarding.openSettings"), #selector(openSettings)), (L("onboarding.copyPath"), #selector(copyPath))])
                footer(primary: L("onboarding.request"), action: #selector(permission),
                       secondary: L("onboarding.later"), secondaryAction: #selector(advance))
            case .openModels:
                buttons([(L("common.openAntigravity"), #selector(openAntigravity))])
                footer(primary: busy ? L("common.checking") : L("onboarding.retry"), action: #selector(readDesktop),
                       secondary: L("common.continue"), secondaryAction: #selector(advance))
            case .checkAgain, .localSources:
                if report.next(trusted: trusted) == .localSources {
                    buttons([(L("onboarding.openSources"), #selector(sources))])
                }
                let retry = report.failure == .ambiguous ? #selector(readDesktop) : #selector(check)
                footer(primary: busy ? L("common.checking") : L("onboarding.retry"), action: retry,
                       secondary: L("common.continue"), secondaryAction: #selector(advance))
            case .finish:
                footer(primary: L("common.continue"), action: #selector(advance))
            }
        case .finish:
            title(L("onboarding.menuTitle"))
            let mark = NSImageView(image: QuotaMenuGlyph.make())
            mark.widthAnchor.constraint(equalToConstant: 30).isActive = true
            mark.heightAnchor.constraint(equalToConstant: 30).isActive = true
            let hint = NSStackView(views: [mark, label(L("onboarding.menuHint"), size: 14, weight: .semibold)])
            hint.alignment = .centerY
            content.addArrangedSubview(hint)
            body((report?.count ?? 0) > 0 ? L("onboarding.successHint") : L("onboarding.emptyHint"))
            footer(primary: L("onboarding.showQuota"), action: #selector(done),
                   secondary: L("onboarding.settingsShortcut"), secondaryAction: #selector(sources))
        }
        root.layoutSubtreeIfNeeded()
    }

    private func title(_ value: String) {
        content.addArrangedSubview(label(value, size: 25, weight: .semibold))
    }

    private func body(_ value: String) {
        let text = NSTextField(wrappingLabelWithString: value)
        text.font = .systemFont(ofSize: 13)
        text.textColor = .secondaryLabelColor
        text.preferredMaxLayoutWidth = 452
        content.addArrangedSubview(text)
    }

    private func source(_ name: String, state: String, ready: Bool?) {
        let symbol = ready.map { $0 ? "checkmark.circle.fill" : "circle.dashed" } ?? "circle"
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = ready == true ? .systemGreen : .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let source = label(name, size: 13, weight: .semibold)
        source.widthAnchor.constraint(equalToConstant: 122).isActive = true
        let row = NSStackView(views: [icon, source, label(state, size: 12, color: .secondaryLabelColor)])
        row.alignment = .centerY
        row.spacing = 10
        content.addArrangedSubview(row)
    }

    private func label(_ string: String, size: CGFloat, weight: NSFont.Weight = .regular,
                       color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: string)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        return field
    }

    private func command(_ text: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: text, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    private func buttons(_ pairs: [(String, Selector)]) {
        let row = NSStackView(views: pairs.map { command($0.0, $0.1) })
        row.spacing = 8
        content.addArrangedSubview(row)
    }

    private func footer(primary: String, action: Selector, secondary: String? = nil, secondaryAction: Selector? = nil) {
        let lead = command(primary, action)
        lead.keyEquivalent = "\r"
        lead.isEnabled = !busy || step == .finish
        let row = NSStackView(views: [lead])
        row.spacing = 10
        if let secondary, let secondaryAction { row.addArrangedSubview(command(secondary, secondaryAction)) }
        content.addArrangedSubview(row)
    }

    @objc private func check() { onCheck?() }
    @objc private func readDesktop() { onReadDesktop?() }
    @objc private func advance() { step = .finish; render() }
    @objc private func permission() { onPermission?() }
    @objc private func openSettings() { QuotaSetupWindow.openAccessibilitySettings() }
    @objc private func copyPath() {
        QuotaSetupWindow.copyAppPath()
        if let button = content.arrangedSubviews.flatMap(\.subviews).compactMap({ $0 as? NSButton })
            .first(where: { $0.action == #selector(copyPath) }) { button.title = L("onboarding.copiedPath") }
    }
    @objc private func openAntigravity() { QuotaSetupWindow.openAntigravity() }
    @objc private func sources() { close(); onSources?() }
    @objc private func done() { close(); onDone?() }
}
