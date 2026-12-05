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
