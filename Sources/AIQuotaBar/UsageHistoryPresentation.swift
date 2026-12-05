import Foundation

/// Immutable presentation input. The history worker owns token formulas,
/// provenance, deduplication, enablement, and coverage; quota cards are not inputs.
struct UsageHistorySnapshot {
    struct Provider {
        let id: String
        let label: String
        let enabled: Bool
    }

    enum Coverage { case complete, partial, unknown, unavailable }

    struct Series: Hashable {
        let providerID: String
        /// nil is measured usage that could not be attributed to a model.
        let model: String?
    }

    struct Part {
        let model: String?
        let tokens: Int64
    }

    struct ProviderDay {
        let coverage: Coverage
        let staleSince: Date? // Original watermark; nil means this slice is not stale.
        let parts: [Part]
    }

    struct Day {
        let date: Date
        let providers: [String: ProviderDay]
    }

    let calendar: Calendar
    let providers: [Provider]
    let days: [Day]
    let pendingProviders: Set<String>

    /// Guard the presentation boundary even if a future host sends malformed
    /// data: refuse it rather than repairing counts or inventing observed zero.
    init?(calendar: Calendar, providers: [Provider], days: [Day], pendingProviders: Set<String> = []) {
        let ids = Set(providers.map(\.id))
        let enabled = Set(providers.filter(\.enabled).map(\.id))
        guard ids.count == providers.count, pendingProviders.isSubset(of: enabled), days.count <= 31,
              days.allSatisfy({ $0.date.timeIntervalSinceReferenceDate.isFinite && calendar.startOfDay(for: $0.date) == $0.date }),
              zip(days, days.dropFirst()).allSatisfy({
                  calendar.dateInterval(of: .day, for: $0.date)?.end == $1.date
              }) else { return nil }
        for day in days {
            guard Set(day.providers.keys).isSubset(of: ids) else { return nil }
            var total: Int64 = 0
            for (id, entry) in day.providers where enabled.contains(id) {
                guard !(entry.coverage == .unavailable && !entry.parts.isEmpty),
                      entry.staleSince?.timeIntervalSinceReferenceDate.isFinite != false,
                      Set(entry.parts.map(\.model)).count == entry.parts.count else { return nil }
                for part in entry.parts {
                    guard part.tokens >= 0 else { return nil }
                    let (next, overflow) = total.addingReportingOverflow(part.tokens)
                    guard !overflow else { return nil }
                    total = next
                }
            }
        }
        self.calendar = calendar
        self.providers = providers
        self.pendingProviders = pendingProviders
        self.days = days.map { day in
            Day(date: day.date, providers: day.providers.filter { enabled.contains($0.key) })
        }
    }
}

enum UsageHistoryRange: Int { case week = 7, month = 30 }
enum UsageHistoryStyle: Int { case bars, heatmap }
enum UsageHistoryFocus { case chart, range, style, provider, model, legend }

/// The host retains this outside any disposable document view.
/// Legacy filter fields still serve the controller's compatibility projection;
/// the production Agent chart never reads or mutates those filters.
struct UsageHistorySelection {
    var range: UsageHistoryRange = .week
    var style: UsageHistoryStyle = .bars
    var providerID: String?
    var model: UsageHistorySnapshot.Series?
    var selectedDate: Date?
    var legendExpanded = false
    var focus: UsageHistoryFocus?
}

enum UsageHistoryLabel {
    static func localized(_ key: String, _ fallback: String) -> String {
        AppLocalization.current.text(key, fallback: fallback)
    }
    static var unknownModel: String { localized("history.model.unknown", "未知模型") }
}

/// Empty-state provenance comes from the host's actual supported and enabled
/// sources, not from the presence of a quota card or a missing report.
enum UsageHistoryEmptyState: Equatable {
    case unsupported, optInRequired, noRecords

    var text: String {
        let t = UsageHistoryLabel.localized
        switch self {
        case .unsupported: return t("history.agents.unsupported", "没有可用的本机用量来源")
        case .optInRequired: return t("history.agents.optIn", "开启上方的本机用量来源后才会读取记录")
        case .noRecords: return t("history.agents.noRecords", "尚无可用的本机 Token 用量记录")
        }
    }
}

/// Preserve the underlying model projection for existing controller callers;
/// the mounted Usage chart consumes the separate Agent/day projection below.
struct UsageHistoryPresentation {
    typealias Series = UsageHistorySnapshot.Series

    enum Status: Equatable {
        case verified, zero, partial, unknown, unavailable, noModel
        var text: String {
            let t = UsageHistoryLabel.localized
            switch self {
            case .verified: return t("history.coverage.verified", "完整")
            case .zero: return t("history.coverage.zero", "已验证为零")
            case .partial: return t("history.coverage.partial", "部分覆盖")
            case .unknown: return t("history.coverage.unknown", "覆盖未知")
            case .unavailable: return t("history.coverage.unavailable", "不可用")
            case .noModel: return t("history.coverage.noModel", "未观察到该模型用量")
            }
        }
    }

    struct Point {
        let date: Date
        let parts: [(series: Series, tokens: Int64)]
        let total: Int64?
        let status: Status
        let staleSince: Date?
    }

    struct AgentAmount {
        let agent: UsageHistorySnapshot.Provider
        let tokens: Int64?
        let status: Status
    }

    struct AgentPoint {
        let date: Date
        let agents: [AgentAmount]
        let total: Int64?
        let status: Status
        let staleSince: Date?
    }

    let snapshot: UsageHistorySnapshot?
    private(set) var state: UsageHistorySelection

    init(snapshot: UsageHistorySnapshot?, state: UsageHistorySelection) {
        self.snapshot = snapshot
        self.state = state
        // A missing snapshot (e.g. refresh in flight) does not erase controls.
        if snapshot != nil {
            if let provider = state.providerID, !enabledProviders.contains(where: { $0.id == provider }) {
                self.state.providerID = nil
            }
            if let model = state.model, !modelOptions.contains(model) { self.state.model = nil }
            constrainDate()
        }
    }

    var calendar: Calendar { snapshot?.calendar ?? .current }
    var enabledProviders: [UsageHistorySnapshot.Provider] { snapshot?.providers.filter(\.enabled) ?? [] }
    var allSeries: [Series] {
        enabledProviders.flatMap { provider in
            let models = Set((snapshot?.days ?? []).flatMap { $0.providers[provider.id]?.parts.map(\.model) ?? [] })
            return models.sorted { lhs, rhs in
                guard let lhs else { return false }
                guard let rhs else { return true }
                return lhs < rhs
            }.map { Series(providerID: provider.id, model: $0) }
        }
    }
    var modelOptions: [Series] {
        var visible = allSeries.filter { state.providerID == nil || $0.providerID == state.providerID }
        // A partial publish can arrive from another provider first. Keep
        // the selected option visible until its own replacement is ready.
        if let selected = state.model, (state.providerID == nil || selected.providerID == state.providerID),
           snapshot?.pendingProviders.contains(selected.providerID) == true, !visible.contains(selected) {
            visible.append(selected)
        }
        return visible
    }
    var legendSeries: [Series] { state.model.map { [$0] } ?? modelOptions }
    var rangeAvailable: Bool { (snapshot?.days.count ?? 0) > 7 }
    var displayedDays: ArraySlice<UsageHistorySnapshot.Day> { (snapshot?.days ?? []).suffix(state.range.rawValue) }

    func seriesTitle(_ series: Series) -> String {
        let model = series.model ?? UsageHistoryLabel.unknownModel
        let provider = enabledProviders.first { $0.id == series.providerID }
        // Do not display the opaque provider ID even if a snapshot is replaced.
        return [provider?.label, model].compactMap { $0 }.joined(separator: " / ")
    }

    var points: [Point] {
        let scope = state.model.map { [$0.providerID] } ?? state.providerID.map { [$0] } ?? enabledProviders.map(\.id)
        guard !scope.isEmpty else { return [] }
        return displayedDays.map { day in
            let entries = scope.compactMap { id in day.providers[id].map { (id, $0) } }
            let fullyCovered = entries.count == scope.count && entries.allSatisfy { $0.1.coverage == .complete }
            let allUnavailable = entries.count == scope.count && entries.allSatisfy { $0.1.coverage == .unavailable }
            let parts = entries.flatMap { id, value in
                value.parts.compactMap { part -> (Series, Int64)? in
                    let series = Series(providerID: id, model: part.model)
                    return state.model == nil || state.model == series ? (series, part.tokens) : nil
                }
            }
            let omittedUnattributed = state.model?.model != nil && entries.contains {
                $0.1.parts.contains { $0.model == nil && $0.tokens > 0 }
            }
            let verifiedZeroEvidence = entries.contains { $0.1.coverage == .complete && $0.1.parts.allSatisfy { $0.tokens == 0 } }
            let amount: Int64? = parts.isEmpty ? (verifiedZeroEvidence ? 0 : nil) : parts.reduce(0) { $0 + $1.1 }
            let status: Status
            if let amount {
                status = fullyCovered && !omittedUnattributed ? (amount == 0 ? .zero : .verified) : .partial
            } else if allUnavailable { status = .unavailable }
            else if fullyCovered && state.model != nil && !omittedUnattributed { status = .noModel }
            else if omittedUnattributed || entries.contains(where: { $0.1.coverage == .partial || $0.1.coverage == .complete }) {
                status = .partial
            } else { status = .unknown }
            return Point(date: day.date, parts: parts, total: amount, status: status,
                         staleSince: entries.compactMap { $0.1.staleSince }.min())
        }
    }

    var selected: Point? { points.first { $0.date == state.selectedDate } }

    /// Agent means the admitted CLI/source, not the underlying model or an
    /// inferred subprocess. Every admitted model row (including nil labels)
    /// contributes exactly once to its source's daily subtotal.
    var agentPoints: [AgentPoint] {
        let scope = enabledProviders
        guard !scope.isEmpty else { return [] }
        return displayedDays.map { day in
            let agents = scope.map { provider -> AgentAmount in
                guard let entry = day.providers[provider.id] else {
                    return .init(agent: provider, tokens: nil, status: .unknown)
                }
                let observed = entry.parts.isEmpty ? nil : entry.parts.reduce(Int64.zero) { $0 + $1.tokens }
                switch entry.coverage {
                case .complete:
                    let total = observed ?? 0
                    return .init(agent: provider, tokens: total, status: total == 0 ? .zero : .verified)
                case .partial: return .init(agent: provider, tokens: observed, status: .partial)
                case .unknown: return .init(agent: provider, tokens: observed, status: observed == nil ? .unknown : .partial)
                case .unavailable: return .init(agent: provider, tokens: nil, status: .unavailable)
                }
            }
            let measured = agents.compactMap(\.tokens)
            // Snapshot initialization checks every nonnegative row and their
            // combined sum, so provider subtotals cannot overflow here.
            let total = measured.isEmpty ? nil : measured.reduce(0, +)
            let status: Status
            if let total {
                let complete = agents.allSatisfy { $0.status == .verified || $0.status == .zero }
                status = complete ? (total == 0 ? .zero : .verified) : .partial
            } else if agents.allSatisfy({ $0.status == .unavailable }) { status = .unavailable }
            else if agents.contains(where: { $0.status == .partial }) { status = .partial }
            else { status = .unknown }
            return AgentPoint(date: day.date, agents: agents, total: total, status: status,
                              staleSince: scope.compactMap { day.providers[$0.id]?.staleSince }.min())
        }
    }

    var selectedAgentDay: AgentPoint? { agentPoints.first { $0.date == state.selectedDate } }

    /// An observed subtotal need not cover the whole day. Full coverage and
    /// freshness details stay in the chart's accessibility value and tooltip.
    func visibleAgentTotal(_ point: AgentPoint) -> String {
        guard let total = point.total else { return UsageHistoryLabel.localized("history.amount.notRead", "未读到") }
        let value = tokenText(total)
        return point.status == .partial
            ? L("history.amount.observed", value)
            : value
    }

    func agentSummary(_ point: AgentPoint) -> String {
        [dateLabel(point.date), tokenText(point.total), point.status.text].joined(separator: "  |  ")
    }

    func agentStaleLabel(_ point: AgentPoint) -> String? {
        point.staleSince.map { "\(UsageHistoryLabel.localized("history.coverage.stale", "旧数据"))  \(dateLabel($0, time: true))" }
    }

    func tokenText(_ value: Int64?) -> String {
        value.map { L("history.amount.header", number($0)) } ?? UsageHistoryLabel.localized("history.amount.none", "无用量数值")
    }

    func number(_ value: Int64) -> String {
        value.formatted(.number.locale(AppLocalization.current.locale))
    }

    func agentAccessibilityValue(emptyState: UsageHistoryEmptyState) -> String {
        guard let point = selectedAgentDay else { return emptyState.text }
        return ([agentSummary(point)] + [agentStaleLabel(point)].compactMap { $0 } + point.agents.map {
            L("history.agentLine", $0.agent.label, tokenText($0.tokens), $0.status.text)
        }).joined(separator: ", ")
    }

    mutating func select(_ index: Int) {
        let list = displayedDays
        guard index >= 0, index < list.count else { return }
        state.selectedDate = list[list.startIndex + index].date
    }

    mutating func step(_ delta: Int) {
        let list = displayedDays
        guard !list.isEmpty else { return }
        let current = (list.firstIndex { $0.date == state.selectedDate } ?? (list.endIndex - 1)) - list.startIndex
        select(current + max(-current, min(delta, list.count - 1 - current)))
    }

    private mutating func constrainDate() {
        guard let first = displayedDays.first, let last = displayedDays.last else { return }
        if let date = state.selectedDate, date < first.date { state.selectedDate = first.date }
        else if !displayedDays.contains(where: { $0.date == state.selectedDate }) { state.selectedDate = last.date }
    }

    func dateLabel(_ date: Date, time: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = AppLocalization.current.locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(time ? "MMM d jmm" : "MMM d EEE")
        return formatter.string(from: date)
    }

    func summary(_ point: Point) -> String {
        let amount = point.total.map { L("history.amount.tokens", number($0)) } ?? UsageHistoryLabel.localized("history.amount.none", "无用量数值")
        return [dateLabel(point.date), amount, point.status.text].joined(separator: "  |  ")
    }

    func staleLabel(_ point: Point) -> String? {
        point.staleSince.map { "\(UsageHistoryLabel.localized("history.coverage.stale", "旧数据"))  \(dateLabel($0, time: true))" }
    }

    var accessibilityValue: String {
        guard let point = selected else { return UsageHistoryLabel.localized("history.none", "暂无趋势数据") }
        return ([summary(point)] + [staleLabel(point)].compactMap { $0 }
                + point.parts.map { "\(seriesTitle($0.series)): \(L("history.amount.tokens", number($0.tokens)))" }).joined(separator: ", ")
    }
}
