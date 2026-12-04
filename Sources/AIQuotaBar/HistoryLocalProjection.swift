import Foundation
import CryptoKit

enum HistoryLocalProvider: String, Equatable, Sendable { case claude, codex }

/// Raw envelopes are versioned contracts, not auto-detected provider formats.
/// A wire contract does not by itself qualify a CLI installation or coverage.
enum HistoryLocalFormat: Equatable, Sendable {
    case claudeAssistantV1
    case codexResponseFixtureV1
    case codexRolloutV171Response

    var provider: HistoryLocalProvider { self == .claudeAssistantV1 ? .claude : .codex }

    /// Only original names below the active sessions root. The filename clock
    /// is a shape check, never a timestamp source. The Rust UUID is canonical
    /// ASCII lowercase; neither suffix extensions nor second IDs are admitted.
    static func originalCodexThread(in path: String) -> String? {
        guard let slash = path.lastIndex(of: "/") else { return nil }
        let name = Array(path[path.index(after: slash)...].utf8)
        guard name.count == 70, name.starts(with: "rollout-".utf8), name.suffix(6).elementsEqual(".jsonl".utf8),
              name[27] == 45 else { return nil }
        let date = Array(name[8..<27])
        for i in date.indices {
            switch i {
            case 4, 7, 13, 16: guard date[i] == 45 else { return nil }
            case 10: guard date[i] == 84 else { return nil }
            default: guard (48...57).contains(date[i]) else { return nil }
            }
        }
        func number(_ range: Range<Int>) -> Int { date[range].reduce(0) { $0 * 10 + Int($1 - 48) } }
        let year = number(0..<4), month = number(5..<7), day = number(8..<10)
        guard year > 0, (1...12).contains(month), (1...31).contains(day),
              number(11..<13) < 24, number(14..<16) < 60, number(17..<19) < 60 else { return nil }
        let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        guard day <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1] else { return nil }
        let uuid = Array(name[28..<64])
        for i in uuid.indices {
            if [8, 13, 18, 23].contains(i) {
                guard uuid[i] == 45 else { return nil }
            } else {
                guard (48...57).contains(uuid[i]) || (97...102).contains(uuid[i]) else { return nil }
            }
        }
        return String(decoding: uuid, as: UTF8.self)
    }
}

/// Disjoint observed components. Absence remains unreported in the adapter.
struct HistoryLocalCounts: Equatable, Sendable {
    let input: Int64
    let output: Int64
    let cacheRead: Int64?
    let cacheWrite: Int64?
    let total: Int64

    init(input: Int64, output: Int64, cacheRead: Int64?, cacheWrite: Int64?) throws {
        func sum(_ a: Int64, _ b: Int64) throws -> Int64 {
            let (value, overflow) = a.addingReportingOverflow(b)
            guard a >= 0, b >= 0, !overflow else { throw HistoryLocalProjection.Invalid.record }
            return value
        }
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        total = try sum(sum(input, output), sum(cacheRead ?? 0, cacheWrite ?? 0))
    }

    func adding(_ other: Self) throws -> Self {
        func add(_ a: Int64?, _ b: Int64?) throws -> Int64? {
            guard let a, let b else { return a ?? b }
            let (value, overflow) = a.addingReportingOverflow(b)
            guard !overflow else { throw HistoryLocalProjection.Invalid.record }
            return value
        }
        return try Self(input: add(input, other.input) ?? 0, output: add(output, other.output) ?? 0,
                        cacheRead: add(cacheRead, other.cacheRead), cacheWrite: add(cacheWrite, other.cacheWrite))
    }
}

struct HistoryLocalEvent: Equatable, Sendable {
    struct ResponseEvidence: Equatable, Sendable {
        let thread: SHA256.Digest
        let reasoningSubset: Int64
    }
    let time: Date
    // Date can round distinct instants together. The digest preserves the
    // format's exact timestamp identity (canonical UTC for Codex rollouts).
    let timestampDigest: SHA256.Digest
    let model: String?
    let counts: HistoryLocalCounts
    var responseEvidence: ResponseEvidence? = nil
}

/// A short-lived decoder owned by one scan. Neither error payloads nor any
/// parsed content strings are logged. Only the identity digest survives.
final class HistoryLocalProjection {
    enum Invalid: Error { case record, overlappingFormat }
    struct Observation {
        let identity: SHA256.Digest
        let event: HistoryLocalEvent
    }

    private struct Header: Decodable { let type: String }
    private struct Claude: Decodable {
        struct Message: Decodable {
            struct Usage: Decodable {
                let input_tokens: Int64
                let output_tokens: Int64
                let cache_read_input_tokens: Int64?
                let cache_creation_input_tokens: Int64?
            }
            let id: String
            let model: String?
            let usage: Usage
        }
        let timestamp: String
        let message: Message
    }
    private struct Codex: Decodable {
        struct Usage: Decodable {
            let input_tokens: Int64
            let output_tokens: Int64
            let cached_input_tokens: Int64
            let reasoning_output_tokens: Int64?
            let total_tokens: Int64?
        }
        let timestamp: String
        let response_id: String
        let model: String?
        let usage: Usage
    }
    private struct LegacyHeader: Decodable { let payload: Header }
    private struct RolloutThread: Decodable {
        struct Payload: Decodable { let thread_id: String }
        let payload: Payload
    }
    private struct CodexRollout: Decodable {
        struct Payload: Decodable {
            struct Usage: Decodable {
                let input_tokens: Int64
                let output_tokens: Int64
                let cached_input_tokens: Int64
                let reasoning_output_tokens: Int64
                let total_tokens: Int64
                let cache_write_input_tokens: Int64
            }
            let response_id: String
            let usage: Usage
        }
        let timestamp: String
        let payload: Payload
    }

    private let decoder = JSONDecoder()
    private let iso = ISO8601DateFormatter()
    private let civil: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    private func date(_ raw: String) throws -> Date {
        guard raw.utf8.count <= 40,
              raw.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})\z"#,
                        options: .regularExpression) != nil else { throw Invalid.record }
        let local = String(raw.prefix(19))
        let suffix = raw.dropFirst(19)
        let precision = suffix.first == "." ? suffix.dropFirst().prefix { $0.isASCII && $0.isNumber } : ""
        let zone = suffix.dropFirst(precision.isEmpty ? 0 : precision.count + 1)
        if zone != "Z" {
            guard let hour = Int(zone.dropFirst().prefix(2)), hour <= 23,
                  let minute = Int(zone.suffix(2)), minute <= 59 else { throw Invalid.record }
        }
        guard let base = iso.date(from: local + zone),
              let wall = civil.date(from: local), civil.string(from: wall) == local,
              let fraction = Double(precision.isEmpty ? "0" : "0." + precision) else { throw Invalid.record }
        return base.addingTimeInterval(fraction)
    }

    private func label(_ label: String) throws -> String {
        guard !label.isEmpty, label.utf8.count <= 256, label == label.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw Invalid.record }
        return label
    }

    func decode(_ bytes: Data, format: HistoryLocalFormat, originalThread: String? = nil) throws -> Observation? {
        do {
            _ = try HistoryLocalRecordGate(bytes, codexRollout: format == .codexRolloutV171Response)
            let header = try decoder.decode(Header.self, from: bytes)
            let identity: String
            let event: HistoryLocalEvent
            switch format {
            case .claudeAssistantV1:
                guard header.type == "assistant" else { return nil }
                let row = try decoder.decode(Claude.self, from: bytes)
                identity = try label(row.message.id)
                let usage = row.message.usage
                event = try HistoryLocalEvent(time: date(row.timestamp),
                                              timestampDigest: SHA256.hash(data: Data(row.timestamp.utf8)),
                                              model: row.message.model.map(label),
                                              counts: .init(input: usage.input_tokens, output: usage.output_tokens,
                                                            cacheRead: usage.cache_read_input_tokens,
                                                            cacheWrite: usage.cache_creation_input_tokens))
            case .codexResponseFixtureV1:
                if header.type == "event_msg",
                   try decoder.decode(LegacyHeader.self, from: bytes).payload.type == "token_count" {
                    throw Invalid.overlappingFormat
                }
                guard header.type == "token_usage_record" else { return nil }
                let row = try decoder.decode(Codex.self, from: bytes)
                let usage = row.usage
                guard usage.cached_input_tokens >= 0, usage.cached_input_tokens <= usage.input_tokens,
                      usage.reasoning_output_tokens.map({ $0 >= 0 && $0 <= usage.output_tokens }) != false else {
                    throw Invalid.record
                }
                identity = try label(row.response_id)
                let counts = try HistoryLocalCounts(input: usage.input_tokens - usage.cached_input_tokens,
                                                   output: usage.output_tokens, cacheRead: usage.cached_input_tokens,
                                                   cacheWrite: nil)
                guard usage.total_tokens.map({ $0 == counts.total }) != false else { throw Invalid.record }
                event = try HistoryLocalEvent(time: date(row.timestamp),
                                              timestampDigest: SHA256.hash(data: Data(row.timestamp.utf8)),
                                              model: row.model.map(label), counts: counts)
            case .codexRolloutV171Response:
                // Legacy cumulative events and other rollout events cannot
                // contribute. Inherited rows must not enter the response ledger.
                guard header.type == "token_usage_record", let originalThread else { return nil }
                guard try decoder.decode(RolloutThread.self, from: bytes).payload.thread_id == originalThread else {
                    return nil
                }
                let row = try decoder.decode(CodexRollout.self, from: bytes)
                let use = row.payload.usage
                guard row.timestamp.hasSuffix("Z"), use.cache_write_input_tokens == 0,
                      use.cached_input_tokens >= 0, use.cached_input_tokens <= use.input_tokens,
                      use.reasoning_output_tokens >= 0, use.reasoning_output_tokens <= use.output_tokens else {
                    throw Invalid.record
                }
                identity = try label(row.payload.response_id)
                let counts = try HistoryLocalCounts(input: use.input_tokens - use.cached_input_tokens,
                                                   output: use.output_tokens, cacheRead: use.cached_input_tokens, cacheWrite: nil)
                guard use.total_tokens == counts.total else { throw Invalid.record }
                let time = try date(row.timestamp)
                // The validated UTC spelling has a 19-byte base second and
                // at most nine ASCII fractional digits. Normalize the text,
                // never the rounded Date, so real nanosecond changes conflict.
                let digits = row.timestamp.dropFirst(20).dropLast()
                let exactUTC = String(row.timestamp.prefix(19)) + "." + digits +
                    String(repeating: "0", count: 9 - digits.count) + "Z"
                event = .init(time: time, timestampDigest: SHA256.hash(data: Data(exactUTC.utf8)),
                                  model: nil, counts: counts,
                                  responseEvidence: .init(thread: SHA256.hash(data: Data(originalThread.utf8)),
                                                          reasoningSubset: use.reasoning_output_tokens))
            }
            return Observation(identity: SHA256.hash(data: Data(identity.utf8)), event: event)
        } catch let failure as Invalid {
            throw failure
        } catch {
            throw Invalid.record
        }
    }
}
