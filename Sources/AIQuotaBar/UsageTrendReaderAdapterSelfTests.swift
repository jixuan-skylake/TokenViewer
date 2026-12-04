#if USAGE_TREND_ADAPTER_TEST
import Foundation

@main
enum UsageTrendReaderAdapterSelfTests {
    static func main() async throws {
        // The controlled root is created by this fixture. Never open the
        // user's Claude or Codex paths in this executable.
        // The descriptor guard intentionally rejects /var and /tmp symlinks.
        let path = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("tokenviewer-trend-adapter-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: path) }
        let first = """
        {"type":"assistant","timestamp":"2026-03-08T10:00:00Z","message":{"id":"fixture-a","model":"fixture-model","usage":{"input_tokens":10,"output_tokens":4,"cache_read_input_tokens":3,"cache_creation_input_tokens":2}}}
        """
        let file = path.appendingPathComponent("fixture.jsonl")
        try Data((first + "\n" + first + "\n").utf8).write(to: file)
        let adapter = UsageTrendReaderAdapter(admissions: [
            .claude: .init(root: path.path, domain: "fixture-domain", format: .claudeAssistantV1)
        ])
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-03-10T10:00:00Z")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = cal.startOfDay(for: iso.date(from: "2026-03-08T10:00:00Z")!)
        var checks = 0
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            checks += 1
            if !ok { failures += 1; print("FAIL " + label) }
        }
        let id = UUID()
        let result = await adapter.load(.claude, epoch: id, calendar: cal, now: now)
        check(result?.days[start]?.parts.first?.tokens == 19 &&
              result?.days[start]?.parts.first?.model == "fixture-model",
              "timestamp, model, formula and duplicate message project from real record shape")
        check(result?.days[start]?.coverage == .partial && result?.missingCoverage == .unknown,
              "qualified local records are observed but do not imply complete hosted usage")
        let unsupported = await adapter.load(.codex, epoch: UUID(), calendar: cal, now: now)
        check(adapter.supported == [.claude] && unsupported == nil, "unqualified source has no IO or numeric result")
        try Data().write(to: file, options: .atomic)
        let replaced = await adapter.load(.claude, epoch: id, calendar: cal, now: now)
        let emptyReplacement = await adapter.load(.claude, epoch: id, calendar: cal, now: now)
        check(replaced?.days[start]?.staleSince != nil &&
              emptyReplacement?.days.isEmpty == true && emptyReplacement?.missingCoverage == .unknown,
              "a validated empty replacement clears the old subtotal in the same opt-in epoch")
        await adapter.retire(.claude, epoch: id)
        try FileManager.default.removeItem(at: file)
        let empty = await adapter.load(.claude, epoch: UUID(), calendar: cal, now: now)
        check(empty?.days.isEmpty == true && empty?.missingCoverage == .unknown,
              "new opt-in does not carry old events or substitute verified zero")
        print("usage trend reader adapter \(checks - failures)/\(checks)")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
