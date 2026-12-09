import Foundation

/// Serializes the admitted reader state behind the Usage controller. Provider
/// epochs keep old cursors and observations out of a later opt-in.
actor UsageTrendReaderAdapter {
    private struct Slot {
        let epoch: UUID
        var reader = HistoryLocalReader()
    }

    private let admissions: [UsageTrendSource: HistoryLocalAdmission]
    nonisolated let supported: Set<UsageTrendSource>
    private var slots: [UsageTrendSource: Slot] = [:]

    init(admissions: [UsageTrendSource: HistoryLocalAdmission]) {
        self.admissions = admissions
        supported = Set(admissions.keys)
    }

    /// Codex is deliberately not admitted by the product default. The explicit
    /// candidate gate does not replace the controller's per-source user opt-in.
    ///
    /// `admitAntigravityTranscriptV1` 同理默认 false：未显式传入时 `supported` 仍只有
    /// Claude（既有独立测试依赖这一点）。App 入口与界面自测会显式传 true；即便准入了，
    /// 也要等用户在“用量”页单独勾选 Antigravity 后控制器才会调用 load 读取文件。
    static func standard(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         admitCodexRolloutV171Response: Bool = false,
                         admitAntigravityTranscriptV1: Bool = false) -> UsageTrendReaderAdapter {
        var admissions: [UsageTrendSource: HistoryLocalAdmission] = [
            .claude: .init(root: home.appendingPathComponent(".claude/projects", isDirectory: true).path,
                           domain: "claude-local-projects-v1", format: .claudeAssistantV1)
        ]
        if admitCodexRolloutV171Response {
            admissions[.codex] = .init(root: home.appendingPathComponent(".codex/sessions", isDirectory: true).path,
                                       domain: "codex-local-rollout-v171-response", format: .codexRolloutV171Response)
        }
        if admitAntigravityTranscriptV1 {
            // 根目录固定为 ~/.gemini/antigravity/brain；其下只读取每个会话的
            // .system_generated/logs/transcript.jsonl（见 HistoryLocalFormat 的剪枝规则）。
            admissions[.antigravity] = .init(root: home.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true).path,
                                             domain: "antigravity-local-brain-transcript-v1", format: .antigravityTranscriptV1)
        }
        return UsageTrendReaderAdapter(admissions: admissions)
    }

    func load(_ source: UsageTrendSource, epoch: UUID, calendar: Calendar, now: Date) -> UsageTrendProviderReport? {
        guard !Task.isCancelled, let admission = admissions[source] else { return nil }
        var slot = slots[source].flatMap { $0.epoch == epoch ? $0 : nil } ?? Slot(epoch: epoch)
        let result = slot.reader.scan(.admitted(admission), now: now, calendar: calendar,
                                      cancelled: { Task.isCancelled })
        guard !Task.isCancelled, result.state != .cancelled, result.state != .disabled else { return nil }
        slots[source] = slot

        guard let snapshot = result.snapshot else {
            return UsageTrendProviderReport(days: [:],
                                            missingCoverage: result.state == .unavailable ? .unavailable : .unknown)
        }
        // A stale fallback can carry the old timezone's day boundaries.
        // Never put those buckets into the replacement calendar.
        guard snapshot.calendar == calendar, snapshot.provider.rawValue == source.rawValue else {
            return UsageTrendProviderReport(days: [:])
        }
        let staleSince = result.state == .stale ? snapshot.watermark : nil
        var days: [Date: UsageTrendProviderReport.Day] = [:]
        for day in snapshot.days {
            // Reaching EOF in the local folder cannot establish complete
            // account usage. Only the observed entries are sent to the UI.
            days[day.start] = .init(coverage: .partial, staleSince: staleSince,
                                    parts: day.models.map { .init(model: $0.name, tokens: $0.counts.total) })
        }
        return UsageTrendProviderReport(days: days)
    }

    func retire(_ source: UsageTrendSource, epoch: UUID) {
        if slots[source]?.epoch == epoch { slots.removeValue(forKey: source) }
    }
}
