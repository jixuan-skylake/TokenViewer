import Foundation
import Darwin

/// Runs only the CLI's dedicated account-usage subcommand. Authentication
/// stays with Google; TokenViewer sees only the structured quota response.
enum AntigravityCLIQuota {
    static let sourceLabel = "官方 CLI"
    private static let maximumOutput = 256 * 1024
    private struct Report: Decodable {
        struct Command: Decodable {
            struct Payload: Decodable {
                struct Group: Decodable {
                    struct Bucket: Decodable {
                        let id: String?
                        let window: String?
                        let remaining_fraction: Double?
                        let reset_time: String?
                        let disabled: Bool?
                    }
                    let name: String?
                    let buckets: [Bucket]
                }
                let groups: [Group]
            }
            let name: String
            let data: Payload
        }
        let status: String
        let num_turns: Int
        let conversation_id: String?
        let command: Command
    }

    static func executable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = [home.appendingPathComponent(".local/bin/agy").path,
                     "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
                     home.appendingPathComponent(".gemini/bin/agy").path,
                     "/Applications/Gemini.app/Contents/Helpers/agy"]
        return paths.first(where: FileManager.default.isExecutableFile(atPath:)).map { URL(fileURLWithPath: $0) }
    }

    static func read() throws -> QuotaCard {
        guard let binary = executable() else { throw AntigravityQuota.Failure.cliMissing }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("tokenviewer-agy-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        // Known agy releases use PATH's open for interactive sign-in. Suppress
        // that path during background reads; sign-in is always user initiated.
        let opener = work.appendingPathComponent("open")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: opener)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)
        let environment = ["PATH": work.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                           "HOME": fm.homeDirectoryForCurrentUser.path,
                           "AGY_CLI_DISABLE_AUTO_UPDATE": "true"]
        let output: String
        do {
            // An older CLI without this subcommand can fail, but this never
            // falls through to print mode or sends slash text as a prompt.
            output = try run(binary: binary, work: work, environment: environment)
        } catch {
            throw AntigravityQuota.Failure.cliUnavailable
        }
        guard let card = parse(Data(output.utf8)) else { throw AntigravityQuota.Failure.cliInvalid }
        return card
    }

    /// Capture to our own file, so a child inheriting stdout cannot block
    /// on EOF. Use a monotonic deadline and bound the amount read into memory.
    private static func run(binary: URL, work: URL, environment: [String: String],
                            timeout: TimeInterval = 12) throws -> String {
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--log-file", "/dev/null", "usage", "--json"]
        process.currentDirectoryURL = work
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let spool = work.appendingPathComponent("result.json")
        try Data().write(to: spool)
        let output = try FileHandle(forWritingTo: spool)
        defer { try? output.close() }
        process.standardOutput = output
        try process.run()
        let expires = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning {
            let size = (try? FileManager.default.attributesOfItem(atPath: spool.path)[.size] as? NSNumber)?.intValue ?? 0
            if size > maximumOutput || ProcessInfo.processInfo.systemUptime >= expires {
                if process.isRunning { process.terminate() }
                let grace = ProcessInfo.processInfo.systemUptime + 0.20
                while process.isRunning && ProcessInfo.processInfo.systemUptime < grace {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                throw AntigravityQuota.Failure.cliUnavailable
            }
            Thread.sleep(forTimeInterval: 0.075)
        }
        guard process.terminationStatus == 0 else { throw AntigravityQuota.Failure.cliUnavailable }
        let input = try FileHandle(forReadingFrom: spool)
        defer { try? input.close() }
        guard let data = try input.read(upToCount: maximumOutput + 1), data.count <= maximumOutput,
              let response = String(data: data, encoding: .utf8) else {
            throw AntigravityQuota.Failure.cliInvalid
        }
        return response
    }

    /// Synthetic local process ignores TERM to exercise the kill escalation.
    /// It executes no other process and uses no installed CLI or login.
    static func timeoutSelfTest() -> Bool {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("tokenviewer-agy-test-" + UUID().uuidString)
        do { try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { return false }
        defer { try? fm.removeItem(at: work) }
        let binary = work.appendingPathComponent("fixture")
        do {
            try Data("#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n".utf8).write(to: binary)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            let started = ProcessInfo.processInfo.systemUptime
            do {
                _ = try run(binary: binary, work: work, environment: ["PATH": "/usr/bin:/bin"], timeout: 0.15)
                return false
            } catch AntigravityQuota.Failure.cliUnavailable {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                return (0.15..<2).contains(elapsed)
            }
        } catch { return false }
    }

    /// IDs and labels must be unique; omit unknown/disabled windows rather
    /// than manufacturing counts. Returning zero is distinct from no data.
    static func parse(_ data: Data, at: Date = Date()) -> QuotaCard? {
        guard data.count <= maximumOutput, let report = try? JSONDecoder().decode(Report.self, from: data),
              report.status == "SUCCESS", report.command.name == "usage", report.num_turns == 0,
              report.conversation_id?.isEmpty != false else { return nil }
        var metrics: [QuotaProgress] = []
        var ids: Set<String> = []
        var labels: Set<String> = []
        let clock = ISO8601DateFormatter()
        for group in report.command.data.groups {
            guard let name = group.name?.split(whereSeparator: \.isWhitespace).joined(separator: " "),
                  !name.isEmpty, name.count <= 60 else { continue }
            let title = AntigravityQuota.Group(heading: name)?.rawValue ?? name
            for bucket in group.buckets {
                guard bucket.disabled != true, let id = bucket.id, !id.isEmpty,
                      let fraction = bucket.remaining_fraction, (0...1).contains(fraction) else { continue }
                let window: String
                switch bucket.window {
                case "5h": window = "五小时"
                case "weekly": window = "每周"
                default: continue
                }
                let label = "\(title) · \(window)"
                guard ids.insert(id).inserted, labels.insert(label).inserted else { return nil }
                let reset = bucket.reset_time.flatMap { time in
                    clock.formatOptions = [.withInternetDateTime]
                    if let date = clock.date(from: time) { return date }
                    clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                    return clock.date(from: time)
                }
                let percent = fraction * 100
                metrics.append(QuotaProgress(label: label, percent: percent,
                                             valueText: "\(Formatters.percentCompact(percent))%",
                                             detail: reset.map { "重置 \(Formatters.date($0))" },
                                             displayResetAt: reset))
            }
        }
        guard !metrics.isEmpty else { return nil }
        return QuotaCard(provider: AntigravityQuota.cardKey, headline: "读取于 \(Formatters.clock(at))",
                         details: [], status: .ok, remainingUSD: nil, statusBarHint: nil,
                         progress: metrics, confirmedAt: at, quotaSourceLabel: sourceLabel)
    }
}

// MARK: - Gemini 家族识别（v1.1.0 · Ultra 5x 主力组）

/// Antigravity 额度分组的 Gemini 家族识别。
///
/// 职责边界：
/// - 只做“这条读数是否属于 Gemini 主力组”的**分类**，不改写、不规范化任何读数的 `label`。
///   CLI 返回的 `Gemini 4 Carbon` / `Gemini 4 Neon` / `Gemini 4 Hydrogen` 等官方组名原样保留在
///   `QuotaProgress.label` 中（如 `Gemini 4 Carbon · 五小时`），供浮条已保存的指标选择、诊断输出与
///   问题排查逐字匹配；旧版本已经存入偏好的 `Gemini · 每周` 等标签也因此保持不变。
/// - `Gemini Models` / `Gemini 模型` 这类“整组”标题仍由 `AntigravityQuota.Group(heading:)` 折成
///   既有的 `Gemini`（解析层历来如此，改动会让旧偏好失配），这里把折叠后的 `Gemini` 也认作家族成员。
/// - `Claude and GPT models`（折叠后为 `Claude/GPT`）以及任何不以 `Gemini` 单词开头的组名都**不是** Gemini。
///
/// 输入：组标题（读数标签 ` · ` 之前的部分）或完整读数标签。
/// 输出：是否属于 Gemini 家族；Carbon / Neon / Hydrogen 档位只用于诊断标注，不参与额度计算。
/// 异常与回退：无法识别的组名返回 nil / false，调用方按“该组不是 Gemini”处理，绝不借用其他组的数值。
enum AntigravityGeminiFamily {
    /// Ultra 5x 下 Antigravity 暴露的三个 Gemini 4 档位（能力顺序 Carbon > Neon > Hydrogen）。
    /// rawValue 是诊断输出里的英文档位名，不随界面语言变化。
    enum Tier: String, CaseIterable {
        case carbon = "Carbon"
        case neon = "Neon"
        case hydrogen = "Hydrogen"
    }

    /// 读数标签固定为 `组标题 · 窗口`（窗口为 `五小时` 或 `每周`）。返回 ` · ` 之前的组标题；
    /// 不符合两段式的标签返回 nil，调用方应视为“无法归属”而不是 Gemini。
    static func groupTitle(ofMetricLabel label: String) -> String? {
        let parts = label.components(separatedBy: " · ")
        guard parts.count == 2, !parts[0].isEmpty else { return nil }
        return parts[0]
    }

    /// 识别 Carbon / Neon / Hydrogen 档位。允许可选的版本号（`Gemini 4 Carbon`、`Gemini 4.5 Neon`、
    /// `Gemini Hydrogen`），大小写与连续空白不敏感；档位词之后不允许再跟其他词，避免把
    /// `Gemini 4 Carbon Credits` 这类非额度文字误判成档位。
    static func tier(groupTitle: String) -> Tier? {
        let title = normalized(groupTitle)
        let pattern = #"^gemini(?: [0-9]+(?:\.[0-9]+)?)? (carbon|neon|hydrogen)$"#
        guard let range = title.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let word = title[range].split(separator: " ").last.map { String($0).lowercased() }
        return Tier.allCases.first { $0.rawValue.lowercased() == word }
    }

    /// 组标题是否属于 Gemini 家族：
    /// 1. 桌面 / CLI 的整组标题（`Gemini Models`、`Gemini 模型`）及其折叠结果 `Gemini`；
    /// 2. 三个 Gemini 4 档位；
    /// 3. 其余以 `Gemini` 单词开头的官方组名（如既有测试中的 `Gemini 4 Argon`），以免新档位上线后静默掉出主力组。
    static func contains(groupTitle: String) -> Bool {
        let title = normalized(groupTitle)
        if AntigravityQuota.Group(heading: title) == .gemini { return true }
        if title.caseInsensitiveCompare(AntigravityQuota.Group.gemini.rawValue) == .orderedSame { return true }
        if tier(groupTitle: title) != nil { return true }
        return title.range(of: #"^gemini(?: |$)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 完整读数标签（`组标题 · 窗口`）是否属于 Gemini 家族。窗口必须是解析层产出的
    /// `五小时` / `每周`，其他形状一律 false。
    static func contains(metricLabel label: String) -> Bool {
        guard let title = groupTitle(ofMetricLabel: label),
              let window = label.components(separatedBy: " · ").last,
              ["五小时", "每周"].contains(window) else { return false }
        return contains(groupTitle: title)
    }

    /// 诊断输出用的家族标注：Gemini 档位为 ` [Gemini · Carbon]`，其余 Gemini 组为 ` [Gemini]`，
    /// 非 Gemini 返回空串。原始标签不变，只在其后追加，方便对照官方 CLI 的组名排查匹配问题。
    static func diagnosticTag(metricLabel label: String) -> String {
        guard contains(metricLabel: label), let title = groupTitle(ofMetricLabel: label) else { return "" }
        return tier(groupTitle: title).map { " [Gemini · \($0.rawValue)]" } ?? " [Gemini]"
    }

    private static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
