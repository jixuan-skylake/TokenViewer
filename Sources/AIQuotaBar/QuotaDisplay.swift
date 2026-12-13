import Foundation

/// Localizes app-owned quota presentation only. Original metric labels,
/// source identities and provider text remain available for matching, CLI
/// output and diagnostics; unknown strings are returned verbatim.
enum QuotaDisplay {
    static func metric(_ raw: String, using display: AppLocalization = .current) -> String {
        let key: String
        switch raw {
        case ClaudeStatusMetric.currentSession.label: key = "metric.current"
        case ClaudeStatusMetric.allModels.label: key = "metric.all"
        case CodexStatusMetric.weekly.label: key = "metric.weeklyQuota"
        case "五小时": key = "metric.five"
        case "每周": key = "common.weekly"
        case KimiCodeWindow.Kind.fiveHour.title: key = "metric.fiveNumeric"
        case KimiCodeWindow.Kind.weekly.title: key = "metric.legacy"
        case KimiCodeWindow.Kind.monthCode.title: key = "metric.monthCode"
        case KimiCodeWindow.Kind.monthTotal.title: key = "metric.monthTotal"
        default:
            // Antigravity adds a window name to a stable group or official
            // model name. Only translate the exact app-owned window suffix.
            for (suffix, key) in [(" · 五小时", "metric.five"), (" · 每周", "common.weekly")] where raw.hasSuffix(suffix) {
                return String(raw.dropLast(suffix.count)) + " · " + display.text(key)
            }
            return raw
        }
        return display.text(key)
    }

    /// v1.1.0：状态栏悬停提示 / 辅助功能里的 Gemini 一行，例如
    /// 英文 `Gemini 4 Carbon · 5 hours 87% · Resets Dec 8 3:00 PM`，中文 `Gemini 4 Carbon · 五小时 87% · 重置 12月8日 15:00`。
    ///
    /// 输入：`Snapshot.geminiStatusProgress` 选出的原始读数。组名（官方产品名，如 `Gemini 4 Carbon`）保持原文，
    /// 只翻译应用自有的窗口后缀（经 `metric(_:using:)`）；数值用解析层已格式化的 `valueText`，不重新取整。
    /// 重置时刻：有结构化 `displayResetAt`（CLI 读数）时按界面语言格式化；只有桌面倒计时原文时沿用原文；
    /// 都没有时省略整段，绝不编造时间。
    static func geminiStatusDetail(_ progress: QuotaProgress, using display: AppLocalization = .current) -> String {
        let value = "\(metric(progress.label, using: display)) \(progress.valueText)"
        guard let reset = detail(progress, using: display), !reset.isEmpty else { return value }
        return value + " · " + reset
    }

    static func date(_ value: Date, timeOnly: Bool = false, using display: AppLocalization = .current) -> String {
        let f = DateFormatter()
        f.locale = display.locale
        f.setLocalizedDateFormatFromTemplate(timeOnly ? "jmm" : "MMM d jmm")
        return f.string(from: value)
    }

    static func detail(_ progress: QuotaProgress, using display: AppLocalization = .current) -> String? {
        guard let resetsAt = progress.displayResetAt else { return progress.detail }
        let reset = date(resetsAt, using: display)
        if let receivedAt = progress.displayReceivedAt {
            return display.format("metric.resetReceipt", arguments: [reset, date(receivedAt, timeOnly: true, using: display)])
        }
        return display.format("metric.reset", arguments: [reset])
    }

    static func source(_ card: QuotaCard) -> String? {
        switch card.quotaSourceLabel {
        case LocalQuota.codexLabel: return L("source.codex")
        case LocalQuota.claudeLabel: return L("source.claude")
        // 主动通道：本轮/缓存期内显示"本机 · 自动刷新"；退避期沿用上次成功值时显示"上次 HH:mm"。
        case ClaudeOAuthQuota.sourceLabel:
            return card.reusedAt.map { L("source.previousAt", date($0, timeOnly: true)) } ?? L("source.claudeActive")
        case "本机 · 未读取": return L("source.notRead")
        case AntigravityCLIQuota.sourceLabel: return L("source.official")
        case KimiCodeQuota.sourceLabel: return L("source.kimi")
        case DSHWalletQuota.sourceLabel: return L("source.wallet")
        case "桌面读取": return L("source.desktop")
        default:
            if card.provider == AntigravityQuota.cardKey, let reused = card.reusedAt {
                return L("source.previousAt", date(reused, timeOnly: true))
            }
            return card.quotaSourceLabel
        }
    }

    static func provider(_ card: QuotaCard) -> String {
        for name in ["Claude", "Codex"] where card.provider == "\(name) 网页额度" {
            return L(card.quotaSourceLabel == nil ? "source.webQuota" : "source.subscription", name)
        }
        switch card.provider {
        case AntigravityQuota.cardKey: return L("source.subscription", "Antigravity")
        case KimiCodeQuota.cardKey: return L("source.kimiQuota")
        case DSHWalletQuota.cardKey: return L("source.dshWallet")
        case "Codex 本机记录": return L("source.localHistory", "Codex")
        case "Claude Code 本机记录": return L("source.localHistory", "Claude Code")
        default: break
        }
        return card.provider
    }

    static func antigravitySummaries(_ card: QuotaCard) -> [String] {
        var groups: [String] = []
        var values: [String: [String]] = [:]
        for metric in card.progress {
            let parts = metric.label.components(separatedBy: " · ")
            guard parts.count == 2 else { continue }
            if values[parts[0]] == nil { groups.append(parts[0]) }
            values[parts[0], default: []].append("\(self.metric(parts[1])) \(metric.valueText)")
        }
        return groups.map { $0 + "  " + (values[$0] ?? []).joined(separator: " / ") }
    }

    static func headline(_ card: QuotaCard) -> String {
        if let observation = card.displayWallet {
            let status: String
            switch observation.receipt.status {
            case .ready: status = L("wallet.historical")
            case .signedOut: status = L("wallet.signedOut")
            case .failed: status = L("wallet.failed")
            }
            let age = observation.minutes == 0 ? L("wallet.justNow") : L("wallet.age", String(observation.minutes))
            return status + " · " + L("wallet.observed", date(observation.receipt.observedAt, timeOnly: true), age)
        }
        if card.provider == AntigravityQuota.cardKey {
            if let read = card.confirmedAt { return L("source.at", date(read, timeOnly: true)) }
            if let reused = card.reusedAt { return L("source.previousAt", date(reused, timeOnly: true)) }
        }
        if let failure = card.displayKimiFailure { return kimiError(failure) }
        if card.quotaSourceLabel == "本机 · 未读取" {
            return L(card.provider == QuotaRailProvider.codex.key ? "setup.noLocal" : "source.noClaudeReceipt")
        }
        if card.headline == card.quotaSourceLabel, let source = source(card) { return source }
        return card.headline
    }

    static func walletLines(_ card: QuotaCard) -> [String] {
        guard let receipt = card.displayWallet?.receipt else { return DSHWalletQuota.walletLines(card) }
        return receipt.recharge.map { L("wallet.recharge", $0.text) } + receipt.bonus.map { L("wallet.bonus", $0.text) }
    }

    static func walletBonus(_ card: QuotaCard?) -> String? {
        guard let receipt = card?.displayWallet?.receipt else { return DSHWalletQuota.bonusValue(card) }
        return receipt.bonus.isEmpty ? nil : L("wallet.bonus", receipt.bonus.map(\.text).joined(separator: " · "))
    }

    static func walletValue(_ card: QuotaCard) -> String {
        guard let receipt = card.displayWallet?.receipt else { return DSHWalletQuota.compactValue(card) }
        if !receipt.recharge.isEmpty { return receipt.recharge.map(\.text).joined(separator: " · ") }
        switch receipt.status {
        case .signedOut: return L("wallet.signedOut")
        case .failed: return L("wallet.failed")
        case .ready: return receipt.bonus.isEmpty ? L("wallet.empty") : L("wallet.noRecharge")
        }
    }

    static func antigravityError(_ failure: AntigravityQuota.Failure) -> String {
        switch failure {
        case .cliMissing: return L("antigravity.missing")
        case .cliUnavailable: return L("antigravity.unavailable")
        case .cliInvalid: return L("antigravity.invalid")
        case .permission: return L("antigravity.permission")
        case .notRunning: return L("antigravity.notRunning")
        case .viewUnavailable: return L("antigravity.viewUnavailable")
        case .ambiguous: return L("antigravity.ambiguous")
        }
    }

    static func kimiError(_ failure: KimiCodeFailure) -> String {
        switch failure {
        case .notConfigured: return L("common.disconnected")
        case .inputsChanged: return L("kimiError.inputs")
        case .insecureInputs: return L("kimiError.insecure")
        case .unsupportedNode: return L("kimiError.node")
        case .unsupportedCLI: return L("kimiError.cli")
        case .startup: return L("kimiError.startup")
        case .protocolMismatch: return L("kimiError.protocol")
        case .originRejected: return L("kimiError.origin")
        case .transport: return L("kimiError.transport")
        case .timeout: return L("kimiError.timeout")
        case let .httpStatus(code): return L("kimiError.http", String(code))
        case .authorization: return L("kimiError.authorization")
        case .accountError: return L("kimiError.account")
        case .noValidWindow: return L("kimiError.noWindow")
        case .malformed: return L("kimiError.malformed")
        case .cleanupIncomplete: return L("kimiError.cleanup")
        case .cancelled: return L("kimiError.cancelled")
        }
    }
}
