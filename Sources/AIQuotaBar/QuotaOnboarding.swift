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
    var summary: String { count == 0 ? "这次还没读到可用额度" : "已读到 \(count) 个额度来源" }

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
        case .permission: return "桌面读取尚未获得当前进程的授权。官方 Antigravity CLI 不需要这项权限。"
        case .openModels: return "打开 Antigravity → 设置 → 驱动模型，保留该页面，再回来重新检测。"
        case .checkAgain:
            if let failure, [.cliUnavailable, .cliInvalid, .cliMissing].contains(failure) {
                return failure.rawValue + "，再点重新检测。"
            }
            return "额度格式未能识别，确认驱动模型页显示额度后再试。"
        case .localSources:
            if !codex && !claude { return "先登录 Codex，或在已有本机上报的 Claude Code 会话里查看额度，再重新检测。" }
            return !codex ? "先在 Codex 客户端登录，然后回这里重新检测。" : "Claude Code 本机上报尚无可用读数。先在已配置上报的 Claude Code 会话里查看额度，再回来检测。"
        case .finish: return "已就绪。点菜单栏里的 TokenViewer 图标即可查看额度。"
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
            case .discover: return "检测"
            case .results: return "确认来源"
            case .finish: return "查看额度"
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
        window.title = "TokenViewer 快速设置"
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
        track.setAccessibilityLabel("第 \(step.rawValue + 1) 步，共 3 步")
        content.addArrangedSubview(track)
        let divider = NSBox()
        divider.boxType = .separator
        content.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true

        switch step {
        case .discover:
            title("连接你的额度")
            body("使用客户端已有的登录，TokenViewer 不要求密码。Antigravity 优先走官方 CLI，不需要辅助功能；只有手动读取桌面页面才需要授权。")
            for (name, hint) in [("Codex", "使用客户端内已有的登录。"),
                                 ("Claude Code", "使用已有的本机额度上报。"),
                                 ("Antigravity", "使用官方 CLI 已有的登录。")] {
                source(name, state: hint, ready: nil)
            }
            footer(primary: busy ? "正在检测…" : "检测本机来源", action: #selector(check),
                   secondary: "暂时跳过", secondaryAction: #selector(advance))
        case .results:
            guard let report else { return }
            title(report.summary)
            source("Codex", state: report.codex ? "已读到" : "未读到", ready: report.codex)
            source("Claude Code", state: report.claude ? "已读到" : "未读到", ready: report.claude)
            let state = report.antigravity ? "已读到" : (!report.hasAntigravity ? "未检测到" : "未读到")
            source("Antigravity", state: state, ready: report.antigravity)
            body(report.detail(trusted: trusted))
            switch report.next(trusted: trusted) {
            case .permission:
                body("列表没有 TokenViewer？点「＋」，按 ⌘⇧G，粘贴当前 App 路径并选中整个应用。")
                buttons([("打开系统设置", #selector(openSettings)), ("复制当前 App 路径", #selector(copyPath))])
                footer(primary: "请求辅助功能授权…", action: #selector(permission),
                       secondary: "稍后设置", secondaryAction: #selector(advance))
            case .openModels:
                buttons([("打开 Antigravity", #selector(openAntigravity))])
                footer(primary: busy ? "正在检测…" : "重新检测", action: #selector(readDesktop),
                       secondary: "继续", secondaryAction: #selector(advance))
            case .checkAgain, .localSources:
                if report.next(trusted: trusted) == .localSources {
                    buttons([("打开额度来源设置", #selector(sources))])
                }
                let retry = report.failure == .ambiguous ? #selector(readDesktop) : #selector(check)
                footer(primary: busy ? "正在检测…" : "重新检测", action: retry,
                       secondary: "继续", secondaryAction: #selector(advance))
            case .finish:
                footer(primary: "继续", action: #selector(advance))
            }
        case .finish:
            title("从菜单栏查看额度")
            let mark = NSImageView(image: QuotaMenuGlyph.make())
            mark.widthAnchor.constraint(equalToConstant: 30).isActive = true
            mark.heightAnchor.constraint(equalToConstant: 30).isActive = true
            let hint = NSStackView(views: [mark, label("→  点击菜单栏里的 TokenViewer 图标", size: 14, weight: .semibold)])
            hint.alignment = .centerY
            content.addArrangedSubview(hint)
            body((report?.count ?? 0) > 0 ? "已读到的额度会显示在这里。其余来源可随时补接。" : "即使暂时没有额度，也可以先使用。之后在额度来源里重新检测。")
            footer(primary: "查看额度", action: #selector(done),
                   secondary: "额度来源设置", secondaryAction: #selector(sources))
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
            .first(where: { $0.action == #selector(copyPath) }) { button.title = "已复制当前 App 路径" }
    }
    @objc private func openAntigravity() { QuotaSetupWindow.openAntigravity() }
    @objc private func sources() { close(); onSources?() }
    @objc private func done() { close(); onDone?() }
}
