import AppKit
import ApplicationServices

/// The source pane lives inside Settings, including on first launch.
/// Discovery, permission and successful readings are separate states.
final class QuotaSetupWindow {
    static let tabTitle = L("setup.sources")
    enum DesktopProvider: String, CaseIterable {
        case antigravity = "Antigravity"
        case deepSeek = "DeepSeek Harness"
        case kimi = "Kimi Work"

        var bundleID: String {
            switch self {
            case .antigravity: return AntigravityQuota.bundleID
            case .deepSeek: return "com.deepseek.dsh"
            case .kimi: return "com.moonshot.kimichat"
            }
        }

        var appURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }

        /// Launch Services discovery is read-only and never opens an app.
        static func installed(resolve: (String) -> URL? = {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }) -> Set<Self> {
            Set(allCases.filter { resolve($0.bundleID) != nil })
        }

        func availability(in installed: Set<Self>) -> String {
            installed.contains(self) ? L("setup.installed") : L("common.notDetected")
        }

        var connectionNote: String {
            switch self {
            case .antigravity:
                return L("setup.antigravityGuide")
            case .deepSeek:
                return L("setup.dshGuide")
            case .kimi:
                return L("setup.kimiGuide")
            }
        }

        var reference: URL {
            switch self {
            case .antigravity: return URL(string: "https://antigravity.google/docs/cli/commands/usage")!
            case .deepSeek: return URL(string: "https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/client/ui-settings-account/README.zh.md")!
            case .kimi: return URL(string: "https://www.kimi.com/membership/subscription?tab=quota")!
            }
        }
    }

    static let shownKey = "quotaSetupShown"
    private weak var host: QuotaSettingsWindow?
    private let claude = NSTextField(labelWithString: "")
    private let codex = NSTextField(labelWithString: "")
    private var desktopRows: [(DesktopProvider, NSTextField)] = []
    private var validate: NSButton?
    private var antigravityRead: NSButton?
    private var antigravityOpen: NSButton?
    private var antigravityDesktop: NSButton?
    private var accessibilityOpen: NSButton?
    private var requestAccess: NSButton?
    private var copyPath: NSButton?
    private var antigravityHint: NSTextField?
    private var checkStatus: NSTextField?
    /// v1.1.1「后台主动刷新 Claude 额度」复选框（默认关闭）。
    private(set) var claudeBackground: NSButton?

    init(host: QuotaSettingsWindow, verify: @escaping () -> Void,
         readAntigravity: @escaping () -> Void = {},
         readAntigravityDesktop: (() -> Void)? = nil,
         openAccessibility: @escaping () -> Void = QuotaSetupWindow.openAccessibilitySettings,
         showGuide: @escaping () -> Void = {},
         claudeBackgroundEnabled: Bool = ClaudeOAuthQuota.isEnabled(),
         setClaudeBackground: @escaping (Bool) -> Void = { _ in }) {
        self.host = host
        host.buildTab(Self.tabTitle) {
            host.section(L("setup.local"))
            validate = host.shortcuts([(L("setup.detect"), verify), (L("setup.guide"), showGuide)]).first
            checkStatus = host.addHint(L("setup.existing"))
            host.addLine(claude)
            host.addLine(codex)
            // 单行原生复选框：不加额外说明段落，保证 560×660 设置窗口在中英文下都不溢出；
            // 标题不含"网页 / 登录"与技术术语（自测逐项核对）。说明并入下一行 setup.localHint。
            claudeBackground = host.toggle(L("setup.claudeBackground"), enabled: claudeBackgroundEnabled,
                                           onChange: setClaudeBackground)
            host.addHint(L("setup.localHint"))
            host.section(L("setup.other"))
            for provider in DesktopProvider.allCases {
                let status = NSTextField(labelWithString: "")
                let button = host.statusRow(title: provider.rawValue, status: status,
                                            action: provider == .antigravity ? L("setup.readQuota") : L("setup.showInfo")) { [weak self] in
                    if provider == .antigravity { readAntigravity() }
                    else { self?.showConnectionNote(for: provider) }
                }
                desktopRows.append((provider, status))
                if provider == .antigravity {
                    antigravityRead = button
                    let actions = host.shortcuts([
                        (L("setup.request"), Self.requestAccessibilityPermission),
                        (L("setup.accessibility"), openAccessibility),
                        (L("setup.copyApp"), Self.copyAppPath)
                    ])
                    requestAccess = actions[0]
                    accessibilityOpen = actions[1]
                    copyPath = actions[2]
                    var desktopActions: [(String, () -> Void)] = [(L("common.openAntigravity"), Self.openAntigravity)]
                    if let readAntigravityDesktop { desktopActions.append((L("setup.manual"), readAntigravityDesktop)) }
                    let buttons = host.shortcuts(desktopActions)
                    antigravityOpen = buttons.first
                    antigravityDesktop = buttons.dropFirst().first
                    antigravityHint = host.addHint(provider.connectionNote)
                }
            }
            host.addHint(L("setup.otherHint"))
        }
    }

    static func shouldShow(configExists: Bool, wasShown: Bool) -> Bool { !configExists && !wasShown }

    static func quotaStatus(for provider: String, in snapshot: Snapshot?) -> String {
        guard let card = snapshot?.cards.first(where: { $0.provider == provider }) else { return L("setup.unverified") }
        if let local = card.quotaSourceLabel {
            return card.progress.isEmpty && card.codexCreditsBalance == nil ? L("setup.noLocal") : (QuotaDisplay.source(card) ?? local)
        }
        if card.confirmedAt != nil, !card.progress.isEmpty { return L("setup.read") }
        if card.note != nil, !card.progress.isEmpty { return L("setup.reused") }
        return L("setup.noQuota")
    }

    func update(snapshot: Snapshot?, checking: Bool, installed: Set<DesktopProvider>, trusted: Bool,
                readingAntigravity: Bool = false, antigravityFailure: AntigravityQuota.Failure? = nil,
                batchResult: String? = nil, cliAvailable: Bool = false) {
        claude.stringValue = L("setup.providerStatus", "Claude", Self.quotaStatus(for: QuotaRailProvider.claude.key, in: snapshot))
        codex.stringValue = L("setup.providerStatus", "Codex", Self.quotaStatus(for: QuotaRailProvider.codex.key, in: snapshot))
        validate?.title = checking ? L("common.checking") : L("setup.detect")
        validate?.isEnabled = !checking && !readingAntigravity
        checkStatus?.stringValue = checking ? L("setup.reading") :
            (batchResult ?? L("setup.existing"))
        let hasAntigravity = installed.contains(.antigravity)
        let hasSource = hasAntigravity || cliAvailable
        antigravityOpen?.isEnabled = hasAntigravity
        antigravityRead?.isEnabled = hasSource && !checking && !readingAntigravity
        antigravityDesktop?.isEnabled = hasAntigravity && !checking && !readingAntigravity
        for button in [accessibilityOpen, requestAccess, copyPath] {
            button?.isHidden = cliAvailable && antigravityFailure != .permission
            button?.isEnabled = hasAntigravity && !trusted
        }
        let reading = AntigravityQuota.card(in: snapshot)
        for (provider, status) in desktopRows {
            guard provider == .antigravity && hasSource else {
                status.stringValue = provider.availability(in: installed)
                continue
            }
            status.stringValue = readingAntigravity ? L("common.reading") :
                reading.map(QuotaDisplay.headline) ?? (antigravityFailure != nil ? L("setup.noResult") : L("setup.waiting"))
        }
        let guide = DesktopProvider.antigravity.connectionNote
        if !hasSource {
            antigravityHint?.stringValue = L("setup.cliHint")
        } else if !trusted && antigravityFailure == .permission {
            antigravityHint?.stringValue = L("setup.permissionHint")
        } else if let failure = antigravityFailure {
            antigravityHint?.stringValue = QuotaDisplay.antigravityError(failure) + " " + guide
        } else if let reading {
            antigravityHint?.stringValue = reading.progress.map { "\(QuotaDisplay.metric($0.label)) \($0.valueText)" }.joined(separator: "　")
                + "\n" + guide
        } else {
            antigravityHint?.stringValue = guide
        }
    }

    /// Route to the pane where the user can review and grant access. Never
    /// manipulate TCC, request a prompt at startup or toggle a permission.
    static func openAccessibilitySettings() {
        let pane = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!
        if !NSWorkspace.shared.open(pane),
           let settings = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.open(settings)
        }
    }

    /// System registration is initiated by the signed app process, not by
    /// Terminal. The asynchronous result cannot be interpreted as approval.
    static func requestAccessibilityPermission() {
        let option = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([option: true] as CFDictionary)
    }

    static func copyAppPath() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(Bundle.main.bundleURL.resolvingSymlinksInPath().path, forType: .string)
    }

    static func openAntigravity() {
        if let url = DesktopProvider.antigravity.appURL { NSWorkspace.shared.open(url) }
    }

    private func showConnectionNote(for provider: DesktopProvider) {
        guard let window = host?.window else { return }
        let alert = NSAlert()
        alert.messageText = L("setup.notConnected", provider.rawValue)
        alert.informativeText = provider.connectionNote
        alert.addButton(withTitle: provider == .kimi ? L("setup.kimiManual") : L("setup.officialInfo"))
        alert.addButton(withTitle: L("common.close"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { NSWorkspace.shared.open(provider.reference) }
        }
    }
}

/// Settings page for the two opt-in sources of this release. Kimi Code is the
/// official CLI's rolling allowance (not Kimi Work credits); the DSH wallet is
/// a default-off local snapshot preview, not a live account connection.
final class KimiDSHSourcePane {
    static let tabTitle = "Kimi Code / DSH"

    struct State: Equatable {
        var kimiConnected = false
        var kimiStatus = L("common.disconnected")
        var kimiPaths: String?
        var kimiBusy = false
        var dshEnabled = false
        var dshPreviewAvailable = false
        var dshStatus = L("setup.desktopRequired")
    }

    private let kimiStatus = NSTextField(labelWithString: "")
    private var kimiPaths: NSTextField?
    private(set) var connect: NSButton?
    private(set) var read: NSButton?
    private(set) var disconnect: NSButton?
    private(set) var wallet: NSButton?
    private(set) var dshToggle: NSButton?
    private let dshStatus = NSTextField(labelWithString: "")
    private(set) var state = State()

    init(host: QuotaSettingsWindow, connectKimi: @escaping () -> Void,
         kimiHelp: @escaping () -> Void, readKimi: @escaping () -> Void,
         disconnectKimi: @escaping () -> Void, setDSH: @escaping (Bool) -> Void, dshEnabled: Bool,
         showDSHGuide: @escaping () -> Void) {
        host.buildTab(Self.tabTitle) {
            host.section(L("setup.kimiSection"))
            kimiStatus.lineBreakMode = .byTruncatingTail
            host.addLine(kimiStatus)
            kimiPaths = host.addHint("")
            let buttons = host.shortcuts([(L("setup.findCLI"), connectKimi), (L("setup.readNow"), readKimi), (L("setup.disconnect"), disconnectKimi)])
            connect = buttons[0]
            connect?.bezelColor = .controlAccentColor
            read = buttons[1]
            disconnect = buttons[2]
            host.shortcuts([(L("setup.installLogin"), kimiHelp)])
            host.addHint(L("setup.trustHint"))
            host.section(L("setup.dshSection"))
            dshStatus.lineBreakMode = .byTruncatingTail
            host.addLine(dshStatus)
            wallet = host.shortcuts([(L("setup.connectWallet"), showDSHGuide)])[0]
            dshToggle = host.toggle(L("setup.preview"), enabled: dshEnabled, onChange: setDSH)
        }
        update(State(dshEnabled: dshEnabled))
    }

    func update(_ state: State) {
        self.state = state
        kimiStatus.stringValue = L("setup.status", state.kimiStatus)
        kimiPaths?.stringValue = state.kimiPaths ?? ""
        kimiPaths?.isHidden = state.kimiPaths == nil
        connect?.title = state.kimiConnected ? L("setup.findAgain") : L("setup.findCLI")
        connect?.isEnabled = !state.kimiBusy
        read?.isEnabled = state.kimiConnected && !state.kimiBusy
        disconnect?.isEnabled = state.kimiConnected || state.kimiBusy
        dshToggle?.state = state.dshEnabled && state.dshPreviewAvailable ? .on : .off
        dshToggle?.isEnabled = state.dshPreviewAvailable
        dshStatus.stringValue = L("setup.status", state.dshStatus)
    }
}
