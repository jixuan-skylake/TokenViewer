import Darwin
import Foundation

/// Standalone synthetic runner: compile only HistoryLocal*.swift and this
/// source. No app entry, live logs, discovery, or user preferences.
@main
@MainActor
enum HistoryLocalReaderTests {
    private static let instant = ISO8601DateFormatter()
    private static let now = instant.date(from: "2026-03-11T03:59:59Z")!
    private static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "America/New_York")!
        return value
    }()
    private static var passed = 0
    private static var failed = 0

    private static func check(_ name: String, _ ok: @autoclosure () -> Bool) {
        if ok() { passed += 1 } else { failed += 1; print("FAIL \(name)") }
    }

    private static func root() throws -> URL {
        let privateTmp = "/private/tmp/history-local-fixture.XXXXXX"
        var template = Array(privateTmp.utf8CString)
        guard let name = mkdtemp(&template) else { throw POSIXError(.EIO) }
        return URL(fileURLWithPath: String(cString: name), isDirectory: true)
    }

    private static func use(_ run: (URL) throws -> Void) throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        try run(directory)
    }

    private static func file(_ root: URL, _ name: String = "0.jsonl") -> URL { root.appendingPathComponent(name) }
    private static func write(_ path: URL, _ text: String) throws { try Data(text.utf8).write(to: path, options: .atomic) }
    private static func append(_ path: URL, _ text: String) throws {
        let writer = try FileHandle(forWritingTo: path)
        defer { try? writer.close() }
        _ = try writer.seekToEnd()
        try writer.write(contentsOf: Data(text.utf8))
    }

    private static func claude(_ id: String, _ input: Int64, _ output: Int64 = 0,
                               time: String = "2026-03-08T07:00:00Z", model: String? = nil,
                               read: Int64? = nil, write: Int64? = nil, padding: Int = 0) -> String {
        let m = model.map { #","model":"\#($0)""# } ?? ""
        let r = read.map { #","cache_read_input_tokens":\#($0)"# } ?? ""
        let w = write.map { #","cache_creation_input_tokens":\#($0)"# } ?? ""
        let pad = padding == 0 ? "" : #","content":"\#(String(repeating: "x", count: padding))""#
        return #"{"type":"assistant","timestamp":"\#(time)","message":{"id":"\#(id)"\#(m),"usage":{"input_tokens":\#(input),"output_tokens":\#(output)\#(r)\#(w)}\#(pad)}}"#
    }

    private static func response(_ id: String, _ input: Int64, _ output: Int64, _ cache: Int64,
                                 time: String, model: String? = nil, extra: String = "") -> String {
        let m = model.map { #","model":"\#($0)""# } ?? ""
        return #"{"type":"token_usage_record","timestamp":"\#(time)","response_id":"\#(id)"\#(m),"usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cached_input_tokens":\#(cache)\#(extra)}}"#
    }

    private static func input(_ url: URL, format: HistoryLocalFormat = .claudeAssistantV1,
                              modification: HistoryLocalAdmission.Modification = .qualifiedAppendOnly) -> HistoryLocalInput {
        .admitted(.init(root: url.path, domain: "synthetic-domain", format: format, modification: modification))
    }

    private static func scan(_ reader: inout HistoryLocalReader, _ input: HistoryLocalInput,
                             limits: HistoryLocalLimits = .init(), at date: Date = now,
                             calendar cal: Calendar = calendar) -> HistoryLocalResult {
        reader.scan(input, now: date, calendar: cal, limits: limits)
    }

    private static func sum(_ snapshot: HistoryLocalSnapshot?, days: Int = 31) -> Int64? {
        let start = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -(days - 1), to: now)!)
        let values = snapshot?.days.filter { $0.start >= start }.map(\.observedTokens) ?? []
        return values.isEmpty ? nil : values.reduce(0, +)
    }

    private static func framing() throws {
        try use { dir in
            let row = claude("a", 3, 2)
            let path = file(dir)
            var reader = HistoryLocalReader()
            var limits = HistoryLocalLimits()
            limits.chunkBytes = 9
            limits.lineBytes = row.utf8.count
            try write(path, String(row.prefix(10)))
            let split = scan(&reader, input(dir), limits: limits)
            check("split record is neither parsed nor published", split.snapshot == nil && split.recordAttempts == 0)
            try append(path, String(row.dropFirst(10)) + "\r")
            let cr = scan(&reader, input(dir), limits: limits)
            check("trailing CR remains tentative", cr.snapshot == nil && cr.recordAttempts == 0)
            try append(path, "\n")
            let lf = scan(&reader, input(dir), limits: limits)
            check("inclusive payload cap followed by split CRLF", sum(lf.snapshot) == 5 && lf.recordAttempts == 1)
            let warm = scan(&reader, input(dir), limits: limits)
            check("warm file metadata hit, original watermark", warm.bytesRead == 0 && warm.recordAttempts == 0 &&
                  warm.snapshot?.watermark == lf.snapshot?.watermark)
            let oversized = claude("x", 8, padding: 128)
            try append(path, oversized + "\r")
            let oversizedTail = scan(&reader, input(dir), limits: limits)
            check("discarded oversized partial tail is never decoded", oversizedTail.recordAttempts == 0 &&
                  oversizedTail.issues.contains(.oversizedRecord) && sum(oversizedTail.snapshot) == 5)
            let b = claude("b", 4, 1)
            try append(path, "\n" + b + "\r\n")
            let resumed = scan(&reader, input(dir), limits: limits)
            check("oversize resynchronization reads only newly appended bytes", resumed.bytesRead == b.utf8.count + 3)
            check("oversized gap survives valid independent successor", resumed.issues.contains(.oversizedRecord) &&
                  sum(resumed.snapshot) == 10 && resumed.recordAttempts == 2)
        }
    }

    private static func descriptors() throws {
        try use { dir in
            let outside = file(dir, "unlisted.safe")
            try write(outside, claude("must-not-read", 100) + "\n")
            let symlinkPath = file(dir, "link.jsonl")
            check("fixture leaf link created", symlink(outside.path, symlinkPath.path) == 0)
            let fifo = file(dir, "pipe.jsonl")
            check("fixture FIFO created", mkfifo(fifo.path, 0o600) == 0)
            let alias = file(dir, "alias.jsonl")
            check("fixture hard-link alias created", link(outside.path, alias.path) == 0)
            var reader = HistoryLocalReader()
            let forbidden = scan(&reader, input(dir))
            check("only forbidden leaves: unavailable with no payload read", forbidden.state == .unavailable &&
                  forbidden.bytesRead == 0 && forbidden.issues.contains(.admissionRejected))
            let ancestorLink = file(dir, "linked-scope")
            check("fixture ancestor link created", symlink(dir.path, ancestorLink.path) == 0)
            let linkedChild = ancestorLink.appendingPathComponent("descendant")
            let linked = scan(&reader, input(linkedChild))
            check("ancestor symlink cannot be followed", linked.state == .unavailable && linked.bytesRead == 0)
        }
        try use { dir in
            let path = file(dir)
            let a = claude("a", 5) + "\n"
            let b = claude("b", 7) + "\n"
            try write(path, a)
            let fd = HistoryLocalFiles.openRoot(dir.path)!
            defer { close(fd) }
            let expected = HistoryLocalFiles.inspect(fd, relative: "0.jsonl")!
            try write(path, b)
            check("old admitted identity cannot open replacement", HistoryLocalFiles.openFile(fd, relative: "0.jsonl", expected: expected) == nil)
            var reader = HistoryLocalReader()
            let first = scan(&reader, input(dir))
            try write(path, a)
            let swapped = scan(&reader, input(dir), at: now.addingTimeInterval(1))
            check("equal-size replacement is stale first, original watermark retained",
                  swapped.state == .stale && swapped.issues.contains(.identityChanged) &&
                  swapped.bytesRead == 0 && sum(swapped.snapshot) == 7 && swapped.snapshot?.watermark == first.snapshot?.watermark)
            let rebuilt = scan(&reader, input(dir))
            check("replacement publishes by replacement, not merge", sum(rebuilt.snapshot) == 5)
            try append(path, b)
            check("legal append-only files resume incrementally", scan(&reader, input(dir)).bytesRead == b.utf8.count)
            let writer = try FileHandle(forWritingTo: path)
            try writer.truncate(atOffset: UInt64(a.utf8.count))
            try writer.close()
            let truncated = scan(&reader, input(dir))
            check("same identity truncate retains stale view, no payload", truncated.state == .stale &&
                  sum(truncated.snapshot) == 12 && truncated.bytesRead == 0)
            check("truncate rebuilt from offset zero", sum(scan(&reader, input(dir)).snapshot) == 5)
        }
        try use { dir in
            let path = file(dir)
            let a = claude("a", 5) + "\n", b = claude("b", 7) + "\n"
            try write(path, a)
            var reader = HistoryLocalReader()
            let source = input(dir, modification: .rebuildOnChange)
            check("unproven append contract can admit independently validated records",
                  sum(scan(&reader, source).snapshot) == 5)
            try append(path, b)
            let stale = scan(&reader, source)
            check("size growth alone does not prove an append-only source",
                  stale.state == .stale && stale.bytesRead == 0 && sum(stale.snapshot) == 5)
            let rebuilt = scan(&reader, source)
            check("unproven growth rebuilt from zero without a delta",
                  rebuilt.bytesRead == a.utf8.count + b.utf8.count && sum(rebuilt.snapshot) == 12)
        }
    }

    private static func identityDuringRead() throws {
        try use { dir in
            let path = file(dir)
            try write(path, claude("a", 5) + "\n")
            var reader = HistoryLocalReader()
            let source = input(dir)
            let initial = scan(&reader, source)
            try append(path, claude("b", 7) + "\n")
            // The probe is invoked before framed decode; swap the pathname
            // while pread is still tied to the old owned descriptor.
            var callbacks = 0
            var swapped = false
            let checked = reader.scan(source, now: now, calendar: calendar, cancelled: {
                callbacks += 1
                if callbacks == 12 {
                    do { try write(path, claude("replacement", 19) + "\n"); swapped = true }
                    catch { return true }
                }
                return false
            })
            check("identity-race fixture reached an old-descriptor read", swapped && checked.bytesRead > 0)
            check("identity recheck rolls back tentative observations and offset",
                  checked.state == .stale && checked.issues.contains(.identityChanged) &&
                  sum(checked.snapshot) == 5 && checked.snapshot?.watermark == initial.snapshot?.watermark)
            check("detected change rebuilds instead of mixing old and new epochs", sum(scan(&reader, source).snapshot) == 19)
        }
    }

    private static func dedupAndEpoch() throws {
        try use { dir in
            let t = "2026-03-08T05:00:00Z"
            let a = claude("a", 5, time: t, model: "One") + "\n"
            try write(file(dir, "first.jsonl"), a)
            try write(file(dir, "fork.jsonl"), a + claude("b", 4, time: t) + "\n")
            var reader = HistoryLocalReader()
            let first = scan(&reader, input(dir))
            check("identical cross-file replay dedupes within one domain", sum(first.snapshot) == 9)
            check("unknown model is real unlabeled observation", first.snapshot?.days[0].models.contains { $0.name == nil } == true)
            try append(file(dir, "fork.jsonl"), claude("a", 7, time: t, model: "One") + "\n")
            let conflict = scan(&reader, input(dir))
            check("conflicting replay withdraws prior contribution", sum(conflict.snapshot) == 4 && conflict.issues.contains(.conflictingID))
            try append(file(dir, "first.jsonl"), a)
            check("tombstone prevents later exact replay from re-admitting", sum(scan(&reader, input(dir)).snapshot) == 4)
            try append(file(dir, "first.jsonl"), claude("c", 13, time: t) + "\n")
            var probes = 0
            let aborted = reader.scan(input(dir), now: now, calendar: calendar, cancelled: {
                probes += 1
                return probes >= 13
            })
            check("cancelled synthetic pass after payload read never publishes",
                  aborted.state == .cancelled && aborted.snapshot == nil && aborted.bytesRead > 0)
            let recovery = scan(&reader, input(dir))
            check("cancelled pass cannot commit cursor before adopting data", sum(recovery.snapshot) == 17 && recovery.bytesRead > 0)
            let off = scan(&reader, .disabled)
            check("opt-out clears published and worker state without source IO", off.state == .disabled && off.snapshot == nil &&
                  off.bytesRead == 0 && off.directoryEntries == 0)
            let restarted = scan(&reader, input(dir))
            check("re-enable starts cold and coherently rebuilds", restarted.bytesRead > recovery.bytesRead && sum(restarted.snapshot) == 17)
            let unsupported = scan(&reader, .unsupported(.codex))
            check("unqualified provider is unavailable, not zero", unsupported.state == .unavailable && unsupported.snapshot == nil &&
                  unsupported.directoryEntries == 0)
        }
    }

    private static func caps() throws {
        try use { dir in
            let a = claude("a", 5) + "\n", b = claude("b", 7) + "\n"
            try write(file(dir), a + b)
            var reader = HistoryLocalReader(), l = HistoryLocalLimits()
            l.passBytes = a.utf8.count
            let first = scan(&reader, input(dir), limits: l)
            let second = scan(&reader, input(dir), limits: l)
            check("exact per-pass byte cap checkpoints on newline", first.bytesRead == l.passBytes &&
                  first.issues.contains(.passLimit) && sum(first.snapshot) == 5)
            check("next byte-limited pass resumes without replay", second.bytesRead == b.utf8.count && sum(second.snapshot) == 12)
            reader.disable()
            l.passBytes = 8 << 20
            l.attemptsPerPass = 1
            try write(file(dir), claude("bad", -1) + "\n" + b)
            let rejected = scan(&reader, input(dir), limits: l)
            let accepted = scan(&reader, input(dir), limits: l)
            check("invalid row spends one attempt and advances safely", rejected.recordAttempts == 1 &&
                  rejected.issues.contains(.invalidRecord) && rejected.snapshot == nil && accepted.bytesRead == b.utf8.count)
            check("self-contained observations can follow an invalid independent row", sum(accepted.snapshot) == 7)
        }
        try use { dir in
            let a = claude("a", 5) + "\n", b = claude("b", 4) + "\n"
            try write(file(dir), a + a + b)
            var reader = HistoryLocalReader(), l = HistoryLocalLimits()
            l.retainedUnits = 2 // One event plus one dedup identity.
            let capped = scan(&reader, input(dir), limits: l)
            check("replay doesn't consume retained units; unique N+1 caps", sum(capped.snapshot) == 5 &&
                  capped.recordAttempts == 3 && capped.issues.contains(.generationLimit))
            let frozen = scan(&reader, input(dir), limits: l)
            check("unchanged capped generation does not reread or refresh its watermark", frozen.bytesRead == 0 &&
                  frozen.state == .stale && sum(frozen.snapshot) == 5 && frozen.snapshot?.watermark == capped.snapshot?.watermark)
            try append(file(dir), claude("c", 10) + "\n")
            let early = scan(&reader, input(dir), limits: l)
            let earlyAgain = scan(&reader, input(dir), limits: l)
            check("growth permits one early rebuilt capped generation per date without mixing", early.bytesRead > 0 &&
                  earlyAgain.bytesRead == 0 && sum(early.snapshot) == 5)
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
            let rolled = scan(&reader, input(dir), limits: l, at: tomorrow)
            check("calendar rollover permits one new bounded generation", rolled.bytesRead > 0 && sum(rolled.snapshot) == 5)
            reader.disable()
            l.retainedUnits = 50_000
            l.generationBytes = a.utf8.count
            let coldByteCap = scan(&reader, input(dir), limits: l)
            check("cold byte cap can commit exact safe prefix and then halt", coldByteCap.bytesRead == a.utf8.count &&
                  coldByteCap.issues.contains(.generationLimit) && sum(coldByteCap.snapshot) == 5)
            check("cold byte cap does not loop", scan(&reader, input(dir), limits: l).bytesRead == 0)
        }
        try use { dir in
            try write(file(dir, "a.jsonl"), claude("a", 5) + "\n")
            try write(file(dir, "b.jsonl"), claude("b", 7) + "\n")
            var l = HistoryLocalLimits()
            l.entries = 1
            var reader = HistoryLocalReader()
            let capped = scan(&reader, input(dir), limits: l)
            check("enumeration cap is spent before N+1", capped.directoryEntries == 1 &&
                  capped.issues.contains(.enumerationLimited) && (sum(capped.snapshot) == 5 || sum(capped.snapshot) == 7))
            reader.disable()
            l.entries = 2_048
            l.checkpoints = 1
            let checkpointCap = scan(&reader, input(dir), limits: l)
            check("checkpoint inventory holds no second cursor at N+1", checkpointCap.issues.contains(.generationLimit) &&
                  (sum(checkpointCap.snapshot) == 5 || sum(checkpointCap.snapshot) == 7))
            reader.disable()
            l.passSeconds = 0
            let elapsed = reader.scan(input(dir), now: now, calendar: calendar, limits: l, clock: { 5 })
            check("elapsed budget before work means zero IO and no zero chart", elapsed.bytesRead == 0 &&
                  elapsed.directoryEntries == 0 && elapsed.snapshot == nil && elapsed.issues.contains(.passLimit))
        }
    }

    private static func oracle() throws {
        try use { aDir in try use { cDir in
            let past30 = claude("old", 100, time: "2026-02-09T04:59:59Z", model: "a")
            let edge30 = claude("edge30", 2, 1, time: "2026-02-09T05:00:00Z", model: "a")
            let day3 = claude("day3", 3, 1, time: "2026-03-04T04:59:59Z", model: "a")
            let day4 = claude("day4", 4, 2, time: "2026-03-04T05:00:00Z", model: "a")
            let day7 = claude("day7", 10, 4, time: "2026-03-08T04:59:59Z", model: "a", read: 3, write: 2)
            let day8a = claude("day8a", 5, 2, time: "2026-03-08T05:00:00Z", model: "a", read: 4, write: 0)
            let day8b = claude("day8b", 8, 1, time: "2026-03-08T07:00:00Z", model: "b", read: 0, write: 1)
            try write(file(aDir), [past30, edge30, day3, day4, day7, day7, day8a, day8b, ""].joined(separator: "\n"))
            // Same hand oracle represented as independent synthetic responses,
            // not as unqualified cumulative observations.
            try write(file(cDir), [
                response("x1", 12, 3, 5, time: "2026-03-08T04:58:00Z", model: "x"),
                response("y", 20, 4, 8, time: "2026-03-08T06:59:59Z", model: "y"),
                response("unknown", 6, 2, 2, time: "2026-03-09T03:59:59Z"),
                response("x2", 9, 1, 0, time: "2026-03-09T04:01:00Z", model: "x",
                         extra: #","reasoning_output_tokens":1,"total_tokens":10"#), ""
            ].joined(separator: "\n"))
            var a = HistoryLocalReader(), c = HistoryLocalReader()
            let cs = scan(&c, input(cDir, format: .codexResponseFixtureV1))
            let asnap = scan(&a, input(aDir))
            let combined7 = (sum(asnap.snapshot, days: 7) ?? -1) + (sum(cs.snapshot, days: 7) ?? -1)
            let combined30 = (sum(asnap.snapshot, days: 30) ?? -1) + (sum(cs.snapshot, days: 30) ?? -1)
            check("7-day oracle 103 observed", combined7 == 103)
            check("30-day oracle 110 observed", combined30 == 110)
            check("unknown Codex delta excludes double-count and cache writes remain unreported",
                  cs.snapshot?.days.flatMap(\.models).first { $0.name == nil }?.counts ==
                  (try? HistoryLocalCounts(input: 4, output: 2, cacheRead: 2, cacheWrite: nil)))
            check("missing day without evidence has no fabricated zero", cs.snapshot?.days.last?.start != calendar.startOfDay(for: now))
            var utc = calendar
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            let rebucket = scan(&c, input(cDir, format: .codexResponseFixtureV1), calendar: utc)
            check("timezone projection rebuckets from retained normalized timestamps", rebucket.bytesRead == 0 &&
                  rebucket.snapshot?.days.last?.observedTokens == 18 && rebucket.snapshot?.watermark == cs.snapshot?.watermark &&
                  rebucket.snapshot?.calendar.timeZone == utc.timeZone && cs.snapshot?.calendar.timeZone == calendar.timeZone)
            print("oracle: \(combined7) / \(combined30) observed (partial)")
            try append(file(cDir), #"{"type":"event_msg","payload":{"type":"token_count","info":null}}"# + "\n")
            let mixed = scan(&c, input(cDir, format: .codexResponseFixtureV1))
            check("overlapping legacy input withdraws synthetic response generation", mixed.snapshot == nil &&
                  mixed.state == .unavailable && mixed.issues.contains(.overlappingFormat))
            check("known mixed source is not retried until explicit readmission",
                  scan(&c, input(cDir, format: .codexResponseFixtureV1)).bytesRead == 0)
        } }
    }

    private static func rebucketDuringExpiredReplacementCheck() throws {
        try use { dir in
            let at = now.addingTimeInterval(-10 * 3600)
            let path = file(dir)
            let time = "2026-03-08T04:30:00Z" // Different local day in New York and UTC.
            try write(path, claude("ny-original", 5, time: time) + "\n")
            var reader = HistoryLocalReader()
            let source = input(dir)
            let initial = scan(&reader, source, at: at)
            var utc = calendar
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            try write(path, claude("utc-replacement", 9, time: time) + "\n")
            var checks = 0
            // Enough cooperative checkpoints for the old eager projection,
            // but not enough to inspect the tracked replacement.
            let expired = reader.scan(source, now: at.addingTimeInterval(1), calendar: utc, clock: {
                checks += 1
                return checks >= 6 ? 1 : 0
            })
            check("timezone replacement probe expires before validating payload",
                  expired.state == .stale && expired.issues.contains(.passLimit) && expired.bytesRead == 0 &&
                  expired.snapshot?.days.first?.observedTokens == 5)
            check("expired replacement check retains the old validated calendar, day and watermark",
                  expired.snapshot?.calendar.timeZone == initial.snapshot?.calendar.timeZone &&
                  expired.snapshot?.days.first?.start == initial.snapshot?.days.first?.start &&
                  expired.snapshot?.watermark == initial.snapshot?.watermark)
            let replacement = scan(&reader, source, at: at.addingTimeInterval(2), calendar: utc)
            check("detected replacement is still stale under the originally validated calendar",
                  replacement.state == .stale && replacement.issues.contains(.identityChanged) &&
                  replacement.snapshot?.calendar.timeZone == calendar.timeZone)
            let rebuilt = scan(&reader, source, at: at.addingTimeInterval(3), calendar: utc)
            check("validated replacement can publish fresh UTC buckets",
                  rebuilt.state == .current && rebuilt.snapshot?.calendar.timeZone == utc.timeZone &&
                  rebuilt.snapshot?.days.first?.observedTokens == 9)
        }
    }

    private static func validatedEmptyReplacement() throws {
        try use { dir in
            let path = file(dir)
            try write(path, claude("will-be-truncated", 5) + "\n")
            var reader = HistoryLocalReader()
            let source = input(dir)
            let initial = scan(&reader, source)
            let writer = try FileHandle(forWritingTo: path)
            try writer.truncate(atOffset: 0)
            try writer.close()
            let stale = scan(&reader, source, at: now.addingTimeInterval(1))
            check("detected truncation retains prior result as stale",
                  stale.state == .stale && stale.issues.contains(.identityChanged) && sum(stale.snapshot) == 5)
            var noTime = HistoryLocalLimits()
            noTime.passSeconds = 0
            let expired = scan(&reader, source, limits: noTime, at: now.addingTimeInterval(2))
            check("unfinished empty rebuild retains original stale watermark",
                  expired.state == .stale && expired.issues.contains(.passLimit) &&
                  expired.snapshot?.watermark == initial.snapshot?.watermark && sum(expired.snapshot) == 5)
            let empty = scan(&reader, source, at: now.addingTimeInterval(3))
            check("fully checked empty file clears pre-truncation result but does not fabricate zero",
                  empty.state == .unknown && empty.snapshot == nil && empty.bytesRead == 0)
            check("cleared stale result cannot reappear on an unchanged empty source",
                  scan(&reader, source).snapshot == nil)
        }
        try use { dir in
            let path = file(dir)
            try write(path, claude("prior", 7) + "\n")
            var reader = HistoryLocalReader()
            let source = input(dir)
            let initial = scan(&reader, source)
            // A physically readable but unterminated record is not complete
            // evidence that the new generation has no qualifying rows.
            try write(path, #"{"type":"user"}"#)
            _ = scan(&reader, source, at: now.addingTimeInterval(1))
            let partial = scan(&reader, source, at: now.addingTimeInterval(2))
            check("replacement with incomplete EOF retains original stale result",
                  partial.state == .stale && partial.recordAttempts == 0 && partial.bytesRead > 0 &&
                  sum(partial.snapshot) == 7 && partial.snapshot?.watermark == initial.snapshot?.watermark)
            try append(path, "\n")
            let ignored = scan(&reader, source, at: now.addingTimeInterval(3))
            check("closed ignored-only replacement clears stale without displaying zero",
                  ignored.state == .unknown && ignored.snapshot == nil && ignored.recordAttempts == 1)

            try write(path, claude("second-prior", 11) + "\n")
            _ = scan(&reader, source)
            let next = scan(&reader, source)
            let failedPath = file(dir, "denied.jsonl")
            check("synthetic symlink created for failed replacement variant",
                  symlink(dir.appendingPathComponent("nonexistent").path, failedPath.path) == 0)
            // Replace the tracked file with an invalid row and an omitted leaf.
            try write(path, "{invalid}\n")
            _ = scan(&reader, source, at: now.addingTimeInterval(4))
            let failed = scan(&reader, source, at: now.addingTimeInterval(5))
            check("invalid row and omitted leaf cannot establish an empty replacement",
                  failed.state == .stale && sum(failed.snapshot) == 11 &&
                  failed.snapshot?.watermark == next.snapshot?.watermark &&
                  failed.issues.contains(.invalidRecord) && failed.issues.contains(.omittedEntries))
        }
    }

    private static func scopeSwitch() throws {
        try use { dir in
            let path = file(dir)
            try write(path, claude("same", 5) + "\n")
            var reader = HistoryLocalReader()
            let old = scan(&reader, input(dir))
            try write(path, claude("same", 7) + "\n")
            let separate = HistoryLocalInput.admitted(.init(root: dir.path, domain: "separately-admitted-synthetic-scope",
                                                            format: .claudeAssistantV1))
            let next = scan(&reader, separate)
            check("changing admitted scope never consults or merges the prior dedup ledger",
                  sum(old.snapshot) == 5 && sum(next.snapshot) == 7 && !next.issues.contains(.conflictingID))
        }
    }

    private static func strictAndEmpty() throws {
        try use { dir in
            var reader = HistoryLocalReader()
            try write(file(dir), "")
            let empty = scan(&reader, input(dir))
            check("empty eligible source is unknown, not zero", empty.state == .unknown && empty.snapshot == nil)
            let a = claude("a", 1).replacingOccurrences(of: #""input_tokens":1"#, with: #""input_tokens":1e0"#)
            let b = claude("b", 1).replacingOccurrences(of: #""input_tokens":1"#, with: #""input_tokens":9223372036854775808"#)
            let badDate = claude("bad-date", 5, time: "2026-02-30T01:00:00Z")
            try append(file(dir), [a, b, badDate, ""].joined(separator: "\n"))
            let invalid = scan(&reader, input(dir))
            check("strict integer lexemes, count range and malformed civil dates rejected",
                  invalid.recordAttempts == 3 && invalid.snapshot == nil && invalid.issues.contains(.invalidRecord))
            try append(file(dir), claude("huge", .max) + "\n" + claude("more", 1, model: "different") + "\n")
            let overflow = scan(&reader, input(dir))
            check("combined day overflow suppresses the day", overflow.snapshot == nil && overflow.issues.contains(.aggregateOverflow))
        }
    }

    static func main() throws {
        try framing()
        try descriptors()
        try identityDuringRead()
        try dedupAndEpoch()
        try caps()
        try oracle()
        try rebucketDuringExpiredReplacementCheck()
        try validatedEmptyReplacement()
        try scopeSwitch()
        try strictAndEmpty()
        print("\(passed)/\(passed + failed) assertions passed")
        exit(failed == 0 ? 0 : 1)
    }
}
