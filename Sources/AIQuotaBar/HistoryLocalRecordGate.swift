import Foundation

private enum HistoryLocalRecordError: Error { case invalid }

/// Bounded JSON lexical gate. Foundation decodes the actual typed projections;
/// this pass rejects duplicate keys and non-integer token lexemes before a
/// decoder can round them. Apart from object keys it never decodes strings.
struct HistoryLocalRecordGate {
    static let maxBytes = 65_536
    private static let maxDepth = 32
    private static let countObjects: Set<[String]> = [
        ["message", "usage"], ["payload", "info", "total_token_usage"],
        ["payload", "info", "last_token_usage"], ["usage"]
    ]
    private static let countKeys: Set<String> = [
        "input_tokens", "output_tokens", "cache_read_input_tokens",
        "cache_creation_input_tokens", "cached_input_tokens", "total_tokens", "reasoning_output_tokens"
    ]
    private static let codexUsageKeys: Set<String> = [
        "input_tokens", "output_tokens", "cached_input_tokens", "reasoning_output_tokens",
        "total_tokens", "cache_write_input_tokens"
    ]
    /// Antigravity transcript 顶层（path == []）的数值键。计数字段决定账单总量，
    /// step_index 决定去重键，所以都必须是精确整数：否则 JSONDecoder 会把 `12.9`
    /// 截成 12、把 `1e3` 当成 1000，两行内容不同却得到同一身份或同一总量。
    private static let antigravityIntegerKeys: Set<String> = [
        "input_tokens", "output_tokens", "cache_read_tokens", "cache_creation_tokens", "step_index"
    ]
    private let bytes: [UInt8]
    private let codexRollout: Bool
    private let antigravityTranscript: Bool
    private var cursor = 0

    /// `antigravityTranscript` 只额外收紧 Antigravity 顶层数值键，不改变 Claude/Codex
    /// 既有路径上的任何判定（两种模式互不叠加，默认值保持旧语义）。
    init(_ data: Data, codexRollout: Bool = false, antigravityTranscript: Bool = false) throws {
        guard !data.isEmpty, data.count <= Self.maxBytes else { throw HistoryLocalRecordError.invalid }
        guard String(data: data, encoding: .utf8) != nil else { throw HistoryLocalRecordError.invalid }
        bytes = Array(data)
        self.codexRollout = codexRollout
        self.antigravityTranscript = antigravityTranscript
        guard !bytes.contains(10) else { throw HistoryLocalRecordError.invalid }
        space()
        guard peek == 123 else { throw HistoryLocalRecordError.invalid }
        try value(path: [], depth: 0)
        space()
        guard cursor == bytes.count else { throw HistoryLocalRecordError.invalid }
    }

    private var peek: UInt8? { cursor < bytes.count ? bytes[cursor] : nil }
    private mutating func space() {
        while peek == 32 || peek == 9 || peek == 13 { cursor += 1 }
    }
    private mutating func consume(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        cursor += 1
        return true
    }

    private mutating func string() throws -> Range<Int> {
        let start = cursor
        guard consume(34) else { throw HistoryLocalRecordError.invalid }
        while let byte = peek {
            cursor += 1
            if byte == 34 { return start..<cursor }
            if byte == 92 {
                guard let escaped = peek else { throw HistoryLocalRecordError.invalid }
                cursor += 1
                if escaped == 117 {
                    for _ in 0..<4 {
                        guard let hex = peek, (48...57).contains(hex) || (65...70).contains(hex) || (97...102).contains(hex) else {
                            throw HistoryLocalRecordError.invalid
                        }
                        cursor += 1
                    }
                } else if ![34, 47, 92, 98, 102, 110, 114, 116].contains(escaped) {
                    throw HistoryLocalRecordError.invalid
                }
            } else if byte < 32 { throw HistoryLocalRecordError.invalid }
        }
        throw HistoryLocalRecordError.invalid
    }

    private mutating func value(path: [String], depth: Int) throws {
        guard depth <= Self.maxDepth else { throw HistoryLocalRecordError.invalid }
        space()
        if consume(123) {
            var keys = Set<String>()
            space()
            if consume(125) { return }
            repeat {
                space()
                let span = try string()
                guard let key = try? JSONDecoder().decode(String.self, from: Data(bytes[span])),
                      keys.insert(key).inserted else { throw HistoryLocalRecordError.invalid }
                space()
                guard consume(58) else { throw HistoryLocalRecordError.invalid }
                space()
                let start = cursor
                try value(path: path + [key], depth: depth + 1)
                let codexResponseUsage = codexRollout && path == ["payload", "usage"]
                if codexResponseUsage && !Self.codexUsageKeys.contains(key) { throw HistoryLocalRecordError.invalid }
                if codexResponseUsage || (!codexRollout && Self.countObjects.contains(path) && Self.countKeys.contains(key)) {
                    let lexeme = bytes[start..<cursor]
                    guard !lexeme.isEmpty, lexeme.allSatisfy({ (48...57).contains($0) }) else {
                        throw HistoryLocalRecordError.invalid
                    }
                    guard Int64(String(decoding: lexeme, as: UTF8.self)) != nil else { throw HistoryLocalRecordError.invalid }
                }
                if antigravityTranscript && path.isEmpty && Self.antigravityIntegerKeys.contains(key) {
                    // null 表示“该步骤没有这项”，由投影层按缺省处理；其余取值必须是
                    // 纯十进制数字且能放进 Int64——负号、小数点、指数、字符串、布尔都拒绝。
                    let lexeme = bytes[start..<cursor]
                    if !lexeme.elementsEqual("null".utf8) {
                        guard !lexeme.isEmpty, lexeme.allSatisfy({ (48...57).contains($0) }),
                              Int64(String(decoding: lexeme, as: UTF8.self)) != nil else {
                            throw HistoryLocalRecordError.invalid
                        }
                    }
                }
                space()
            } while consume(44)
            guard consume(125) else { throw HistoryLocalRecordError.invalid }
        } else if consume(91) {
            space()
            if consume(93) { return }
            repeat {
                // Array children can never match the known object paths.
                try value(path: path + ["[]"], depth: depth + 1)
                space()
            } while consume(44)
            guard consume(93) else { throw HistoryLocalRecordError.invalid }
        } else if peek == 34 {
            _ = try string()
        } else {
            switch peek {
            case 116: try literal("true")
            case 102: try literal("false")
            case 110: try literal("null")
            default: try number()
            }
        }
    }

    private mutating func literal(_ value: StaticString) throws {
        for byte in value.withUTF8Buffer({ Array($0) }) {
            guard consume(byte) else { throw HistoryLocalRecordError.invalid }
        }
    }

    private mutating func digits() -> Bool {
        let start = cursor
        while let b = peek, (48...57).contains(b) { cursor += 1 }
        return cursor > start
    }

    private mutating func number() throws {
        _ = consume(45)
        if !consume(48), !digits() { throw HistoryLocalRecordError.invalid }
        if consume(46), !digits() { throw HistoryLocalRecordError.invalid }
        if consume(69) || consume(101) {
            if !consume(43) { _ = consume(45) }
            guard digits() else { throw HistoryLocalRecordError.invalid }
        }
    }
}
