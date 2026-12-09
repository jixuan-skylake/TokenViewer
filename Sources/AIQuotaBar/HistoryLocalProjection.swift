import Foundation
import CryptoKit

/// rawValue 必须与 `UsageTrendSource.rawValue` 逐字相同：趋势适配器用它核对快照归属，
/// 不一致的快照会被整体丢弃（宁可空白也不把 A 的数字画到 B 名下）。
enum HistoryLocalProvider: String, Equatable, Sendable { case claude, codex, antigravity }

/// Raw envelopes are versioned contracts, not auto-detected provider formats.
/// A wire contract does not by itself qualify a CLI installation or coverage.
enum HistoryLocalFormat: Equatable, Sendable {
    case claudeAssistantV1
    case codexResponseFixtureV1
    case codexRolloutV171Response
    /// Antigravity 本机会话日志 v1：`<brain>/<会话 UUID>/.system_generated/logs/transcript.jsonl`。
    /// 只认这一种原始文件；同目录的 `transcript_full.jsonl`（同一会话的完整副本）一律不读，
    /// 否则同一步骤会被统计两次。
    case antigravityTranscriptV1

    var provider: HistoryLocalProvider {
        switch self {
        case .claudeAssistantV1: return .claude
        case .codexResponseFixtureV1, .codexRolloutV171Response: return .codex
        case .antigravityTranscriptV1: return .antigravity
        }
    }

    /// 统一的 UUID 形状校验：恰好 36 个 ASCII 字节，`8-4-4-4-12`，十六进制只允许小写。
    /// 大写、花括号、多余空白或任何非 ASCII 字节都不算——同一会话若出现两种拼写，
    /// 会被当成两个会话重复计数，所以这里宁严勿宽。
    static func isCanonicalLowercaseUUID<Bytes: Collection>(_ bytes: Bytes) -> Bool where Bytes.Element == UInt8 {
        guard bytes.count == 36 else { return false }
        for (i, byte) in bytes.enumerated() {
            if i == 8 || i == 13 || i == 18 || i == 23 {
                guard byte == 45 else { return false } // "-"
            } else {
                guard (48...57).contains(byte) || (97...102).contains(byte) else { return false } // 0-9 a-f
            }
        }
        return true
    }

    /// Antigravity 目录剪枝：只允许走进通往原始 transcript 的三层目录，其余子目录
    /// （`steps/<N>/`、`scratch/`、`browser_sandbox/` 等）连打开都不打开。
    ///
    /// 这样做有两个目的：
    /// 1. 一个长会话的 `steps/` 下可能有数千个 `output.txt`，全量遍历会迅速吃光
    ///    `HistoryLocalLimits.entries`（2,048）的枚举预算，导致真正的 transcript 读不到；
    /// 2. 无关目录里的符号链接或特殊文件与本统计无关，不应把整个来源标成“有遗漏”。
    ///
    /// `relativePath` 是相对 brain 根目录的路径。按 "/" 切分时保留空段，
    /// 因此 `"a//b"`、开头或结尾的 "/" 都会因为出现空段而被拒绝。
    static func allowsAntigravityDirectory(_ relativePath: String) -> Bool {
        let pieces = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...3).contains(pieces.count), isCanonicalLowercaseUUID(pieces[0].utf8) else { return false }
        if pieces.count >= 2 && pieces[1] != ".system_generated" { return false }
        if pieces.count == 3 && pieces[2] != "logs" { return false }
        return true
    }

    /// 精确匹配 `<规范小写 UUID>/.system_generated/logs/transcript.jsonl` 四段路径，
    /// 命中时返回该会话 UUID（36 字节小写字符串），否则返回 nil。
    ///
    /// 返回的 UUID 是去重键的命名空间：Antigravity 的 `step_index` 只在单个会话内唯一，
    /// 不同会话都会有 `step_index = 1`，必须带上会话 ID 才能全局唯一。
    static func originalAntigravityConversation(in relativePath: String) -> String? {
        let pieces = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 4, isCanonicalLowercaseUUID(pieces[0].utf8),
              pieces[1] == ".system_generated", pieces[2] == "logs", pieces[3] == "transcript.jsonl" else { return nil }
        return String(pieces[0])
    }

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
        guard isCanonicalLowercaseUUID(uuid) else { return nil }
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

    /// Antigravity `transcript.jsonl` 单行的计费相关字段。全部声明为可选：
    /// 尚未完成或不计费的步骤本来就没有这些键，是否“必需”由 decode 分支按状态判断，
    /// 而不是让 JSONDecoder 在缺键时直接抛错。
    /// 数值字段在进入这里之前已经过词法门：非 null 时只能是十进制非负 Int64 字面量，
    /// 不会出现 1.9 被截成 1、-3 混入总量之类的静默变形。
    private struct AntigravityStep: Decodable {
        let status: String?
        let step_index: Int64?
        let created_at: String?
        let model: String?
        let input_tokens: Int64?
        let output_tokens: Int64?
        let cache_read_tokens: Int64?
        let cache_creation_tokens: Int64?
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
            _ = try HistoryLocalRecordGate(bytes, codexRollout: format == .codexRolloutV171Response,
                                           antigravityTranscript: format == .antigravityTranscriptV1)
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
            case .antigravityTranscriptV1:
                // 去重键必须带会话命名空间。没有从路径里拿到规范会话 UUID 的行一律不计，
                // 也不报错（调用方只会对原始 transcript.jsonl 传入该值）。
                guard let originalThread, !originalThread.isEmpty else { return nil }
                // 只有这两类记录代表一次独立计费请求：PLANNER_RESPONSE 是模型回复，
                // CHECKPOINT 是自动上下文压缩发起的独立请求。USER_INPUT、GENERIC、
                // SYSTEM_MESSAGE 等其余类型不产生 Token 消耗，安静跳过（.ignored）。
                guard header.type == "PLANNER_RESPONSE" || header.type == "CHECKPOINT" else { return nil }
                let row = try decoder.decode(AntigravityStep.self, from: bytes)
                // 进行中的步骤、或已完成但尚未写入计数的步骤，都还不是账单事实：跳过而非报错。
                guard row.status == "DONE",
                      row.input_tokens != nil || row.output_tokens != nil || row.cache_read_tokens != nil else { return nil }
                // 一旦出现计数字段，就按完整计费记录要求：步骤序号、输入、输出、时间缺一不可。
                // 缺任何一项都是格式不符（.bad → invalidRecord），绝不用 0 补齐。
                guard let step = row.step_index, step >= 0,
                      let input = row.input_tokens, let output = row.output_tokens,
                      let created = row.created_at else { throw Invalid.record }
                identity = originalThread + ":" + String(step)
                // 关键口径：Antigravity 的 input_tokens（未命中缓存的新输入）与
                // cache_read_tokens（缓存命中）是互不相交的两个分量——和 Claude Code 一样
                // 直接相加；不能像 Codex 那样从 input 里减去 cached。实测 cache_read 常大于
                // input，若误减会得到负数并被整行拒绝。
                // model 在 CHECKPOINT 中可能缺省或为 null，此时保留 nil（图表归入“未标注模型”），
                // 存在时仍走 label 校验（非空、无首尾空白、无控制字符、≤ 256 字节）。
                event = try HistoryLocalEvent(time: date(created),
                                              timestampDigest: SHA256.hash(data: Data(created.utf8)),
                                              model: row.model.map(label),
                                              counts: .init(input: input, output: output,
                                                            cacheRead: row.cache_read_tokens,
                                                            cacheWrite: row.cache_creation_tokens))
            }
            return Observation(identity: SHA256.hash(data: Data(identity.utf8)), event: event)
        } catch let failure as Invalid {
            throw failure
        } catch {
            throw Invalid.record
        }
    }
}
