import Darwin
import Foundation

/// Standalone synthetic tests. The caller gives an isolated, disposable parent.
@main @MainActor
enum CodexRolloutAlpha13Tests {
    nonisolated private static let thread = "00000000-0000-4000-8000-000000000001"
    private static let fork = "00000000-0000-4000-8000-000000000002"
    private static let stem = "rollout-2026-12-03T15-00-00-"
    private static let legacy = #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":6000}}}}"#
    private static let flat = #"{"type":"token_usage_record","timestamp":"2026-12-03T16:00:00Z","response_id":"flat","usage":{"input_tokens":12,"output_tokens":3,"cached_input_tokens":5}}"#
    private static let iso = ISO8601DateFormatter()
    private static var checks = 0
    private static var fails = 0

    static func check(_ label: String, _ result: Bool) {
        checks += 1
        if !result { fails += 1 }
        print("\(result ? "PASS" : "FAIL") \(label)")
    }

    private static func row(_ id: String, threadID: String = thread, time: String = "2026-12-03T15:59:59.999Z",
                            input: String = "12", cache: String = "5", output: String = "3",
                            reasoning: String = "2", total: String = "15", write: String = "0", extra: String = "") -> String {
        #"{"type":"token_usage_record","timestamp":"\#(time)","payload":{"thread_id":"\#(threadID)","response_id":"\#(id)","usage":{"input_tokens":\#(input),"cached_input_tokens":\#(cache),"output_tokens":\#(output),"reasoning_output_tokens":\#(reasoning),"total_tokens":\#(total),"cache_write_input_tokens":\#(write)\#(extra)},"turn_token_usage":{"total_tokens":1200},"thread_token_usage":{"total_tokens":9000},"model":"do-not-guess"}}"#
    }

    static func main() async throws {
        guard CommandLine.arguments.count > 1,
              let physical = realpath(CommandLine.arguments[1], nil) else { throw POSIXError(.ENOENT) }
        defer { free(physical) }
        let parent = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
        let home = parent.appendingPathComponent("home-" + UUID().uuidString, isDirectory: true)
        let root = home.appendingPathComponent(".codex/sessions", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func put(_ root: URL, _ file: String, _ rows: [String]) throws {
            let target = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: target, options: .atomic)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Singapore")!
        let now = iso.date(from: "2026-12-08T12:00:00Z")!
        let first = iso.date(from: "2026-12-02T16:00:00Z")!, second = iso.date(from: "2026-12-03T16:00:00Z")!
        let a = row("resp-a")
        let b = row("resp-b", time: "2026-12-03T16:00:00.000Z", input: "9", cache: "4", output: "2", reasoning: "1", total: "11")
        let past = row("older", time: "2026-11-20T10:00:00Z")
        let original = "2026/12/03/" + stem + thread + ".jsonl"
        let copy = "mirror/" + stem + thread + ".jsonl"
        let otherThread = "2026/12/03/" + stem + fork + ".jsonl"
        let excluded = row("excluded")
        let bad = [
            row("negative", input: "-12"), row("float", input: "12.0"), row("exponent", cache: "5e0"),
            row("negative-zero", write: "-0"), row("null", reasoning: "null"), row("write", write: "1"),
            row("total", total: "16"), row("cache", cache: "13"), row("reasoning", reasoning: "4"),
            row("overflow", input: "9223372036854775807"), row("duplicate", extra: #","input_tokens":12"#),
            row("escaped-duplicate", extra: #","input_\u0074okens":12"#), row("extra", extra: #","other_tokens":9"#),
            row("non-utc", time: "2026-12-03T15:59:59+08:00")
        ]
        try put(root, original, [a, b, past, legacy] + bad)
        try put(root, copy, [b.replacingOccurrences(of: "{", with: "{\"ordinal\":88,", range: b.startIndex..<b.index(after: b.startIndex))])
        try put(root, otherThread, [row("resp-a", time: "2026-12-03T16:01:00Z"), excluded])
        try put(root, "2026/no-rollout.jsonl", [excluded])
        try put(root, "2026/" + stem + thread + "-" + fork + ".jsonl", [excluded])
        try put(root, "2026/" + stem + thread.replacingOccurrences(of: "1", with: "１") + ".jsonl", [excluded])
        try put(root, stem + thread + ".jsonl", [excluded])
        try put(home.appendingPathComponent(".codex/archived_sessions"), original, [excluded])
        try put(home.appendingPathComponent(".claude/projects"), "sample.jsonl", [#"{"type":"assistant","timestamp":"2026-12-03T16:00:00Z","message":{"id":"claude-1","model":"synthetic","usage":{"input_tokens":2,"output_tokens":1}}}"#])

        #if CODEX_TREND_RED
        let format: HistoryLocalFormat = .codexResponseFixtureV1
        #else
        let format: HistoryLocalFormat = .codexRolloutV171Response
        #endif
        let source = HistoryLocalInput.admitted(.init(root: root.path, domain: "codex-alpha13-test", format: format))
        func read(_ input: HistoryLocalInput = source) -> HistoryLocalResult {
            var reader = HistoryLocalReader()
            return reader.scan(input, now: now, calendar: calendar, clock: { 0 })
        }
        func dayMap(_ result: HistoryLocalResult) -> [Date: Int64] {
            Dictionary(uniqueKeysWithValues: (result.snapshot?.days ?? []).map { ($0.start, $0.observedTokens) })
        }
        let totals = read()
        check("nested original rows split across Singapore midnight: 15 and 11", dayMap(totals)[first] == 15 && dayMap(totals)[second] == 11)
        check("non-rollout, root-level, rewritten, non-ASCII and archive files never read", totals.recordAttempts == 7 + bad.count)
        check("cross-file exact duplicate and fork inheritance neither count nor poison", dayMap(totals).count == 3 && !totals.issues.contains(.conflictingID))
        check("legacy token_count did not erase observations", !totals.issues.contains(.overlappingFormat) && totals.issues.contains(.invalidRecord))
        let parts = totals.snapshot?.days.first(where: { $0.start == first })?.models.first
        check("model is unreported; cached input and reasoning are not counted twice",
              parts?.name == nil && parts?.counts.input == 7 && parts?.counts.cacheRead == 5 && parts?.counts.output == 3 && parts?.counts.cacheWrite == nil)
        let off = read(.disabled)
        check("disabled reader has no IO or number", off.state == .disabled && off.bytesRead == 0 && off.directoryEntries == 0 && off.snapshot == nil)
        try put(root, copy, [b, row("resp-a", time: "2026-12-03T16:01:00Z")])
        let disputed = read()
        check("different observed write time for same response removes it, not rebuckets it",
              dayMap(disputed)[first] == nil && dayMap(disputed)[second] == 11 && disputed.issues.contains(.conflictingID))
        try put(root, copy, [
            row("resp-b", time: "2026-12-03T16:00:00Z", input: "9", cache: "4", output: "2", reasoning: "1", total: "11"),
            row("resp-a", time: "2026-12-03T15:59:59.999000000Z")
        ])
        let equivalent = read()
        check("same UTC instant deduplicates absent and trailing-zero precision, including midnight",
              dayMap(equivalent) == dayMap(totals) && !equivalent.issues.contains(.conflictingID))
        let oneNanosecondLater = row("resp-a", time: "2026-12-03T15:59:59.999000001Z")
        try put(root, copy, [oneNanosecondLater])
        let nearby = read()
        let decoder = HistoryLocalProjection()
        let aTime = try? decoder.decode(Data(a.utf8), format: format, originalThread: thread)?.event.time
        let nearbyTime = try? decoder.decode(Data(oneNanosecondLater.utf8), format: format, originalThread: thread)?.event.time
        check("one nanosecond still conflicts when the Date representation rounds both to the same instant",
              aTime != nil && aTime == nearbyTime &&
              dayMap(nearby)[first] == nil && dayMap(nearby)[second] == 11 && nearby.issues.contains(.conflictingID))
        try put(root, copy, [row("resp-a", time: "2026-10-01T15:59:59Z")])
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: root.appendingPathComponent(copy).path)
        let oldFirst = read()
        check("older replays encountered first still exclude in-window copy", dayMap(oldFirst)[first] == nil && oldFirst.issues.contains(.conflictingID))
        try put(root, copy, [row("resp-a", reasoning: "1")])
        let incompatible = read()
        check("same timestamp and subtotal do not hide conflicting response components",
              dayMap(incompatible)[first] == nil && dayMap(incompatible)[second] == 11 && incompatible.issues.contains(.conflictingID))

        try put(root, original, [flat, legacy] + bad)
        try put(root, copy, [legacy])
        let dirty = read()
        check("dirty nested rows and mixed flat/legacy yield no fallback numbers", dirty.snapshot == nil && dirty.issues == [.invalidRecord])
        try put(root, original, [a, b, past, legacy])

        #if !CODEX_TREND_RED
        if CommandLine.arguments.count > 2 {
            let oracle = URL(fileURLWithPath: CommandLine.arguments[2])
            let rows = try String(contentsOf: oracle, encoding: .utf8).split(separator: "\n").map(String.init)
            try put(root, original, rows)
            let independent = read()
            check("independent alpha.13 oracle wire: no model, reported totals 15/11",
                  dayMap(independent) == [first: 15, second: 11] &&
                  independent.snapshot?.days.allSatisfy { $0.models.count == 1 && $0.models[0].name == nil } == true)
            try put(root, original, [a, b, past, legacy])
        }
        let defaultsID = "synthetic-tokenviewer-alpha13-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: defaultsID)!
        defer { defaults.removePersistentDomain(forName: defaultsID) }
        let standard = UsageTrendReaderAdapter.standard(home: home)
        check("standard remains Claude only", standard.supported == [.claude])
        let adapter = UsageTrendReaderAdapter.standard(home: home, admitCodexRolloutV171Response: true)
        let calls = Calls()
        let fixtureCalendar = calendar
        let controller = UsageTrendController(defaults: defaults, supported: adapter.supported,
                                              calendar: { fixtureCalendar }, clock: { now },
                                              load: { source, epoch, cal, now in
            await calls.add(source)
            return await adapter.load(source, epoch: epoch, calendar: cal, now: now)
        }, retire: { await adapter.retire($0, epoch: $1) })
        controller.setVisible(true)
        let initial = await calls.sources
        check("controller does not read or publish Codex until per-source opt-in", initial.isEmpty && controller.snapshot() == nil)
        controller.setEnabled(.codex, true)
        controller.setEnabled(.claude, true)
        for _ in 0..<200 {
            if controller.snapshot()?.days.contains(where: { $0.providers["claude"]?.parts.first?.tokens == 3 }) == true,
               controller.snapshot()?.days.contains(where: { $0.providers["codex"]?.parts.first?.tokens == 11 }) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        if let snapshot = controller.snapshot() {
            let week = UsageHistoryPresentation(snapshot: snapshot, state: .init(range: .week))
            let month = UsageHistoryPresentation(snapshot: snapshot, state: .init(range: .month))
            func total(_ presentation: UsageHistoryPresentation, _ source: String) -> Int64 {
                presentation.displayedDays.flatMap { $0.providers[source]?.parts ?? [] }.map(\.tokens).reduce(0, +)
            }
            check("isolated opt-in: Codex 26/41 over 7/30 and separate Claude 3/3",
                  week.displayedDays.count == 7 && month.displayedDays.count == 30 &&
                  total(week, "codex") == 26 && total(month, "codex") == 41 &&
                  total(week, "claude") == 3 && total(month, "claude") == 3)
        } else { check("isolated opt-in produces report", false) }
        controller.setEnabled(.codex, false)
        check("opt-out removes all Codex parts immediately",
              controller.snapshot()?.days.contains(where: { !($0.providers["codex"]?.parts.isEmpty ?? true) }) != true)
        let readsBefore = await calls.sources.filter { $0 == .codex }.count
        controller.request()
        try await Task.sleep(for: .milliseconds(100))
        let readsAfter = await calls.sources.filter { $0 == .codex }.count
        check("post-opt-out refresh does not invoke the Codex reader", readsBefore == readsAfter)
        #endif
        print("codex alpha.13 synthetic: \(checks - fails)/\(checks)")
        exit(fails == 0 ? 0 : 1)
    }

    private actor Calls {
        var sources: [UsageTrendSource] = []
        func add(_ source: UsageTrendSource) { sources.append(source) }
    }
}
