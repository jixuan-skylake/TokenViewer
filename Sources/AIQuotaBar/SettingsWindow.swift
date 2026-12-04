import AppKit

/// A nil override lets AppKit follow live system changes. Keep the override
/// off NSApplication so the status item and native menu chrome match macOS.
enum QuotaAppearance: String, CaseIterable {
    case system, light, dark

    static let preferenceKey = "quotaAppearance"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .system
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preferenceKey)
    }

    var title: String {
        switch self {
        case .system: return L("settings.system")
        case .light: return L("settings.light")
        case .dark: return L("settings.dark")
        }
    }

    var override: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Three bounded sizes let the rail expand without unreadable or clipped values.
enum QuotaRailTextSize: Int, CaseIterable {
    case compact = 12
    case standard = 14
    case large = 16

    static let key = "quotaRailTextSize"
    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.integer(forKey: key)) ?? .standard
    }
    var title: String { "\(rawValue) pt" }
}

enum QuotaRailRingWeight: Int, CaseIterable {
    case thin = 2
    case standard = 4
    case thick = 6

    static let key = "quotaRailRingWeight"
    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.integer(forKey: key)) ?? .standard
    }
    var title: String { "\(rawValue) pt" }
}

/// Native settings controls edit the same preference setters as the previous
/// menu. The window is retained so appearance changes never replace its views,
/// reset focus, or require reopening it.
class QuotaSettingsWindow: NSWindowController, NSWindowDelegate {
    private var choices: [ObjectIdentifier: (Int) -> Void] = [:]
    private var commands: [ObjectIdentifier: () -> Void] = [:]
    private let tabs = NSTabView()
    private var content = NSStackView()
    var onClose: (() -> Void)?
    var onFocus: (() -> Void)?

    init(title: String = L("settings.window", appName), size: NSSize = NSSize(width: 480, height: 474)) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = tabs
        window.delegate = self
        content = addTab(L("settings.general"))
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    /// Populate a second native page using the same control builders. Existing
    /// controls and their callbacks remain attached to the original page.
    func buildTab(_ title: String, _ build: () -> Void) {
        let previous = content
        content = addTab(title)
        build()
        content = previous
    }

    var selectedTab: String? { tabs.selectedTabViewItem?.label }

    func selectTab(_ title: String) {
        if let tab = tabs.tabViewItems.first(where: { $0.label == title }) { tabs.selectTabViewItem(tab) }
    }

    func windowWillClose(_ notification: Notification) { onClose?() }
    func windowDidBecomeKey(_ notification: Notification) { onFocus?() }

    private func addTab(_ title: String) -> NSStackView {
        let page = NSTabViewItem(identifier: title)
        page.label = title
        let container = NSView()
        page.view = container
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -22),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -14)
        ])
        tabs.addTabViewItem(page)
        return stack
    }

    func section(_ title: String) {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        content.addArrangedSubview(label)
    }

    @discardableResult
    func picker<Value: Equatable>(
        _ title: String, values: [Value], selected: Value,
        label: (Value) -> String, onChange: @escaping (Value) -> Void
    ) -> NSPopUpButton {
        let field = NSTextField(labelWithString: title)
        field.widthAnchor.constraint(equalToConstant: 150).isActive = true
        let control = NSPopUpButton(frame: .zero, pullsDown: false)
        control.addItems(withTitles: values.map(label))
        if let index = values.firstIndex(of: selected) { control.selectItem(at: index) }
        control.setAccessibilityLabel(title)
        control.target = self
        control.action = #selector(changePicker(_:))
        choices[ObjectIdentifier(control)] = { index in
            guard values.indices.contains(index) else { return }
            onChange(values[index])
        }
        let row = NSStackView(views: [field, control])
        row.alignment = .centerY
        row.spacing = 10
        content.addArrangedSubview(row)
        return control
    }

    /// Edit the popover ranking independently of the rail and status item.
    /// Keep the moved provider selected and notify the caller only after saving.
    func providerOrder(defaults: UserDefaults = .standard, onChange: @escaping () -> Void) {
        let title = L("settings.quotaOrder")
        let label = NSTextField(labelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 150).isActive = true
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.widthAnchor.constraint(equalToConstant: 154).isActive = true
        picker.setAccessibilityLabel(title)
        picker.target = self
        picker.action = #selector(changePicker(_:))

        func arrow(_ symbol: String, title: String) -> NSButton {
            let button = NSButton(title: "", target: self, action: #selector(runCommand(_:)))
            button.bezelStyle = .rounded
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.widthAnchor.constraint(equalToConstant: 29).isActive = true
            button.toolTip = title
            button.setAccessibilityLabel(title)
            return button
        }
        let up = arrow("arrow.up", title: L("settings.moveUp"))
        let down = arrow("arrow.down", title: L("settings.moveDown"))
        let reset = NSButton(title: L("settings.reset"), target: self, action: #selector(runCommand(_:)))
        reset.bezelStyle = .rounded
        reset.setAccessibilityLabel(L("settings.resetOrder"))

        var order = QuotaProviderOrder.load(from: defaults)
        func updateButtons(_ index: Int) {
            up.isEnabled = index > 0
            down.isEnabled = index >= 0 && index < order.providers.count - 1
            reset.isEnabled = defaults.object(forKey: QuotaProviderOrder.preferenceKey) != nil
        }
        func render(selecting provider: QuotaProvider) {
            picker.removeAllItems()
            picker.addItems(withTitles: order.providers.enumerated().map { "\($0.offset + 1). \($0.element.title)" })
            let index = order.providers.firstIndex(of: provider) ?? 0
            picker.selectItem(at: index)
            updateButtons(index)
        }
        func move(by offset: Int) {
            let index = picker.indexOfSelectedItem
            guard order.providers.indices.contains(index) else { return }
            let provider = order.providers[index]
            guard order.move(provider, by: offset) else { return }
            order.save(to: defaults)
            render(selecting: provider)
            onChange()
        }
        choices[ObjectIdentifier(picker)] = updateButtons
        commands[ObjectIdentifier(up)] = { move(by: -1) }
        commands[ObjectIdentifier(down)] = { move(by: 1) }
        commands[ObjectIdentifier(reset)] = {
            QuotaProviderOrder.reset(in: defaults)
            order = QuotaProviderOrder.load(from: defaults)
            render(selecting: .claude)
            onChange()
        }
        render(selecting: order.providers[0])
        let row = NSStackView(views: [label, picker, up, down, reset])
        row.alignment = .centerY
        row.spacing = 5
        content.addArrangedSubview(row)
    }

    /// Exercise the menu and native actions without presenting a settings window.
    static func providerOrderSelfTest(defaults: UserDefaults) -> [String] {
        let controller = QuotaSettingsWindow()
        var callbacks: [[QuotaProvider]] = []
        controller.providerOrder(defaults: defaults) {
            callbacks.append(QuotaProviderOrder.load(from: defaults).providers)
        }
        guard let row = controller.content.arrangedSubviews.last as? NSStackView,
              row.arrangedSubviews.count == 5,
              let picker = row.arrangedSubviews[1] as? NSPopUpButton,
              let up = row.arrangedSubviews[2] as? NSButton,
              let down = row.arrangedSubviews[3] as? NSButton,
              let reset = row.arrangedSubviews[4] as? NSButton else {
            return ["settings ranking controls"]
        }
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if !condition { failures.append(name) }
        }
        check(picker.itemTitles.count == QuotaProvider.allCases.count && !up.isEnabled && down.isEnabled && !reset.isEnabled,
              "initial settings controls")
        picker.selectItem(at: 1)
        controller.changePicker(picker)
        check(up.isEnabled && callbacks.isEmpty, "selecting a settings row does not save")
        up.performClick(nil)
        check(picker.indexOfSelectedItem == 0 && picker.titleOfSelectedItem == "1. Codex" && !up.isEnabled &&
              callbacks.count == 1 && callbacks.last?.first == .codex, "settings promotion saves before callback")
        down.performClick(nil)
        check(picker.indexOfSelectedItem == 1 && callbacks.count == 2 &&
              callbacks.last == QuotaProvider.allCases, "settings demotion keeps provider selected")
        picker.selectItem(at: QuotaProvider.allCases.count - 1)
        controller.changePicker(picker)
        check(up.isEnabled && !down.isEnabled, "last provider cannot move down")
        reset.performClick(nil)
        check(picker.indexOfSelectedItem == 0 && !reset.isEnabled && callbacks.count == 3 &&
              defaults.object(forKey: QuotaProviderOrder.preferenceKey) == nil, "settings reset clears the preference")
        return failures
    }

    @discardableResult
    func toggle(_ title: String, enabled: Bool, onChange: @escaping (Bool) -> Void) -> NSButton {
        let control = NSButton(checkboxWithTitle: title, target: self, action: #selector(changeToggle(_:)))
        control.state = enabled ? .on : .off
        choices[ObjectIdentifier(control)] = { onChange($0 == 1) }
        content.addArrangedSubview(control)
        return control
    }

    @discardableResult
    func shortcuts(_ items: [(String, () -> Void)]) -> [NSButton] {
        let buttons = items.map { makeCommand($0.0, action: $0.1) }
        let row = NSStackView(views: buttons)
        row.spacing = 8
        content.addArrangedSubview(row)
        return buttons
    }

    func addLine(_ field: NSTextField) {
        field.textColor = .secondaryLabelColor
        content.addArrangedSubview(field)
    }

    @discardableResult
    func addHint(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 11)
        field.preferredMaxLayoutWidth = 472
        addLine(field)
        return field
    }

    @discardableResult
    func statusRow(title: String, status: NSTextField, action: String, onClick: @escaping () -> Void) -> NSButton {
        let name = NSTextField(labelWithString: title)
        name.widthAnchor.constraint(equalToConstant: 140).isActive = true
        status.widthAnchor.constraint(equalToConstant: 152).isActive = true
        status.textColor = .secondaryLabelColor
        let button = makeCommand(action, action: onClick)
        button.setAccessibilityLabel("\(action) · \(title)")
        let row = NSStackView(views: [name, status, button])
        row.alignment = .centerY
        row.spacing = 10
        content.addArrangedSubview(row)
        return button
    }

    private func makeCommand(_ title: String, action: @escaping () -> Void) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(runCommand(_:)))
        button.bezelStyle = .rounded
        commands[ObjectIdentifier(button)] = action
        return button
    }

    /// Keep progress and the installed version in a stable row; both entry
    /// points share the same in-flight request in AppDelegate.
    func updateRow(version: String, onCheck: @escaping () -> Void) -> NSButton {
        let label = NSTextField(labelWithString: L("settings.version", version))
        label.textColor = .secondaryLabelColor
        let button = NSButton(title: L("common.checkUpdate"), target: self, action: #selector(runCommand(_:)))
        button.bezelStyle = .rounded
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 112).isActive = true
        commands[ObjectIdentifier(button)] = onCheck
        let row = NSStackView(views: [label, button])
        row.alignment = .centerY
        row.spacing = 12
        content.addArrangedSubview(row)
        return button
    }

    @objc private func changePicker(_ sender: NSPopUpButton) {
        choices[ObjectIdentifier(sender)]?(sender.indexOfSelectedItem)
    }

    @objc private func changeToggle(_ sender: NSButton) {
        choices[ObjectIdentifier(sender)]?(sender.state == .on ? 1 : 0)
    }

    @objc private func runCommand(_ sender: NSButton) {
        commands[ObjectIdentifier(sender)]?()
    }
}
