import Foundation

/// 趋势图的数据来源。`allCases` 的顺序就是弹窗里开关与图例的排列顺序；
/// rawValue 同时用作偏好键后缀和 `HistoryLocalProvider` 对账值，已发布的值不得改名。
enum UsageTrendSource: String, CaseIterable, Hashable, Sendable {
    case claude, codex
    /// Antigravity 本机会话日志。与另外两项相同：只有用户在“用量”页手动勾选后才读取，
    /// 偏好键 `usageTrend.enabled.antigravity` 默认不存在即视为未启用。
    case antigravity

    /// 产品名原样显示，不随界面语言翻译。
    var title: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    var preferenceKey: String { "usageTrend.enabled." + rawValue }
}

/// Quota cards and thread totals are not accepted by this boundary.
struct UsageTrendProviderReport: Sendable {
    enum Coverage: Equatable, Sendable { case complete, partial, unknown, unavailable }
    struct Part: Sendable {
        let model: String?
        let tokens: Int64
    }
    struct Day: Sendable {
        let coverage: Coverage
        let staleSince: Date?
        let parts: [Part]
    }
    let days: [Date: Day]
    var missingCoverage: Coverage = .unknown
}

/// Owns opt-in, the visible Usage lifetime and freshness of requests. The
/// caller supplies a bounded, aggregate-only reader; this type has no path
/// privileges. Save consent only, never observations or reader identities.
@MainActor
final class UsageTrendController {
    typealias Loader = @Sendable (UsageTrendSource, UUID, Calendar, Date) async -> UsageTrendProviderReport?
    typealias Retire = @Sendable (UsageTrendSource, UUID) async -> Void
    private let defaults: UserDefaults
    private let load: Loader
    private let retire: Retire
    private let clock: () -> Date
    private let calendar: () -> Calendar
    private var epochs: [UsageTrendSource: UUID] = [:]
    private var reports: [UsageTrendSource: UsageTrendProviderReport] = [:]
    private var work: Task<Void, Never>?
    private var requestID = UUID()
    private var restartAfterCancellation = false
    private var shown = false
    private var reportCalendar: Calendar
    let supported: Set<UsageTrendSource>
    private(set) var enabled: Set<UsageTrendSource>
    var didChange: (() -> Void)?

    init(defaults: UserDefaults = .standard, supported: Set<UsageTrendSource>,
         calendar: @escaping () -> Calendar = { Calendar.current }, clock: @escaping () -> Date = Date.init,
         load: @escaping Loader, retire: @escaping Retire = { _, _ in }) {
        self.defaults = defaults
        self.supported = supported
        self.calendar = calendar
        self.clock = clock
        self.load = load
        self.retire = retire
        enabled = Set(supported.filter { defaults.bool(forKey: $0.preferenceKey) })
        reportCalendar = calendar()
        for source in enabled { epochs[source] = UUID() }
    }

    deinit { work?.cancel() }

    func setEnabled(_ source: UsageTrendSource, _ on: Bool) {
        guard supported.contains(source), enabled.contains(source) != on else { return }
        defaults.set(on, forKey: source.preferenceKey)
        if on {
            enabled.insert(source)
            epochs[source] = UUID()
        } else {
            enabled.remove(source)
            reports.removeValue(forKey: source)
            if let epoch = epochs.removeValue(forKey: source) {
                let retire = self.retire
                Task.detached(priority: .utility) { await retire(source, epoch) }
            }
        }
        stop()
        didChange?()
        request()
    }

    func setVisible(_ visible: Bool) {
        guard shown != visible else { return }
        shown = visible
        if visible { request() } else { stop() }
    }

    /// Existing refresh events may call this. One worker coalesces triggers;
    /// none are scheduled just because a document draws or a filter changes.
    func request() {
        guard shown, !enabled.isEmpty else { return }
        if let work {
            // Let the cancelled decoder unwind before launching another one.
            if work.isCancelled { restartAfterCancellation = true }
            return
        }
        let calendar = calendar()
        if reportCalendar != calendar {
            reports.removeAll()
            reportCalendar = calendar
            didChange?()
        }
        let now = clock()
        let id = requestID
        let ordered = UsageTrendSource.allCases.compactMap { source in epochs[source].map { (source, $0) } }
        let load = self.load
        work = Task.detached(priority: .utility) { [weak self] in
            for (source, epoch) in ordered {
                guard !Task.isCancelled else { break }
                let report = await load(source, epoch, calendar, now)
                guard !Task.isCancelled else { break }
                await self?.accept(report, from: source, request: id, epoch: epoch)
            }
            await self?.finish()
        }
    }

    private func stop() {
        requestID = UUID()
        restartAfterCancellation = false
        work?.cancel()
    }

    private func accept(_ report: UsageTrendProviderReport?, from source: UsageTrendSource, request id: UUID, epoch: UUID) {
        guard id == requestID, shown, epochs[source] == epoch, let report else { return }
        reports[source] = report
        didChange?()
    }

    private func finish() {
        work = nil
        let restart = restartAfterCancellation
        restartAfterCancellation = false
        if restart { request() }
    }

    func snapshot() -> UsageHistorySnapshot? {
        guard !enabled.isEmpty else { return nil }
        // Do not validate the chart's saved filter against an empty bootstrap
        // or calendar replacement. Definitively unavailable still has UI.
        if reports.values.allSatisfy({ $0.days.isEmpty && $0.missingCoverage == .unknown }) { return nil }
        let calendar = reportCalendar
        let today = calendar.startOfDay(for: clock())
        let providers = UsageTrendSource.allCases.filter(enabled.contains)
        let pending = providers.filter { source in
            guard let report = reports[source] else { return true }
            return report.days.isEmpty && report.missingCoverage == .unknown
        }
        let days = (-30...0).compactMap { offset -> UsageHistorySnapshot.Day? in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            var values: [String: UsageHistorySnapshot.ProviderDay] = [:]
            for source in providers {
                let report = reports[source]
                let row = report?.days[date]
                let coverage: UsageHistorySnapshot.Coverage
                switch row?.coverage ?? report?.missingCoverage ?? .unknown {
                case .complete: coverage = date < today ? .complete : .partial
                case .partial: coverage = .partial
                case .unknown: coverage = .unknown
                case .unavailable: coverage = .unavailable
                }
                values[source.rawValue] = .init(coverage: coverage, staleSince: row?.staleSince,
                                                parts: row?.parts.map { .init(model: $0.model, tokens: $0.tokens) } ?? [])
            }
            return .init(date: date, providers: values)
        }
        return UsageHistorySnapshot(calendar: calendar,
                                    providers: providers.map { .init(id: $0.rawValue, label: $0.title, enabled: true) },
                                    days: days, pendingProviders: Set(pending.map(\.rawValue)))
    }
}
