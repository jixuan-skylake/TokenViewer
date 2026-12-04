import AppKit
import ApplicationServices

/// The source pane lives inside Settings, including on first launch.
/// Discovery, permission and successful readings are separate states.
final class QuotaSetupWindow {
    static let tabTitle = "额度来源"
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
            installed.contains(self) ? "已安装 · 未接入" : "未检测到"
        }

        var connectionNote: String {
            switch self {
            case .antigravity:
                return "已登录的官方 CLI 可后台刷新，无需辅助功能。未安装 CLI 时，可在 Antigravity 打开「设置 → 驱动模型」后手动读取。"
            case .deepSeek:
                return "在 DeepSeek Harness 的「设置 → 账户」查看官方账号钱包；自定义 API 的余额取决于对应供应商。本版不会把 API 钱包冒作 Harness 限额。已登录账号的钱包可通过实验扩展读取，见「Kimi Code / DSH」页。"
            case .kimi:
                return "Kimi Work 使用共享会员积分池。Kimi Code 的滚动限额不是 Work 的积分余额。本版尚未接入会员积分；Kimi Code 额度可在「Kimi Code / DSH」页单独连接。"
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

    init(host: QuotaSettingsWindow, verify: @escaping () -> Void,
         readAntigravity: @escaping () -> Void = {},
         readAntigravityDesktop: (() -> Void)? = nil,
         openAccessibility: @escaping () -> Void = QuotaSetupWindow.openAccessibilitySettings,
         showGuide: @escaping () -> Void = {}) {
        self.host = host
        host.buildTab(Self.tabTitle) {
            host.section("本机额度")
            validate = host.shortcuts([("一键检测并接入", verify), ("新手引导…", showGuide)]).first
            checkStatus = host.addHint("优先使用本机已有连接，不会自动登录或开启权限。")
            host.addLine(claude)
            host.addLine(codex)
            host.addHint("Codex 使用官方客户端内的登录；Claude 使用已配置的 Claude Code 本机上报。TokenViewer 不要求你交出密码，也不会读网页。")
            host.section("其他客户端")
            for provider in DesktopProvider.allCases {
                let status = NSTextField(labelWithString: "")
                let button = host.statusRow(title: provider.rawValue, status: status,
                                            action: provider == .antigravity ? "读取额度" : "查看说明") { [weak self] in
                    if provider == .antigravity { readAntigravity() }
                    else { self?.showConnectionNote(for: provider) }
                }
                desktopRows.append((provider, status))
                if provider == .antigravity {
                    antigravityRead = button
                    let actions = host.shortcuts([
                        ("请求授权…", Self.requestAccessibilityPermission),
                        ("打开辅助功能设置…", openAccessibility),
                        ("复制 App 路径", Self.copyAppPath)
                    ])
                    requestAccess = actions[0]
                    accessibilityOpen = actions[1]
                    copyPath = actions[2]
                    var desktopActions: [(String, () -> Void)] = [("打开 Antigravity", Self.openAntigravity)]
                    if let readAntigravityDesktop { desktopActions.append(("手动从桌面读取", readAntigravityDesktop)) }
                    let buttons = host.shortcuts(desktopActions)
                    antigravityOpen = buttons.first
                    antigravityDesktop = buttons.dropFirst().first
                    antigravityHint = host.addHint(provider.connectionNote)
                }
            }
            host.addHint("Kimi Work 会员积分本版仍未接入。Kimi Code 额度与 DSH 钱包（实验）在「Kimi Code / DSH」页单独开启。")
        }
    }

    static func shouldShow(configExists: Bool, wasShown: Bool) -> Bool { !configExists && !wasShown }

    static func quotaStatus(for provider: String, in snapshot: Snapshot?) -> String {
        guard let card = snapshot?.cards.first(where: { $0.provider == provider }) else { return "尚未验证" }
        if let local = card.quotaSourceLabel {
            return card.progress.isEmpty && card.codexCreditsBalance == nil ? "未读到本机额度" : local
        }
        if card.confirmedAt != nil, !card.progress.isEmpty { return "已读到额度" }
        if card.note != nil, !card.progress.isEmpty { return "沿用上次额度" }
        return "未读到额度"
    }

    func update(snapshot: Snapshot?, checking: Bool, installed: Set<DesktopProvider>, trusted: Bool,
                readingAntigravity: Bool = false, antigravityFailure: AntigravityQuota.Failure? = nil,
                batchResult: String? = nil, cliAvailable: Bool = false) {
        claude.stringValue = "Claude：\(Self.quotaStatus(for: QuotaRailProvider.claude.key, in: snapshot))"
        codex.stringValue = "Codex：\(Self.quotaStatus(for: QuotaRailProvider.codex.key, in: snapshot))"
        validate?.title = checking ? "正在检测…" : "一键检测并接入"
        validate?.isEnabled = !checking && !readingAntigravity
        checkStatus?.stringValue = checking ? "正在读取可用的本机来源…" :
            (batchResult ?? "优先使用本机已有连接，不会自动登录或开启权限。")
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
            status.stringValue = readingAntigravity ? "正在读取…" :
                reading?.headline ?? (antigravityFailure != nil ? "本次未读到" : "等待读取")
        }
        let guide = DesktopProvider.antigravity.connectionNote
        if !hasSource {
            antigravityHint?.stringValue = "安装并登录官方 Antigravity CLI 后，点击「一键检测并接入」。"
        } else if !trusted && antigravityFailure == .permission {
            antigravityHint?.stringValue = "当前进程尚未取得桌面读取权限。系统列表已开启时，可退出并重新打开 TokenViewer 再检测，或使用无需此权限的官方 CLI。"
        } else if let failure = antigravityFailure {
            antigravityHint?.stringValue = failure.rawValue + "。 " + guide
        } else if let reading {
            antigravityHint?.stringValue = reading.progress.map { "\($0.label) \($0.valueText)" }.joined(separator: "　")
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
        alert.messageText = "\(provider.rawValue) · 尚未接入"
        alert.informativeText = provider.connectionNote
        alert.addButton(withTitle: provider == .kimi ? "手动查看会员额度" : "查看官方说明")
        alert.addButton(withTitle: "关闭")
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
        var kimiStatus = "未连接"
        var kimiPaths: String?
        var kimiBusy = false
        var dshEnabled = false
        var dshPreviewAvailable = false
        var dshStatus = "需要受支持的 DeepSeek Harness 桌面版"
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
            host.section("Kimi Code（官方 CLI）")
            kimiStatus.lineBreakMode = .byTruncatingTail
            host.addLine(kimiStatus)
            kimiPaths = host.addHint("")
            let buttons = host.shortcuts([("查找 CLI", connectKimi), ("立即读取", readKimi), ("断开", disconnectKimi)])
            connect = buttons[0]
            connect?.bezelColor = .controlAccentColor
            read = buttons[1]
            disconnect = buttons[2]
            host.shortcuts([("官方安装与登录…", kimiHelp)])
            host.addHint("查找不会运行 CLI。请只信任自己安装的 npm 版 Kimi Code。")
            host.section("DeepSeek Harness 钱包（实验）")
            dshStatus.lineBreakMode = .byTruncatingTail
            host.addLine(dshStatus)
            wallet = host.shortcuts([("连接钱包…", showDSHGuide)])[0]
            dshToggle = host.toggle("手动读取（预览）", enabled: dshEnabled, onChange: setDSH)
        }
        update(State(dshEnabled: dshEnabled))
    }

    func update(_ state: State) {
        self.state = state
        kimiStatus.stringValue = "状态：\(state.kimiStatus)"
        kimiPaths?.stringValue = state.kimiPaths ?? ""
        kimiPaths?.isHidden = state.kimiPaths == nil
        connect?.title = state.kimiConnected ? "重新查找 CLI" : "查找 CLI"
        connect?.isEnabled = !state.kimiBusy
        read?.isEnabled = state.kimiConnected && !state.kimiBusy
        disconnect?.isEnabled = state.kimiConnected || state.kimiBusy
        dshToggle?.state = state.dshEnabled && state.dshPreviewAvailable ? .on : .off
        dshToggle?.isEnabled = state.dshPreviewAvailable
        dshStatus.stringValue = "状态：\(state.dshStatus)"
    }
}
