import Darwin
import Foundation
import CryptoKit

/// One independently qualified provider/usage domain per reader. A root and
/// format must be admitted by the caller; there is no discovery or default.
struct HistoryLocalAdmission: Equatable, Sendable {
    enum Modification: Equatable, Sendable {
        case rebuildOnChange
        /// Admit only if the source contract proves append-only growth.
        /// Metadata by itself cannot distinguish append from rewrite-plus-grow.
        case qualifiedAppendOnly
    }
    let root: String
    let domain: String
    let format: HistoryLocalFormat
    var modification: Modification = .rebuildOnChange
}

enum HistoryLocalInput: Equatable, Sendable {
    case disabled
    case unsupported(HistoryLocalProvider)
    case admitted(HistoryLocalAdmission)
}

enum HistoryLocalIssue: String, Hashable, Sendable {
    case admissionRejected, identityChanged, enumerationLimited, omittedEntries
    case passLimit, generationLimit, oversizedRecord, invalidRecord, conflictingID, overlappingFormat
    case aggregateOverflow
}

struct HistoryLocalSnapshot: Sendable {
    enum Coverage: Sendable { case partial }
    struct Model: Sendable {
        let name: String?
        let counts: HistoryLocalCounts
    }
    struct Day: Sendable {
        let start: Date
        let models: [Model]
        let observedTokens: Int64
        // Missing days have no numeric value. No source in this package has
        // independent evidence sufficient to claim complete coverage.
        let coverage: Coverage = .partial
    }
    let provider: HistoryLocalProvider
    /// Day boundaries in a stale snapshot still use its original calendar.
    let calendar: Calendar
    let days: [Day]
    let watermark: Date
}

struct HistoryLocalResult: Sendable {
    enum State: Equatable, Sendable { case disabled, unavailable, unknown, current, stale, cancelled }
    let state: State
    let snapshot: HistoryLocalSnapshot?
    let issues: Set<HistoryLocalIssue>
    let bytesRead: Int
    let recordAttempts: Int
    let directoryEntries: Int
}

struct HistoryLocalLimits: Sendable {
    var entries = 2_048
    var checkpoints = 512
    var lineBytes = 64 << 10
    var passBytes = 8 << 20
    var passSeconds = 0.250
    var attemptsPerPass = 4_096
    var generationBytes = 128 << 20
    var retainedUnits = 50_000
    // Conservative accounted estimate, below the plan's memory target so
    // the value-copy transaction, old snapshots and scratch have headroom.
    var retainedEstimateBytes = 8 << 20
    var chunkBytes = 16 << 10

    var bounded: Self {
        let production = Self()
        return Self(entries: max(1, min(entries, production.entries)),
                    checkpoints: max(1, min(checkpoints, production.checkpoints)),
                    lineBytes: max(1, min(lineBytes, production.lineBytes)),
                    passBytes: max(1, min(passBytes, production.passBytes)),
                    passSeconds: passSeconds.isFinite ? max(0, min(passSeconds, production.passSeconds)) : production.passSeconds,
                    attemptsPerPass: max(1, min(attemptsPerPass, production.attemptsPerPass)),
                    generationBytes: max(1, min(generationBytes, production.generationBytes)),
                    retainedUnits: max(1, min(retainedUnits, production.retainedUnits)),
                    retainedEstimateBytes: max(1, min(retainedEstimateBytes, production.retainedEstimateBytes)),
                    chunkBytes: max(1, min(chunkBytes, production.chunkBytes)))
    }
}

/// Synchronous state value, intended for one serialized, off-main worker.
/// An aborted pass never commits. The owner must also gate asynchronous
/// delivery by its own enablement/request generation before adopting the value.
/// No persisted cache, retained handles, credentials, or raw record bodies.
struct HistoryLocalReader: Sendable {
    private typealias Files = HistoryLocalFiles
    private enum Abort: Error { case cancelled, unavailable, changed }
    private enum IdentityEntry: Sendable {
        case event(HistoryLocalEvent, futureAtAdmission: Bool)
        case conflict(Date)
    }
    private struct Cursor: Sendable {
        var stamp: Files.Stamp
        var committed: Int64 = 0
        var discardCursor: Int64?
        var atEOF = false
    }
    private struct Generation: Sendable {
        var rootID: Files.Identity?
        var catalog: [Files.Candidate] = []
        var discover = true
        var inventoryLimited = false
        var cursors: [String: Cursor] = [:]
        var ledger: [SHA256.Digest: IdentityEntry] = [:]
        var units = 0
        var accounted = 0
        var bytes = 0
        var capped = false
        var projected = false
        var needsProjection = false
        var mutationAt: Date?
        var issues: Set<HistoryLocalIssue> = []
    }

    private enum Action {
        case ignored, bad, oversized, mixed, observation(HistoryLocalProjection.Observation)
    }
    private struct Frame {
        let endingAt: Int64
        let action: Action
    }

    private final class Pass {
        let limits: HistoryLocalLimits
        let deadline: TimeInterval
        let clock: () -> TimeInterval
        let cancelled: () -> Bool
        var bytes = 0
        var attempts = 0
        var entries = 0
        var paused = false
        var completeInventory = false
        var checkedFiles: Set<String> = []

        init(_ limits: HistoryLocalLimits, clock: @escaping () -> TimeInterval, cancelled: @escaping () -> Bool) {
            self.limits = limits
            self.clock = clock
            self.cancelled = cancelled
            deadline = clock() + limits.passSeconds
        }
        func checkCancellation() throws { if cancelled() { throw Abort.cancelled } }
        func canWork() -> Bool { !cancelled() && clock() < deadline }
    }

    private var admission: HistoryLocalAdmission?
    private var generation = Generation()
    private var lastGood: HistoryLocalSnapshot?
    private var mustRebuild = false
    private var capDay: Date?
    private var earlyReplacementDay: Date?
    private var lastCalendar: Calendar?
    private var windowStart: Date?

    mutating func disable() { self = Self() }

    mutating func scan(_ input: HistoryLocalInput, now: Date, calendar: Calendar, limits: HistoryLocalLimits = .init(),
                       clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                       cancelled: @escaping () -> Bool = { false }) -> HistoryLocalResult {
        let source: HistoryLocalAdmission
        switch input {
        case .disabled:
            disable()
            return .init(state: .disabled, snapshot: nil, issues: [], bytesRead: 0, recordAttempts: 0, directoryEntries: 0)
        case .unsupported:
            disable()
            return .init(state: .unavailable, snapshot: nil, issues: [], bytesRead: 0, recordAttempts: 0, directoryEntries: 0)
        case .admitted(let admitted): source = admitted
        }
        let pass = Pass(limits.bounded, clock: clock, cancelled: cancelled)
        var work = self
        if source != admission {
            work.disable()
            work.admission = source
        }
        do {
            try pass.checkCancellation()
            let result = try work.advance(source, now: now, calendar: calendar, pass: pass)
            try pass.checkCancellation()
            self = work
            return result
        } catch Abort.cancelled {
            return result(.cancelled, snapshot: nil, issues: [], pass: pass)
        } catch {
            if cancelled() { return result(.cancelled, snapshot: nil, issues: [], pass: pass) }
            // A failed pass discards *all* its tentative rows and cursors.
            // On the next authorized pass, rebuild rather than merge a
            // previous generation into replacement/truncation observations.
            if source != admission { disable(); admission = source }
            let changed = (error as? Abort) == .changed
            mustRebuild = true
            return result(lastGood == nil ? .unavailable : .stale, snapshot: lastGood,
                          issues: generation.issues.union([changed ? .identityChanged : .admissionRejected]), pass: pass)
        }
    }

    private func result(_ state: HistoryLocalResult.State, snapshot: HistoryLocalSnapshot?,
                        issues: Set<HistoryLocalIssue>, pass: Pass) -> HistoryLocalResult {
        .init(state: state, snapshot: snapshot, issues: issues, bytesRead: pass.bytes,
              recordAttempts: pass.attempts, directoryEntries: pass.entries)
    }

    private mutating func advance(_ source: HistoryLocalAdmission, now: Date, calendar: Calendar,
                                  pass: Pass) throws -> HistoryLocalResult {
        guard !source.domain.isEmpty, source.domain.utf8.count <= 256, now.timeIntervalSinceReferenceDate.isFinite else {
            throw Abort.unavailable
        }
        if generation.issues.contains(.overlappingFormat) {
            return result(.unavailable, snapshot: nil, issues: generation.issues, pass: pass)
        }
        if !pass.canWork() { return result(lastGood == nil ? .unknown : .stale, snapshot: lastGood,
                                           issues: [.passLimit], pass: pass) }
        let today = calendar.startOfDay(for: now)
        guard let oldest = calendar.date(byAdding: .day, value: -30, to: today) else { throw Abort.unavailable }
        let start = calendar.startOfDay(for: oldest)
        guard start < today, today <= now else { throw Abort.unavailable }
        guard let root = Files.openRoot(source.root) else { throw Abort.unavailable }
        defer { close(root) }
        guard let rootID = Files.stamp(root)?.id else { throw Abort.unavailable }
        let beganCapped = generation.capped
        var replaced = false
        if mustRebuild || (generation.capped && capDay != today) {
            generation = Generation()
            mustRebuild = false
            replaced = true
        }
        if let previous = generation.rootID, previous != rootID { throw Abort.changed }
        generation.rootID = rootID
        if generation.capped, earlyReplacementDay != today,
           appendDetected(root, pass: pass) {
            earlyReplacementDay = today
            generation = Generation(rootID: rootID)
            replaced = true
        }
        if lastCalendar != calendar || windowStart != start {
            // A changed timezone only rebuckets previously admitted
            // timestamps. It cannot establish coverage for newly visible days.
            if source.format != .codexRolloutV171Response, let prior = windowStart, start > prior,
               !(try prune(before: start, pass: pass)) {
                return result(lastGood == nil ? .unknown : .stale, snapshot: lastGood,
                              issues: generation.issues.union([.passLimit]), pass: pass)
            }
            lastCalendar = calendar
            windowStart = start
            generation.needsProjection = true
        }
        if !generation.capped {
            try scanFiles(root, source: source, start: start, now: now, pass: pass)
        }
        if generation.capped { capDay = today }

        try pass.checkCancellation()
        guard pass.canWork() else {
            // Each staged file was checked under the anchored descriptor.
            // Do not reopen paths or publish after the cooperative deadline;
            // the pending projection resumes only after next-pass validation.
            return result(lastGood == nil ? .unknown : .stale, snapshot: lastGood,
                          issues: generation.issues.union([.passLimit]), pass: pass)
        }
        guard let recheck = Files.openRoot(source.root) else { throw Abort.changed }
        let sameRoot = Files.stamp(recheck)?.id == rootID
        close(recheck)
        guard sameRoot else { throw Abort.changed }

        // Do not re-date the last validated snapshot if a file budget
        // prevented validating its tracked sources under this pass.
        if generation.needsProjection, let prior = lastGood, prior.calendar != calendar,
           !generation.cursors.keys.allSatisfy(pass.checkedFiles.contains) {
            return result(.stale, snapshot: prior,
                          issues: generation.issues.union(pass.paused ? [.passLimit] : []), pass: pass)
        }
        if generation.needsProjection,
           !(try project(source.format.provider, start: start, now: now, calendar: calendar, pass: pass)) {
            return result(lastGood == nil ? .unknown : .stale, snapshot: lastGood,
                          issues: generation.issues.union([.passLimit]), pass: pass)
        }
        // A replacement which is fully inventoried and checked may have no
        // qualifying observations at all. Retire the prior generation only
        // when every candidate reached a clean record boundary, not merely
        // physical EOF with a partial tail or a skipped record.
        if lastGood != nil, generation.ledger.isEmpty, pass.completeInventory,
           !generation.capped, !pass.paused, generation.issues.isEmpty,
           generation.catalog.allSatisfy({ file in
               guard pass.checkedFiles.contains(file.path), let cursor = generation.cursors[file.path] else { return false }
               return cursor.atEOF && cursor.committed == cursor.stamp.size && cursor.discardCursor == nil
           }) {
            lastGood = nil
            generation.projected = true
        }
        let issues = generation.issues.union(pass.paused ? [.passLimit] : [])
        let state: HistoryLocalResult.State
        if generation.issues.contains(.overlappingFormat) || (lastGood == nil && generation.issues.contains(.admissionRejected)) {
            state = .unavailable
        } else if lastGood == nil { state = .unknown }
        else { state = generation.projected && !(beganCapped && !replaced) ? .current : .stale }
        return result(state, snapshot: lastGood, issues: issues, pass: pass)
    }

    private func appendDetected(_ root: Int32, pass: Pass) -> Bool {
        for file in generation.catalog {
            guard pass.canWork(), pass.entries < pass.limits.entries else { break }
            pass.entries += 1
            let old = generation.cursors[file.path]?.stamp ?? file.stamp
            if let new = Files.inspect(root, relative: file.path), new.type == S_IFREG,
               new.id == old.id, new.size > old.size { return true }
        }
        return false
    }

    private mutating func scanFiles(_ root: Int32, source: HistoryLocalAdmission, start: Date, now: Date, pass: Pass) throws {
        let codexRollout = source.format == .codexRolloutV171Response
        // Antigravity 的 brain 目录里绝大多数条目是步骤输出与沙箱文件，只有每个会话下
        // 唯一一份原始 transcript.jsonl 计费。目录剪枝与文件准入都由格式契约决定，
        // 其它格式继续使用默认的全准入目录遍历。
        let antigravity = source.format == .antigravityTranscriptV1
        if generation.discover {
            let catalog = Files.catalog(root, entries: max(0, pass.limits.entries - pass.entries),
                                        files: pass.limits.checkpoints,
                                        admitDirectory: { !antigravity || HistoryLocalFormat.allowsAntigravityDirectory($0) },
                                        admitFile: { path in
                                            if codexRollout { return HistoryLocalFormat.originalCodexThread(in: path) != nil }
                                            if antigravity { return HistoryLocalFormat.originalAntigravityConversation(in: path) != nil }
                                            return true
                                        },
                                        shouldContinue: pass.canWork)
            pass.entries += catalog.entries
            try pass.checkCancellation()
            if catalog.gap {
                generation.issues.insert(.omittedEntries)
                if catalog.files.isEmpty { generation.issues.insert(.admissionRejected) }
            }
            if !catalog.files.isEmpty { generation.issues.remove(.admissionRejected) }
            if catalog.limited {
                generation.issues.insert(.enumerationLimited)
                generation.inventoryLimited = pass.canWork()
                var known = Dictionary(uniqueKeysWithValues: generation.catalog.map { ($0.path, $0) })
                for file in catalog.files {
                    if known[file.path] != nil || known.count < pass.limits.checkpoints { known[file.path] = file }
                }
                generation.catalog = Files.newestFirst(Array(known.values))
            } else {
                let paths = Set(catalog.files.map(\.path))
                guard generation.cursors.keys.allSatisfy(paths.contains) else { throw Abort.changed }
                generation.catalog = catalog.files
                generation.inventoryLimited = false
                generation.issues.remove(.enumerationLimited)
                if !catalog.gap {
                    pass.completeInventory = true
                    generation.issues.remove(.omittedEntries)
                    generation.issues.remove(.admissionRejected)
                }
            }
            generation.discover = false
        }
        let decoder = HistoryLocalProjection()
        for file in generation.catalog {
            try pass.checkCancellation()
            guard pass.canWork(), pass.bytes < pass.limits.passBytes, pass.attempts < pass.limits.attemptsPerPass else {
                pass.paused = true
                return
            }
            guard let stamp = Files.inspect(root, relative: file.path), stamp.type == S_IFREG else { throw Abort.changed }
            let previous = generation.cursors[file.path]
            if previous == nil && stamp.id != file.stamp.id { throw Abort.changed }
            if let previous, previous.stamp != stamp {
                guard previous.stamp.id == stamp.id, stamp.size > previous.stamp.size,
                      source.modification == .qualifiedAppendOnly else { throw Abort.changed }
            } else if previous?.atEOF == true {
                pass.checkedFiles.insert(file.path)
                continue
            }
            if previous == nil && generation.cursors.count >= pass.limits.checkpoints {
                cap()
                return
            }
            guard let fd = Files.openFile(root, relative: file.path, expected: stamp) else { throw Abort.changed }
            defer { close(fd) }
            var cursor = previous ?? Cursor(stamp: stamp)
            cursor.stamp = stamp
            cursor.atEOF = false
            // Codex 用文件名里的线程 ID，Antigravity 用路径里的会话 UUID；两者都作为
            // 解码时的命名空间，保证跨文件的同名步骤/响应不会互相冲突。
            let originalThread = codexRollout ? HistoryLocalFormat.originalCodexThread(in: file.path)
                : antigravity ? HistoryLocalFormat.originalAntigravityConversation(in: file.path) : nil
            let stage = try frames(fd, cursor: cursor, decoder: decoder, format: source.format,
                                   originalThread: originalThread, pass: pass)
            guard Files.stamp(fd) == stamp, Files.inspect(root, relative: file.path) == stamp else { throw Abort.changed }
            pass.checkedFiles.insert(file.path)
            var appliedAll = true
            for frame in stage.frames {
                try pass.checkCancellation()
                guard pass.canWork() else { pass.paused = true; appliedAll = false; break }
                if !apply(frame.action, start: start, now: now, limits: pass.limits) { appliedAll = false; break }
                cursor.committed = frame.endingAt
                cursor.discardCursor = nil
            }
            if appliedAll {
                cursor.discardCursor = stage.discardCursor
                cursor.atEOF = stage.atEOF
                if stage.overflowed { generation.issues.insert(.oversizedRecord) }
            }
            generation.cursors[file.path] = cursor
            if !cursor.atEOF && generation.bytes >= pass.limits.generationBytes { cap() }
            if generation.capped { return }
        }
        if generation.inventoryLimited { cap() }
        else { generation.discover = true }
    }

    private mutating func cap() {
        generation.capped = true
        generation.issues.insert(.generationLimit)
    }

    private mutating func apply(_ action: Action, start: Date, now: Date, limits: HistoryLocalLimits) -> Bool {
        switch action {
        case .ignored: return true
        case .bad: generation.issues.insert(.invalidRecord); return true
        case .oversized: generation.issues.insert(.oversizedRecord); return true
        case .mixed:
            // No independent attribution can prove overlap did not occur.
            generation.issues.insert(.overlappingFormat)
            generation.ledger.removeAll()
            lastGood = nil
            generation.needsProjection = true
            generation.projected = true
            generation.mutationAt = now
            cap()
            return false
        case .observation(let parsed):
            let event = parsed.event
            if let previous = generation.ledger[parsed.identity] {
                if case let .event(prior, _) = previous, prior != event {
                    generation.ledger[parsed.identity] = .conflict(min(now, max(prior.time, event.time)))
                    generation.units -= 1 // Keep the identity tombstone, withdraw the observation.
                    generation.accounted -= prior.model?.utf8.count ?? 0
                    lastGood = nil // Never display a known-invalid subtotal during deferred projection.
                    generation.issues.insert(.conflictingID)
                    generation.needsProjection = true
                    generation.mutationAt = now
                }
                return true
            }
            // An original and its re-dated replay can straddle the window.
            // Keep bounded comparison evidence across the observed source,
            // even if the older row can never be shown. Future rows stay
            // non-displayable but can still disqualify an ambiguous identity.
            let future = event.time > now
            if future { generation.issues.insert(.invalidRecord) }
            guard event.responseEvidence != nil || (event.time >= start && !future) else { return true }
            let estimate = 512 + (event.model?.utf8.count ?? 0)
            guard generation.units + 2 <= limits.retainedUnits, generation.accounted + estimate <= limits.retainedEstimateBytes else {
                cap()
                return false
            }
            generation.units += 2 // One normalized record and one dedup entry.
            generation.accounted += estimate
            generation.ledger[parsed.identity] = .event(event, futureAtAdmission: future)
            generation.needsProjection = true
            generation.mutationAt = now
            return true
        }
    }

    /// Age out evidence only when it leaves the 31-day horizon. Never free
    /// in-window identity tombstones to squeeze more input into a capped run.
    private mutating func prune(before start: Date, pass: Pass) throws -> Bool {
        var expired: [(SHA256.Digest, Int, Int)] = []
        for (index, item) in generation.ledger.enumerated() {
            if index.isMultiple(of: 32) {
                try pass.checkCancellation()
                if !pass.canWork() { return false }
            }
            switch item.value {
            case .conflict(let date) where date < start: expired.append((item.key, 1, 512))
            case .event(let event, _) where event.time < start:
                expired.append((item.key, 2, 512 + (event.model?.utf8.count ?? 0)))
            default: break
            }
        }
        for (key, units, estimate) in expired {
            generation.ledger.removeValue(forKey: key)
            generation.units -= units
            generation.accounted -= estimate
        }
        return true
    }

    private struct Staged {
        var frames: [Frame] = []
        var atEOF = false
        var discardCursor: Int64?
        var overflowed = false
    }

    /// Keep at most lineBytes bytes plus a pending-CR bit. A normal partial
    /// line is reread from the last newline; a discarded oversized line can
    /// resume from a tentative byte cursor but commits only at its delimiter.
    private mutating func frames(_ fd: Int32, cursor: Cursor, decoder: HistoryLocalProjection,
                                 format: HistoryLocalFormat, originalThread: String?, pass: Pass) throws -> Staged {
        var staged = Staged()
        var line = Data()
        var position = cursor.discardCursor ?? cursor.committed
        var discarding = cursor.discardCursor != nil
        var pendingCR = false
        var buffer = [UInt8](repeating: 0, count: pass.limits.chunkBytes)

        reading: while position < cursor.stamp.size {
            try pass.checkCancellation()
            guard pass.canWork(), pass.attempts < pass.limits.attemptsPerPass else { pass.paused = true; break }
            let generationLeft = pass.limits.generationBytes - generation.bytes
            if generationLeft <= 0 { break }
            let allowance = min(pass.limits.passBytes - pass.bytes, generationLeft, buffer.count,
                                Int(min(cursor.stamp.size - position, Int64(buffer.count))))
            guard allowance > 0 else { pass.paused = true; break }
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, allowance, off_t(position)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Abort.changed }
            pass.bytes += n
            generation.bytes += n
            for byte in buffer.prefix(n) {
                if byte == 10 {
                    if pass.attempts >= pass.limits.attemptsPerPass || !pass.canWork() { pass.paused = true; break reading }
                    pass.attempts += 1
                    let action: Action
                    if discarding { action = .oversized }
                    else if line.isEmpty { action = .ignored }
                    else {
                        do {
                            action = try decoder.decode(line, format: format, originalThread: originalThread)
                                .map(Action.observation) ?? .ignored
                        }
                        catch HistoryLocalProjection.Invalid.overlappingFormat { action = .mixed }
                        catch { action = .bad }
                    }
                    staged.frames.append(Frame(endingAt: position + 1, action: action))
                    discarding = false
                    line.removeAll(keepingCapacity: true)
                    pendingCR = false
                    if case .mixed = action { break reading }
                } else if !discarding {
                    if pendingCR && line.count < pass.limits.lineBytes { line.append(13) }
                    else if pendingCR { discarding = true }
                    pendingCR = byte == 13
                    if !pendingCR {
                        if line.count < pass.limits.lineBytes { line.append(byte) }
                        else { discarding = true }
                    }
                    if discarding { staged.overflowed = true; line.removeAll(keepingCapacity: true) }
                }
                position += 1
            }
        }
        try pass.checkCancellation()
        staged.atEOF = position == cursor.stamp.size
        if discarding { staged.discardCursor = position }
        return staged
    }

    /// Preserve optional component knowledge while folding model subtotals.
    /// Check both model and daily sums; a day with overflow is suppressed,
    /// never wrapped or presented as a verified empty day.
    private mutating func project(_ provider: HistoryLocalProvider, start: Date, now: Date, calendar: Calendar,
                                  pass: Pass) throws -> Bool {
        var groups: [Date: [String?: HistoryLocalCounts]] = [:]
        var overflowDays = Set<Date>()
        for (index, entry) in generation.ledger.values.enumerated() {
            if index.isMultiple(of: 32) {
                try pass.checkCancellation()
                if !pass.canWork() { return false }
            }
            guard case let .event(event, false) = entry, event.time >= start, event.time <= now else { continue }
            let day = calendar.startOfDay(for: event.time)
            guard !overflowDays.contains(day) else { continue }
            do {
                if let old = groups[day]?[event.model] { groups[day]?[event.model] = try old.adding(event.counts) }
                else { groups[day, default: [:]][event.model] = event.counts }
            } catch { overflowDays.insert(day) }
        }
        var days: [HistoryLocalSnapshot.Day] = []
        for day in groups.keys.sorted() where !overflowDays.contains(day) {
            try pass.checkCancellation()
            if !pass.canWork() { return false }
            var subtotal: Int64 = 0
            var models: [HistoryLocalSnapshot.Model] = []
            for (model, counts) in groups[day, default: [:]] {
                let (sum, overflow) = subtotal.addingReportingOverflow(counts.total)
                if overflow { overflowDays.insert(day); break }
                subtotal = sum
                models.append(.init(name: model, counts: counts))
            }
            if !overflowDays.contains(day) {
                models.sort { ($0.name ?? "") < ($1.name ?? "") }
                days.append(.init(start: day, models: models, observedTokens: subtotal))
            }
        }
        try pass.checkCancellation()
        guard pass.canWork() else { return false }
        if !overflowDays.isEmpty { generation.issues.insert(.aggregateOverflow) }
        if !days.isEmpty {
            // A timezone-only rebucket does not reset freshness.
            let watermark = generation.mutationAt ?? lastGood?.watermark ?? now
            lastGood = .init(provider: provider, calendar: calendar, days: days, watermark: watermark)
            generation.projected = true
        } else if generation.projected || generation.mutationAt != nil {
            // A conflict/overflow may withdraw the last visible row. Do not
            // restore the previous numeric snapshot as a stale fallback.
            lastGood = nil
            generation.projected = true
        }
        generation.needsProjection = false
        return true
    }
}
