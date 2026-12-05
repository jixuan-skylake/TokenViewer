import Foundation
import Darwin
import CryptoKit

// Kimi Code allowance reader.
//
// Contract (official MoonshotAI/kimi-code @701c7d6, npm @moonshot-ai/kimi-code 2.8.1):
// * `kimi web --port 0 --json` binds 127.0.0.1, skips the instance registry,
//   keeps an ephemeral bearer in memory and prints one ready line
//   `{"origin","ws_url","token","kimi_agent_protocol_version":"1.0.0"}`.
// * `GET /api/v1/oauth/usage` answers `{code, msg, data, request_id}` where
//   `data` is `{kind:"ok", quota:{usages:{limit5h?, limit7d?, monthTotal?,
//   monthCode?}, extraUsage}}` or `{kind:"error", message, status?}`. Each
//   usage entry carries only `usedRatio` (and optional `resetAt`): there is no
//   capacity, so nothing here ever derives a ratio from one.
//
// TokenViewer never reads Kimi's login store, account files or environment.
// The official CLI performs its own usage request (and may renew its own
// login) inside a private process group owned by a supervisor.

struct KimiCodeWindow: Equatable {
    /// Known windows in display order. Unknown upstream keys are ignored.
    enum Kind: String, CaseIterable {
        case fiveHour = "limit5h", weekly = "limit7d", monthCode = "monthCode", monthTotal = "monthTotal"

        var title: String {
            switch self {
            case .fiveHour: return "5 小时"
            case .weekly: return "每周（旧套餐）"
            case .monthCode: return "本月 Code"
            case .monthTotal: return "本月会员总额"
            }
        }
    }
    let kind: Kind
    /// As reported: finite and non-negative. Values above 1 mean over-limit use.
    let usedRatio: Double
    let resetAt: Date?

    /// Over-limit use saturates at zero remaining; it never goes negative.
    var remainingPercent: Double { max(0, 1 - usedRatio) * 100 }
}

struct KimiCodeReading: Equatable {
    let windows: [KimiCodeWindow]
    let observedAt: Date
}

enum KimiCodeFailure: Error, Equatable {
    case notConfigured, inputsChanged, insecureInputs, unsupportedNode, unsupportedCLI, startup, protocolMismatch,
         originRejected, transport, timeout, httpStatus(Int), authorization, accountError,
         noValidWindow, malformed, cleanupIncomplete, cancelled

    /// Short user-facing reason. Never includes upstream text, paths or tokens.
    var summary: String {
        switch self {
        case .notConfigured: return "未连接"
        case .inputsChanged: return "Node 或 Kimi CLI 已变更，请重新选择"
        case .insecureInputs: return "所选文件或目录可被其他用户修改"
        case .unsupportedNode: return "需要原生 Node 22.19.0 或更新版本（不支持脚本或包装器）"
        case .unsupportedCLI: return "仅支持官方 Kimi Code CLI 2.8.1"
        case .startup: return "Kimi CLI 未能启动本地服务"
        case .protocolMismatch: return "Kimi CLI 本地协议版本不受支持"
        case .originRejected: return "Kimi CLI 返回了非本机地址"
        case .transport: return "本地连接失败"
        case .timeout: return "读取超时"
        case let .httpStatus(code): return "本地服务返回 HTTP \(code)"
        case .authorization: return "需要在官方 Kimi CLI 中重新登录"
        case .accountError: return "Kimi 账号暂时无法返回额度"
        case .noValidWindow: return "没有可识别的额度窗口"
        case .malformed: return "额度响应格式不受支持"
        case .cleanupIncomplete: return "未能确认 CLI 进程已全部退出"
        case .cancelled: return "已取消"
        }
    }
}

struct KimiPinnedFile: Codable, Equatable {
    /// Absolute real path (symlinks resolved at selection time).
    let path: String
    let device: Int64
    let inode: UInt64
    let sha256: String
}

/// The user's explicit selection: a native Node runtime plus the official npm
/// entry `@moonshot-ai/kimi-code/dist/main.mjs`. Pinned by real path, device,
/// inode and SHA-256. This is a local integrity check, not registry provenance.
struct KimiCodeSelection: Codable, Equatable {
    let node: KimiPinnedFile
    let entry: KimiPinnedFile

    var fingerprint: String {
        [node.path, String(node.device), String(node.inode), node.sha256,
         entry.path, String(entry.device), String(entry.inode), entry.sha256].joined(separator: "|")
    }
}

struct KimiBootLine: Equatable {
    let port: UInt16
    /// Ephemeral bearer for this one server instance. Memory only; never logged.
    let token: String
}

enum KimiStopVerdict: Equatable {
    /// The whole group left after TERM within the grace period.
    case clean
    /// The supervisor announced and performed a group-wide SIGKILL.
    case escalated
    /// The parent signaled the verified, still-owned group and confirmed its disappearance.
    case forced
    /// Cleanup could not be confirmed, e.g. the supervisor was killed externally.
    case incomplete
}

enum KimiCodeQuota {
    static let supportedCLIVersion = "2.8.1"
    static let protocolVersion = "1.0.0"
    static let packageName = "@moonshot-ai/kimi-code"
    static let minimumNode = (22, 19, 0)
    static let usagePath = "/api/v1/oauth/usage"
    static let trustedPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    static let sourceLabel = "官方 Kimi CLI"
    private static let maximumResponse = 64 * 1024
    private static let maximumBootLine = 4096

    struct Limits {
        var versionTimeout: TimeInterval = 10
        var startupTimeout: TimeInterval = 25
        var requestTimeout: TimeInterval = 20
        var graceMillis: Int = 2000
        static let production = Limits()
    }

    // MARK: Response

    static func parse(_ data: Data, at: Date = Date()) -> Result<KimiCodeReading, KimiCodeFailure> {
        guard data.count <= maximumResponse,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let code = integer(root["code"]) else { return .failure(.malformed) }
        guard code == 0 else { return .failure(.accountError) }
        guard let payload = root["data"] as? [String: Any], let kind = payload["kind"] as? String else {
            return .failure(.malformed)
        }
        switch kind {
        case "ok": break
        case "error":
            // A successful transport can still deliver an account error.
            let status = integer(payload["status"])
            return .failure(status == 401 || status == 403 ? .authorization : .accountError)
        default:
            return .failure(.malformed)
        }
        guard let quota = payload["quota"] as? [String: Any],
              let usages = quota["usages"] as? [String: Any] else { return .failure(.noValidWindow) }
        // Extra Usage is deliberately ignored in this release: upstream can
        // substitute zero for a missing amount.
        var windows: [KimiCodeWindow] = []
        for kind in KimiCodeWindow.Kind.allCases {
            guard let entry = usages[kind.rawValue] as? [String: Any],
                  let ratio = number(entry["usedRatio"]), ratio.isFinite, ratio >= 0 else { continue }
            windows.append(KimiCodeWindow(kind: kind, usedRatio: ratio, resetAt: date(entry["resetAt"])))
        }
        guard !windows.isEmpty else { return .failure(.noValidWindow) }
        return .success(KimiCodeReading(windows: windows, observedAt: at))
    }

    /// JSON numbers only; JSONSerialization also reports booleans as NSNumber.
    private static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return value.doubleValue
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let double = number(value), double.rounded() == double, abs(double) < 1e15 else { return nil }
        return Int(double)
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty, text.count <= 64 else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    // MARK: Boot line

    static func parseBootLine(_ line: String) -> Result<KimiBootLine, KimiCodeFailure> {
        guard line.utf8.count <= maximumBootLine,
              let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              Set(object.keys) == ["origin", "ws_url", "token", "kimi_agent_protocol_version"],
              let origin = object["origin"] as? String, let ws = object["ws_url"] as? String,
              let token = object["token"] as? String, let version = object["kimi_agent_protocol_version"] as? String else {
            return .failure(.malformed)
        }
        // base64url of 32 random bytes upstream; a strict alphabet also rules
        // out header injection when the token is sent back.
        let tokenAlphabet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard (16...256).contains(token.count), token.unicodeScalars.allSatisfy(tokenAlphabet.contains) else {
            return .failure(.malformed)
        }
        let prefix = "http://127.0.0.1:"
        guard origin.hasPrefix(prefix) else { return .failure(.originRejected) }
        let portText = origin.dropFirst(prefix.count)
        guard (1...5).contains(portText.count), portText.allSatisfy({ ("0"..."9").contains($0) }), portText.first != "0",
              let port = Int(portText), (1...65535).contains(port),
              ws == "ws://127.0.0.1:\(port)/api/v1/ws" else { return .failure(.originRejected) }
        guard version == protocolVersion else { return .failure(.protocolMismatch) }
        return .success(KimiBootLine(port: UInt16(port), token: token))
    }

    // MARK: Environment

    /// The complete child environment. Nothing is inherited from TokenViewer:
    /// no proxies, endpoint overrides, Node options, profiles or credentials.
    static func environment(home: String, temporary: String) -> [String: String] {
        ["HOME": home, "TMPDIR": temporary, "PATH": trustedPath, "KIMI_DISABLE_TELEMETRY": "1"]
    }

    /// HOME from the user's account record, not from TokenViewer's environment.
    static func accountHome() -> String? {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return nil }
        let home = String(cString: dir)
        return home.hasPrefix("/") ? home : nil
    }

    // MARK: Selection and integrity

    /// Preselection is local metadata plus a bounded Mach-O header check,
    /// not a provenance claim. No version check or child process runs here.
    static func fixedSelectionShape(_ pair: KimiFixedInstall.Pair) -> Result<KimiFixedInstall.Pair, KimiCodeFailure> {
        guard realPath(pair.node) == pair.node, realPath(pair.entry) == pair.entry else { return .failure(.insecureInputs) }
        if let failure = manifestFailure(entry: pair.entry) { return .failure(failure) }
        guard isMachO(pair.node) else { return .failure(.unsupportedNode) }
        return .success(pair)
    }

    /// Validate an explicit selection and run the two bounded version checks.
    static func pin(nodePath: String, entryPath: String, home: String? = nil, limits: Limits = .production,
                    requireCanonicalPaths: Bool = false,
                    cancelled: @escaping () -> Bool = { false }) -> Result<KimiCodeSelection, KimiCodeFailure> {
        guard nodePath.hasPrefix("/"), entryPath.hasPrefix("/"),
              let nodeReal = realPath(nodePath), let entryReal = realPath(entryPath) else { return .failure(.insecureInputs) }
        // Discovery has already approved these exact canonical locations.
        // Re-resolution may not redirect an automatic pin before it executes.
        if requireCanonicalPaths && (nodeReal != nodePath || entryReal != entryPath) { return .failure(.insecureInputs) }
        if let failure = manifestFailure(entry: entryReal) { return .failure(failure) }
        // Before anything runs: the selected Node must be a native Mach-O
        // executable, not a script, shim or wrapper.
        guard isMachO(nodeReal) else { return .failure(.unsupportedNode) }
        guard let node = inspect(nodeReal, executable: true, maximumSize: 512 << 20),
              let entry = inspect(entryReal, executable: false, maximumSize: 64 << 20) else { return .failure(.insecureInputs) }
        let selection = KimiCodeSelection(node: node, entry: entry)
        guard let home = home ?? accountHome(), let run = RunDirectory.make() else { return .failure(.startup) }
        defer { run.remove() }
        let env = environment(home: home, temporary: run.temporary)
        if cancelled() { return .failure(.cancelled) }
        switch runToExit(node.path, [], ["--version"], env, run.work, limits, cancelled) {
        case let .success(output):
            guard nodeVersionSupported(output) else { return .failure(.unsupportedNode) }
        case let .failure(failure): return .failure(pinVersionFailure(failure, mismatch: .unsupportedNode))
        }
        guard verify(selection) else { return .failure(.inputsChanged) }
        if cancelled() { return .failure(.cancelled) }
        switch runToExit(node.path, [entry.path], ["--version"], env, run.work, limits, cancelled) {
        case let .success(output):
            guard output == supportedCLIVersion else { return .failure(.unsupportedCLI) }
        case let .failure(failure): return .failure(pinVersionFailure(failure, mismatch: .unsupportedCLI))
        }
        guard verify(selection) else { return .failure(.inputsChanged) }
        return cancelled() ? .failure(.cancelled) : .success(selection)
    }

    /// A failed teardown is not evidence about the version or compatibility.
    static func pinVersionFailure(_ failure: KimiCodeFailure, mismatch: KimiCodeFailure) -> KimiCodeFailure {
        switch failure {
        case .cleanupIncomplete, .cancelled: return failure
        case .timeout where mismatch == .unsupportedCLI: return failure
        default: return mismatch
        }
    }

    /// Recheck both pinned inputs immediately before every launch.
    static func verify(_ selection: KimiCodeSelection) -> Bool {
        guard realPath(selection.node.path) == selection.node.path,
              realPath(selection.entry.path) == selection.entry.path,
              manifestFailure(entry: selection.entry.path) == nil,
              let node = inspect(selection.node.path, executable: true, maximumSize: 512 << 20),
              let entry = inspect(selection.entry.path, executable: false, maximumSize: 64 << 20) else { return false }
        return node == selection.node && entry == selection.entry
    }

    static func nodeVersionSupported(_ output: String) -> Bool {
        guard output.hasPrefix("v") else { return false }
        let parts = output.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let major = Int(parts[0]), let minor = Int(parts[1]),
              let patch = Int(parts[2].prefix { ("0"..."9").contains($0) }) else { return false }
        return (major, minor, patch) >= minimumNode
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Owner is the user or root, and no other user can write: never
    /// world-writable, and group-writable only when that group has no member
    /// other than this user and root. Homebrew's standard `admin`-writable
    /// prefix is therefore accepted on a single-administrator Mac and rejected
    /// when another account belongs to the group.
    private static func safeOwner(_ info: stat) -> Bool {
        guard info.st_uid == getuid() || info.st_uid == 0, info.st_mode & 0o002 == 0 else { return false }
        return info.st_mode & 0o020 == 0 || groupHasNoOtherMembers(info.st_gid)
    }

    private static let membershipLock = NSLock()

    /// Primary-group users plus explicit and nested members: getgrouplist(3)
    /// resolves membership through Open Directory on macOS. Accounts the local
    /// directory cannot enumerate are a documented residual.
    static func groupHasNoOtherMembers(_ gid: gid_t) -> Bool {
        membershipLock.lock(); defer { membershipLock.unlock() }
        let me = getuid()
        setpwent(); defer { endpwent() }
        while let entry = getpwent() {
            let uid = entry.pointee.pw_uid
            if uid == me || uid == 0 { continue }
            if entry.pointee.pw_gid == gid { return false }
            guard let name = entry.pointee.pw_name else { return false }
            var groups = [Int32](repeating: 0, count: 256)
            var count = Int32(groups.count)
            guard getgrouplist(name, Int32(bitPattern: entry.pointee.pw_gid), &groups, &count) == 0 else { return false }
            if groups.prefix(Int(count)).contains(Int32(bitPattern: gid)) { return false }
        }
        return true
    }

    private static func ancestorsSafe(_ path: String) -> Bool {
        var directory = (path as NSString).deletingLastPathComponent
        while true {
            var info = stat()
            guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, safeOwner(info) else { return false }
            if directory == "/" { return true }
            directory = (directory as NSString).deletingLastPathComponent
        }
    }

    /// Mach-O thin (32/64-bit, as stored little-endian) and universal headers.
    /// This proves only a native executable shape, not that it is official Node.
    private static let machOMagic: Set<UInt32> = [0xcffa_edfe, 0xcefa_edfe, 0xcafe_babe, 0xcafe_babf]

    private static func isMachO(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return machOHeader(fd)
    }

    private static func machOHeader(_ fd: Int32) -> Bool {
        var header = [UInt8](repeating: 0, count: 4)
        let count = header.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 4, 0) }
        guard count == 4 else { return false }
        let magic = header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return machOMagic.contains(magic)
    }

    /// Hash through the same descriptor whose identity is recorded.
    private static func inspect(_ path: String, executable: Bool, maximumSize: Int64) -> KimiPinnedFile? {
        guard ancestorsSafe(path) else { return nil }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, safeOwner(info),
              info.st_size > 0, info.st_size <= maximumSize,
              !executable || (info.st_mode & 0o100 != 0 && machOHeader(fd)) else { return nil }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var total: Int64 = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            total += Int64(count)
            guard total <= maximumSize else { return nil }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
        }
        guard total == info.st_size else { return nil }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return KimiPinnedFile(path: path, device: Int64(info.st_dev), inode: UInt64(info.st_ino), sha256: digest)
    }

    /// nil when `<root>/dist/main.mjs` belongs to a manifest naming the pinned
    /// package and version. A different shape, name or version is an
    /// unsupported CLI; an unreadable or writable-by-others manifest is insecure.
    private static func manifestFailure(entry: String) -> KimiCodeFailure? {
        let dist = (entry as NSString).deletingLastPathComponent
        guard (entry as NSString).lastPathComponent == "main.mjs", (dist as NSString).lastPathComponent == "dist" else {
            return .unsupportedCLI
        }
        let manifest = ((dist as NSString).deletingLastPathComponent as NSString).appendingPathComponent("package.json")
        let fd = open(manifest, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .unsupportedCLI }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, safeOwner(info) else { return .insecureInputs }
        guard info.st_size <= 256 * 1024, let data = try? handle.read(upToCount: 256 * 1024 + 1), data.count <= 256 * 1024,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["name"] as? String == packageName, object["version"] as? String == supportedCLIVersion else {
            return .unsupportedCLI
        }
        return nil
    }

    // MARK: Reading

    /// One complete refresh: recheck, version check, recheck, one loopback GET,
    /// then group shutdown. Any failure is returned as unavailable, never zero.
    static func read(selection: KimiCodeSelection, home: String? = nil, limits: Limits = .production,
                     cancelled: @escaping () -> Bool = { false }) -> Result<KimiCodeReading, KimiCodeFailure> {
        // An already-cancelled ticket launches nothing.
        if cancelled() { return .failure(.cancelled) }
        guard verify(selection) else { return .failure(.inputsChanged) }
        guard let home = home ?? accountHome(), let run = RunDirectory.make() else { return .failure(.startup) }
        defer { run.remove() }
        let env = environment(home: home, temporary: run.temporary)
        // Cancellation during input verification also prevents the version launch.
        if cancelled() { return .failure(.cancelled) }
        switch runToExit(selection.node.path, [selection.entry.path], ["--version"], env, run.work, limits, cancelled) {
        case let .success(output):
            guard output == supportedCLIVersion else { return .failure(.unsupportedCLI) }
        case let .failure(failure): return .failure(failure)
        }
        // Reject replacement between the version check and the server launch.
        guard verify(selection) else { return .failure(.inputsChanged) }
        if cancelled() { return .failure(.cancelled) }
        guard let process = KimiSupervisedProcess.launch(
            program: selection.node.path, arguments: [selection.entry.path, "web", "--port", "0", "--json"],
            environment: env, directory: run.work, graceMillis: limits.graceMillis) else { return .failure(.startup) }

        var port: UInt16?
        let outcome: Result<Data, KimiCodeFailure>
        switch process.readLine(maxBytes: maximumBootLine, timeout: limits.startupTimeout, cancelled: cancelled) {
        case let .line(line):
            switch parseBootLine(line) {
            case let .success(boot):
                port = boot.port
                outcome = KimiLoopbackHTTP.get(port: boot.port, path: usagePath, bearer: boot.token,
                                               timeout: limits.requestTimeout, maximumBody: maximumResponse, cancelled: cancelled)
            case let .failure(failure):
                outcome = .failure(failure)
            }
        case .timeout: outcome = .failure(.timeout)
        case .cancelled: outcome = .failure(.cancelled)
        case .closed, .oversized: outcome = .failure(.startup)
        }
        let verdict = process.stop()
        guard verdict != .incomplete else { return .failure(.cleanupIncomplete) }
        if let port, !waitForPortClosure(port, timeout: portClosureTimeout) { return .failure(.cleanupIncomplete) }
        if cancelled() { return .failure(.cancelled) }
        return outcome.flatMap { parse($0) }
    }

    /// Bounded run of a short command (`--version`) under the same supervisor.
    /// Success requires a positively observed normal exit with code 0; the
    /// group is always stopped and its cleanup verdict checked first.
    private static func runToExit(_ program: String, _ prefix: [String], _ arguments: [String], _ env: [String: String],
                                  _ directory: String, _ limits: Limits,
                                  _ cancelled: @escaping () -> Bool = { false }) -> Result<String, KimiCodeFailure> {
        if cancelled() { return .failure(.cancelled) }
        guard let process = KimiSupervisedProcess.launch(program: program, arguments: prefix + arguments, environment: env,
                                                         directory: directory, graceMillis: limits.graceMillis) else {
            return .failure(.startup)
        }
        let outcome = process.readUntilExit(maxBytes: 256, timeout: limits.versionTimeout, cancelled: cancelled)
        let verdict = process.stop()
        guard verdict != .incomplete else { return .failure(.cleanupIncomplete) }
        if cancelled() { return .failure(.cancelled) }
        switch outcome {
        case let .exited(.code(0), output):
            return .success(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        case .exited: return .failure(.startup) // non-zero exit code or ended by a signal
        case .timeout: return .failure(.timeout)
        case .cancelled: return .failure(.cancelled)
        case .overflow, .unavailable: return .failure(.startup)
        }
    }

    /// After a group SIGKILL the supervisor can exit before the kernel has
    /// torn down the killed CLI's listening socket. Poll the one owned port on
    /// the monotonic clock until it refuses connections or the bound expires;
    /// a listener that is still accepting afterwards is reported, never
    /// treated as success.
    static func waitForPortClosure(_ port: UInt16, timeout: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if portClosed(port) { return true }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return false }
            usleep(useconds_t(min(remaining, 0.025) * 1_000_000))
        }
    }
    static let portClosureTimeout: TimeInterval = 2

    /// True only when the loopback port actively refuses a connection
    /// (ECONNREFUSED). A successful connect, a timeout (for example a full
    /// accept backlog) or any other error means closure is not confirmed.
    static func portClosed(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return false }
        if errno == ECONNREFUSED { return true }
        guard errno == EINPROGRESS else { return false }
        var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&poller, 1, 250) == 1 else { return false }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { return false }
        return error == ECONNREFUSED
    }

    /// Private per-run directory under the per-user Darwin temp folder:
    /// neutral working directory plus the child's TMPDIR, removed afterwards.
    private struct RunDirectory {
        let root: String
        var work: String { root + "/work" }
        var temporary: String { root + "/tmp" }

        static func make() -> RunDirectory? {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return nil }
            let base = String(cString: buffer)
            let root = (base as NSString).appendingPathComponent("tokenviewer-kimi-\(UUID().uuidString)")
            guard mkdir(root, 0o700) == 0, mkdir(root + "/work", 0o700) == 0, mkdir(root + "/tmp", 0o700) == 0 else {
                try? FileManager.default.removeItem(atPath: root)
                return nil
            }
            return RunDirectory(root: root)
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }
    }
}

// MARK: - Loopback HTTP

/// Minimal HTTP/1.1 client for exactly one loopback request. A raw socket to
/// 127.0.0.1 cannot use a proxy, never follows redirects, sends no cookies and
/// enforces its own size and time bounds.
enum KimiLoopbackHTTP {
    enum ConnectPoll { case pending, ready, failed }

    /// Use the HTTP request's monotonic deadline, not one new timeout per
    /// poll. A pending connection checks cancellation at most 50 ms apart.
    static func waitForConnect(until deadline: TimeInterval, cancelled: () -> Bool,
                               uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                               pollOnce: (Int32) -> ConnectPoll) -> KimiCodeFailure? {
        while true {
            if cancelled() { return .cancelled }
            let remaining = deadline - uptime()
            guard remaining > 0 else { return .timeout }
            let result = pollOnce(Int32(ceil(min(remaining, 0.05) * 1000)))
            if cancelled() { return .cancelled }
            guard uptime() < deadline else { return .timeout }
            switch result {
            case .pending: continue
            case .ready: return nil
            case .failed: return .transport
            }
        }
    }

    private static func connect(port: UInt16, deadline: TimeInterval, cancelled: () -> Bool) -> Result<Int32, KimiCodeFailure> {
        if cancelled() { return .failure(.cancelled) }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return .failure(.timeout) }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.transport) }
        var connected = false
        defer { if !connected { close(fd) } }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return .failure(.transport) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let connectError = result == 0 ? 0 : errno
        if cancelled() { return .failure(.cancelled) }
        if result != 0 {
            guard connectError == EINPROGRESS || connectError == EINTR else { return .failure(.transport) }
            let failure = waitForConnect(until: deadline, cancelled: cancelled) { millis in
                var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let count = poll(&poller, 1, millis)
                if count == 0 || (count < 0 && errno == EINTR) { return .pending }
                if count < 0 || poller.revents & Int16(POLLNVAL) != 0 { return .failed }
                return .ready
            }
            if let failure { return .failure(failure) }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else {
                return .failure(.transport)
            }
        }
        if cancelled() { return .failure(.cancelled) }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return .failure(.timeout) }
        connected = true
        return .success(fd)
    }

    static func get(port: UInt16, path: String, bearer: String, timeout: TimeInterval, maximumBody: Int,
                    cancelled: () -> Bool = { false }) -> Result<Data, KimiCodeFailure> {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let fd: Int32
        switch connect(port: port, deadline: deadline, cancelled: cancelled) {
        case let .success(value): fd = value
        case let .failure(failure): return .failure(failure)
        }
        defer { close(fd) }
        let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(bearer)\r\n" +
            "Accept: application/json\r\nConnection: close\r\n\r\n"
        var pending = Array(request.utf8)[...]
        while !pending.isEmpty {
            if cancelled() { return .failure(.cancelled) }
            let written = pending.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written > 0 { pending = pending.dropFirst(written); continue }
            guard written < 0, errno == EAGAIN || errno == EINTR else { return .failure(.transport) }
            guard wait(fd, events: POLLOUT, until: deadline) else { return .failure(.timeout) }
        }
        let limit = maximumBody + 16 * 1024
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            if cancelled() { return .failure(.cancelled) }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                received.append(contentsOf: buffer[0..<count])
                guard received.count <= limit else { return .failure(.malformed) }
                if let body = complete(received, maximumBody: maximumBody) { return body }
                continue
            }
            if count == 0 { break }
            guard errno == EAGAIN || errno == EINTR else { return .failure(.transport) }
            guard wait(fd, events: POLLIN, until: deadline) else { return .failure(.timeout) }
        }
        return complete(received, maximumBody: maximumBody, closed: true) ?? .failure(.malformed)
    }

    private static func wait(_ fd: Int32, events: Int32, until deadline: TimeInterval) -> Bool {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return false }
        var poller = pollfd(fd: fd, events: Int16(events), revents: 0)
        let result = poll(&poller, 1, Int32(min(remaining, 0.1) * 1000) + 1)
        return result >= 0 || errno == EINTR
    }

    /// nil while more bytes are needed. Non-200 statuses (including redirects)
    /// fail without following anything.
    private static func complete(_ data: Data, maximumBody: Int, closed: Bool = false) -> Result<Data, KimiCodeFailure>? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return closed ? .failure(.malformed) : nil }
        guard let head = String(data: data[data.startIndex..<split.lowerBound], encoding: .utf8) else { return .failure(.malformed) }
        var lines = head.components(separatedBy: "\r\n")
        let status = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard status.count >= 2, status[0] == "HTTP/1.1" || status[0] == "HTTP/1.0",
              let code = Int(status[1]), (100...599).contains(code) else { return .failure(.malformed) }
        guard code == 200 else { return .failure(.httpStatus(code)) }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .failure(.malformed) }
            let name = line[..<colon].lowercased()
            guard headers[name] == nil else { return .failure(.malformed) }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = data[split.upperBound...]
        if let encoding = headers["transfer-encoding"] {
            guard encoding.lowercased() == "chunked" else { return .failure(.malformed) }
            return dechunk(Data(body), maximumBody: maximumBody, closed: closed)
        }
        if let lengthText = headers["content-length"] {
            guard let length = Int(lengthText), length >= 0, length <= maximumBody else { return .failure(.malformed) }
            if body.count < length { return closed ? .failure(.malformed) : nil }
            guard body.count == length else { return .failure(.malformed) }
            return .success(Data(body))
        }
        guard closed else { return nil }
        return body.count <= maximumBody ? .success(Data(body)) : .failure(.malformed)
    }

    /// Chunked transfer decoding with every size bounded before it is used:
    /// 1–8 hex digits only (no sign or whitespace), then `size` must fit the
    /// remaining body budget, computed as a subtraction that cannot overflow.
    /// Only after that are the `+ 2` and index computations performed.
    static func dechunk(_ data: Data, maximumBody: Int, closed: Bool) -> Result<Data, KimiCodeFailure>? {
        var output = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else { return closed ? .failure(.malformed) : nil }
            let sizeField = data[index..<lineEnd.lowerBound].prefix { $0 != 0x3B } // up to an optional ";ext"
            guard (1...8).contains(sizeField.count), sizeField.allSatisfy({ (0x30...0x39).contains($0) ||
                    (0x41...0x46).contains($0) || (0x61...0x66).contains($0) }),
                  let size = Int(String(decoding: sizeField, as: UTF8.self), radix: 16) else {
                return .failure(.malformed)
            }
            let start = lineEnd.upperBound
            if size == 0 { return .success(output) }
            guard maximumBody >= output.count, size <= maximumBody - output.count else { return .failure(.malformed) }
            guard data.distance(from: start, to: data.endIndex) >= size + 2 else { return closed ? .failure(.malformed) : nil }
            let end = data.index(start, offsetBy: size)
            guard data[end..<data.index(end, offsetBy: 2)] == crlf else { return .failure(.malformed) }
            output.append(data[start..<end])
            index = data.index(end, offsetBy: 2)
        }
    }
}

// MARK: - Supervised process group

/// Parent handle for one supervised launch.
///
/// The supervisor is this app binary re-executed as `--kimi-supervisor`. It is
/// spawned with POSIX_SPAWN_SETPGROUP, so it leads a fresh process group that
/// the CLI and its ordinary descendants inherit. fd 3 of the supervisor is a
/// Unix socket whose other end only this handle owns: an explicit stop, app
/// termination or an app crash all reach the supervisor (as data or EOF). It
/// then signals its *own current* group (`kill(0, …)`), which cannot target a
/// recycled numeric group ID, and escalates to SIGKILL after a bounded grace.
///
/// Outside the guarantee (reported, never swept later): a simultaneous
/// external kill of the supervisor itself, and descendants that leave the
/// group with setsid/setpgid. Nothing is ever cleaned up by process name or by
/// reusing an old group ID on a later launch.
final class KimiSupervisedProcess {
    enum LineResult: Equatable { case line(String), closed, timeout, oversized, cancelled }

    let pid: pid_t
    private var control: Int32
    private var output: Int32
    private var messages = Data()
    private var reaped = false
    private var exitStatus: Int32?
    private var stopAttempted = false
    private var outputBuffer = Data()
    private let graceMillis: Int

    private init(pid: pid_t, control: Int32, output: Int32, graceMillis: Int) {
        self.pid = pid
        self.control = control
        self.output = output
        self.graceMillis = graceMillis
    }

    deinit {
        if !reaped && !stopAttempted { stop() }
    }

    private static let launchLock = NSLock()
    private static var launchAttempts = 0

    /// Number of supervised launches attempted by this process. Self-tests use
    /// it to prove that a cancelled read starts no helper at all.
    static var launchCount: Int {
        launchLock.lock(); defer { launchLock.unlock() }
        return launchAttempts
    }

    static func launch(program: String, arguments: [String], environment: [String: String],
                       directory: String, graceMillis: Int) -> KimiSupervisedProcess? {
        launchLock.lock()
        launchAttempts += 1
        launchLock.unlock()
        guard program.hasPrefix("/"), (50...10_000).contains(graceMillis),
              let supervisor = Bundle.main.executablePath, supervisor.hasPrefix("/") else { return nil }
        var pair: [Int32] = [-1, -1]
        var pipeEnds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
        guard pipe(&pipeEnds) == 0 else { close(pair[0]); close(pair[1]); return nil }
        for fd in pair + pipeEnds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        var one: Int32 = 1
        setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // The child's environment travels in argv: the supervisor is an AppKit
        // binary whose CoreFoundation start-up adds variables to its own
        // `environ`, so it never forwards that.
        let env = environment.map { "\($0.key)=\($0.value)" }.sorted()
        guard env.count <= 32, env.allSatisfy({ $0.contains("=") && !$0.contains("\n") && !$0.contains("\0") }) else {
            close(pair[0]); close(pair[1]); close(pipeEnds[0]); close(pipeEnds[1])
            return nil
        }
        let argv = [supervisor, "--kimi-supervisor", String(graceMillis), String(env.count)] + env + [program] + arguments
        let pid = Spawner.spawn(supervisor, argv: argv, env: env,
                                fds: [(0, .devNull(write: false)), (1, .dup(pipeEnds[1])),
                                      (2, .devNull(write: true)), (3, .dup(pair[1]))],
                                newGroup: true, directory: directory)
        close(pair[1])
        close(pipeEnds[1])
        guard let pid else {
            close(pair[0])
            close(pipeEnds[0])
            return nil
        }
        for fd in [pair[0], pipeEnds[0]] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        return KimiSupervisedProcess(pid: pid, control: pair[0], output: pipeEnds[0], graceMillis: graceMillis)
    }

    private func pump(_ fd: Int32, into buffer: inout Data, limit: Int) -> (eof: Bool, overflow: Bool) {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
                if buffer.count > limit { return (false, true) }
                continue
            }
            if count < 0 && errno == EINTR { continue }
            return (count == 0, false)
        }
    }

    private func drainControl() -> Bool {
        guard control >= 0 else { return true }
        return pump(control, into: &messages, limit: 4096).eof
    }

    private func message(_ word: String) -> Bool {
        String(decoding: messages, as: UTF8.self).split(separator: "\n").contains { $0 == word }
    }

    /// How the supervised program ended, as reported by its supervisor.
    enum ChildExit: Equatable { case code(Int32), signal(Int32) }

    enum RunOutcome: Equatable { case exited(ChildExit, Data), timeout, overflow, unavailable, cancelled }

    /// Parsed only from complete, well-formed control lines.
    private var childExit: ChildExit? {
        guard let end = messages.lastIndex(of: 0x0A) else { return nil }
        for line in String(decoding: messages[messages.startIndex..<end], as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("exited "), let code = Int32(line.dropFirst(7)), (0...255).contains(code) { return .code(code) }
            if line.hasPrefix("signaled "), let number = Int32(line.dropFirst(9)), (1...127).contains(number) {
                return .signal(number)
            }
        }
        return nil
    }

    private func pollReadable(_ fds: [Int32], timeout: TimeInterval) {
        var pollers = fds.filter { $0 >= 0 }.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        _ = poll(&pollers, nfds_t(pollers.count), Int32(max(1, min(timeout, 0.05) * 1000)))
    }

    /// Read the first stdout line (the JSON ready line).
    func readLine(maxBytes: Int, timeout: TimeInterval, cancelled: () -> Bool = { false }) -> LineResult {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let state = pump(output, into: &outputBuffer, limit: maxBytes)
            if let newline = outputBuffer.firstIndex(of: 0x0A) {
                guard outputBuffer.distance(from: outputBuffer.startIndex, to: newline) <= maxBytes else { return .oversized }
                return .line(String(decoding: outputBuffer[outputBuffer.startIndex..<newline], as: UTF8.self))
            }
            if state.overflow { return .oversized }
            if state.eof { return .closed }
            _ = drainControl()
            if childExit != nil || message("unavailable") {
                // Give the pipe one last chance to deliver bytes written before exit.
                _ = pump(output, into: &outputBuffer, limit: maxBytes)
                if outputBuffer.contains(0x0A) { continue }
                return .closed
            }
            if cancelled() { return .cancelled }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return .timeout }
            pollReadable([output, control], timeout: remaining)
        }
    }

    /// Collect stdout until the supervisor reports how the program ended
    /// (bounded). EOF on stdout is not an exit: the supervisor and descendants
    /// hold the pipe too, and a worker can close stdout and linger. A closed
    /// control channel without an exit report is treated as unavailable.
    func readUntilExit(maxBytes: Int, timeout: TimeInterval, cancelled: () -> Bool = { false }) -> RunOutcome {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var outputOpen = true
        while true {
            if outputOpen {
                let state = pump(output, into: &outputBuffer, limit: maxBytes)
                if state.overflow { return .overflow }
                if state.eof { outputOpen = false }
            }
            let controlClosed = drainControl()
            if message("unavailable") { return .unavailable }
            if let exit = childExit {
                // Bytes written before the exit are already in the pipe.
                if outputOpen, pump(output, into: &outputBuffer, limit: maxBytes).overflow { return .overflow }
                return .exited(exit, outputBuffer)
            }
            if controlClosed { return .unavailable }
            if cancelled() { return .cancelled }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return .timeout }
            pollReadable(outputOpen ? [output, control] : [control], timeout: remaining)
        }
    }

    /// Ask the supervisor to end its group and wait for its verdict.
    @discardableResult func stop() -> KimiStopVerdict {
        guard !reaped, !stopAttempted else { return .incomplete }
        stopAttempted = true
        defer { closeDescriptors() }
        if control >= 0 { _ = "stop\n".withCString { write(control, $0, 5) } }
        let deadline = ProcessInfo.processInfo.systemUptime + Double(graceMillis) / 1000 + 2
        while !reapNow() {
            _ = drainControl()
            if ProcessInfo.processInfo.systemUptime >= deadline {
                return Self.confirmForcedStop(
                    // A WNOHANG result of 0 proves this is still our child.
                    // This handle is its sole waiter; an exit between the
                    // check and signal leaves a zombie anchoring the PID.
                    ownsUnreapedChild: { self.pid > 1 && self.pollChild() == .pending },
                    isGroupLeader: { getpgid(self.pid) == self.pid },
                    signalGroup: { killpg(self.pid, SIGKILL) == 0 },
                    reapedAfterSIGKILL: {
                        self.awaitReap(timeout: 2) && self.exitStatus.map(Self.wasKilled) == true
                    },
                    groupGone: { self.waitForGroupAbsence(timeout: 2) }
                )
            }
            pollReadable([control], timeout: 0.05)
        }
        _ = drainControl()
        guard let exitStatus else { return .incomplete }
        let exitedCleanly = (exitStatus & 0x7f) == 0 && (exitStatus >> 8) & 0xff == 0
        let candidate: KimiStopVerdict
        if exitedCleanly && message("clean") { candidate = .clean }
        else if Self.wasKilled(exitStatus) && message("escalating") { candidate = .escalated }
        else { return .incomplete }
        return waitForGroupAbsence(timeout: 2) ? candidate : .incomplete
    }

    /// Only attempt a destructive signal on a verified, still-owned leader.
    /// Reaping that leader is not evidence that the process group is gone.
    static func confirmForcedStop(ownsUnreapedChild: () -> Bool, isGroupLeader: () -> Bool,
                                  signalGroup: () -> Bool, reapedAfterSIGKILL: () -> Bool,
                                  groupGone: () -> Bool) -> KimiStopVerdict {
        guard ownsUnreapedChild(), isGroupLeader(), signalGroup(),
              reapedAfterSIGKILL(), groupGone() else { return .incomplete }
        return .forced
    }

    private static func wasKilled(_ status: Int32) -> Bool { (status & 0x7f) == SIGKILL }

    /// After reaping, never send a real signal to a numeric group ID that can
    /// now be reused. Signal 0 only probes existence; only ESRCH certifies
    /// absence. A surviving or recycled group yields a conservative failure.
    private func waitForGroupAbsence(timeout: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if killpg(pid, 0) < 0 {
                if errno == ESRCH { return true }
                if errno != EINTR && errno != EPERM { return false }
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            usleep(10_000)
        }
    }

    /// Test hook: behave like a crashed parent by closing the lifetime channel.
    func abandonControlChannel() {
        if control >= 0 { close(control); control = -1 }
    }

    func reap(timeout: TimeInterval) -> Bool {
        guard awaitReap(timeout: timeout) else { return false }
        closeDescriptors()
        return exitStatus != nil
    }

    private func awaitReap(timeout: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !reapNow() {
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            usleep(10_000)
        }
        return true
    }

    private enum ChildWait { case pending, exited, lost, retry }

    private func reapNow() -> Bool {
        let state = pollChild()
        return state == .exited || state == .lost
    }

    private func pollChild() -> ChildWait {
        if reaped { return exitStatus == nil ? .lost : .exited }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid { reaped = true; exitStatus = status; return .exited }
        if result == 0 { return .pending }
        if result < 0 && errno == ECHILD { reaped = true; return .lost }
        return .retry
    }

    private func closeDescriptors() {
        if control >= 0 { close(control); control = -1 }
        if output >= 0 { close(output); output = -1 }
    }

    // MARK: Supervisor process

    /// Runs in the re-executed binary:
    /// argv = [exe, --kimi-supervisor, graceMs, envCount, KEY=VALUE…, program, args…].
    /// Uses only Darwin calls; reports `exited`, `unavailable`, `clean` or
    /// `escalating` over fd 3 and never interprets the CLI's output.
    static func supervisorMain(_ arguments: [String]) -> Never {
        for signalNumber in [SIGPIPE, SIGTERM, SIGINT, SIGHUP] { signal(signalNumber, SIG_IGN) }
        guard arguments.count >= 5, let grace = Int(arguments[2]), (50...10_000).contains(grace),
              let envCount = Int(arguments[3]), (0...32).contains(envCount), arguments.count > 4 + envCount,
              arguments[4 + envCount].hasPrefix("/"), getpgrp() == getpid() else { _exit(125) }
        let env = Array(arguments[4..<(4 + envCount)])
        guard env.allSatisfy({ $0.contains("=") }) else { _exit(125) }
        var info = stat()
        guard fstat(3, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { _exit(125) }
        _ = fcntl(3, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        setsockopt(3, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        func report(_ word: String) { _ = (word + "\n").withCString { write(3, $0, strlen($0)) } }

        let program = arguments[4 + envCount]
        let child = Spawner.spawn(program, argv: Array(arguments[(4 + envCount)...]), env: env,
                                  fds: [(0, .devNull(write: false)), (1, .inherit), (2, .devNull(write: true))],
                                  newGroup: false, directory: nil)
        var childDone = child == nil
        if child == nil { report("unavailable") }

        func reapChild() {
            guard let child, !childDone else { return }
            var status: Int32 = 0
            guard waitpid(child, &status, WNOHANG) == child else { return }
            childDone = true
            // Exact disposition: "exited <code>" only for a normal exit,
            // "signaled <number>" when a signal ended the program.
            if status & 0x7f == 0 { report("exited \((status >> 8) & 0xff)") } else { report("signaled \(status & 0x7f)") }
        }
        func othersInGroup() -> Int {
            var pids = [pid_t](repeating: 0, count: 4096)
            let bytes = proc_listpgrppids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
            guard bytes >= 0 else { return Int.max }
            let count = min(pids.count, Int(bytes))
            return pids[0..<count].filter { $0 != 0 && $0 != getpid() }.count
        }
        func stopGroup() -> Never {
            kill(0, SIGTERM) // Our own SIGTERM is ignored; we stay to anchor the group.
            let deadline = ProcessInfo.processInfo.systemUptime + Double(grace) / 1000
            while ProcessInfo.processInfo.systemUptime < deadline {
                reapChild()
                if othersInGroup() == 0 { report("clean"); _exit(0) }
                usleep(20_000)
            }
            report("escalating")
            kill(0, SIGKILL)
            _exit(124)
        }

        var buffer = [UInt8](repeating: 0, count: 64)
        while true {
            reapChild()
            var poller = pollfd(fd: 3, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 50)
            guard ready > 0 else { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(3, $0.baseAddress, $0.count) }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            // EOF (parent exited or crashed), an error, or an explicit stop.
            stopGroup()
        }
    }

    /// Self-test fixture: a parent that launches a supervisor through the
    /// production path, prints its PID and then waits to be killed. Narrowly
    /// scoped: it needs the explicit fixture switch and only runs a program
    /// owned by this user inside a `tv-kd-*` folder of the per-user temp dir.
    static func parentFixtureMain(_ arguments: [String]) -> Never {
        guard ProcessInfo.processInfo.environment["AIQUOTABAR_KD_FIXTURE"] == "1", arguments.count >= 3,
              fixtureProgramAllowed(arguments[2]) else { _exit(125) }
        guard let directory = KimiCodeQuota.accountHome(),
              let process = launch(program: arguments[2], arguments: Array(arguments[3...]),
                                   environment: ["PATH": "/usr/bin:/bin"], directory: directory, graceMillis: 300) else {
            _exit(125)
        }
        print(process.pid)
        fflush(stdout)
        // Keep the handle (and its lifetime socket) alive until killed.
        let keep = Unmanaged.passRetained(process)
        _ = keep
        while true { pause() }
    }
}

extension KimiSupervisedProcess {
    /// A regular file owned by this user, directly inside a `tv-kd-*` folder
    /// of the per-user Darwin temp directory (where self-tests write fixtures).
    static func fixtureProgramAllowed(_ program: String) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0,
              let temp = realpath(String(cString: buffer), nil) else { return false }
        let base = String(cString: temp)
        free(temp)
        guard let resolved = realpath(program, nil) else { return false }
        let path = String(cString: resolved)
        free(resolved)
        let parts = path.dropFirst(base.count).split(separator: "/")
        var info = stat()
        return path.hasPrefix(base + "/") && parts.count == 2 && parts[0].hasPrefix("tv-kd-") &&
            lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }
}

/// posix_spawn with an explicit descriptor table (everything else is closed
/// by POSIX_SPAWN_CLOEXEC_DEFAULT), default signal dispositions, an empty
/// signal mask, no shell and no PATH search.
enum Spawner {
    enum Source { case devNull(write: Bool), dup(Int32), inherit }

    static func spawn(_ path: String, argv: [String], env: [String], fds: [(Int32, Source)],
                      newGroup: Bool, directory: String?) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        for (target, source) in fds {
            switch source {
            case let .devNull(write):
                posix_spawn_file_actions_addopen(&actions, target, "/dev/null", write ? O_WRONLY : O_RDONLY, 0)
            case let .dup(fd):
                posix_spawn_file_actions_adddup2(&actions, fd, target)
            case .inherit:
                posix_spawn_file_actions_addinherit_np(&actions, target)
            }
        }
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }
        var flags = Int32(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        if newGroup {
            flags |= Int32(POSIX_SPAWN_SETPGROUP)
            posix_spawnattr_setpgroup(&attributes, 0)
        }
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in [SIGTERM, SIGINT, SIGHUP, SIGPIPE, SIGQUIT, SIGCHLD, SIGUSR1, SIGUSR2, SIGALRM] {
            sigaddset(&defaults, number)
        }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        let cArgs = argv.map { strdup($0) } + [nil]
        let cEnv = env.map { strdup($0) } + [nil]
        defer { (cArgs + cEnv).forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, cArgs, cEnv)
        return result == 0 ? pid : nil
    }
}

// MARK: - Store

/// Holds the latest Kimi reading. No last-value fallback in this release: any
/// failed refresh clears it, and results that arrive after a configuration
/// change, disconnect or a newer refresh are discarded.
final class KimiCodeStore {
    struct Ticket: Equatable { let generation: UInt64; let fingerprint: String }
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var _reading: KimiCodeReading?
    private var _lastFailure: KimiCodeFailure?

    var reading: KimiCodeReading? { lock.lock(); defer { lock.unlock() }; return _reading }
    var lastFailure: KimiCodeFailure? { lock.lock(); defer { lock.unlock() }; return _lastFailure }

    func begin(fingerprint: String) -> Ticket {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        return Ticket(generation: generation, fingerprint: fingerprint)
    }

    @discardableResult func finish(_ ticket: Ticket, _ outcome: Result<KimiCodeReading, KimiCodeFailure>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard ticket.generation == generation else { return false }
        switch outcome {
        case let .success(reading): _reading = reading; _lastFailure = nil
        case let .failure(failure): _reading = nil; _lastFailure = failure
        }
        return true
    }

    /// False once a newer refresh, a reconfiguration or a disconnect began;
    /// a running read uses it to cancel early.
    func isCurrent(_ ticket: Ticket) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return ticket.generation == generation
    }

    func reconfigure() { invalidate(.notConfigured, keepFailure: false) }
    func disconnect() { invalidate(.notConfigured, keepFailure: false) }

    private func invalidate(_ failure: KimiCodeFailure, keepFailure: Bool) {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        _reading = nil
        _lastFailure = keepFailure ? failure : nil
    }
}

// MARK: - Presentation and settings

extension KimiCodeQuota {
    /// Card identity shared by the popover, rail and settings. "Kimi Code" is
    /// a separate product from Kimi Work (membership credits); never relabel.
    static let cardKey = "Kimi Code 额度"
    static let selectionKey = "kimiCodeSelection.v1"
    static let railMetricKey = "kimiCodeRailMetric"
    /// Background refreshes launch the official CLI at most this often;
    /// a manual refresh always reads.
    static let automaticInterval: TimeInterval = 15 * 60

    /// Remaining percentages per known window; failure yields an explicit
    /// unavailable card with no progress, never a zero.
    static func card(reading: KimiCodeReading?, failure: KimiCodeFailure?) -> QuotaCard? {
        if let reading {
            let progress = reading.windows.map { window in
                QuotaProgress(label: window.kind.title, percent: window.remainingPercent,
                              valueText: "\(Formatters.percentCompact(window.remainingPercent))%",
                              detail: window.resetAt.map { "重置 \(Formatters.date($0))" },
                              displayResetAt: window.resetAt)
            }
            return QuotaCard(provider: cardKey, headline: "读取于 \(Formatters.clock(reading.observedAt))",
                             details: progress.map { "\($0.label)：剩余 \($0.valueText)" }, status: .ok,
                             remainingUSD: nil, statusBarHint: nil, progress: progress,
                             confirmedAt: reading.observedAt, quotaSourceLabel: sourceLabel)
        }
        guard let failure, failure != .notConfigured else { return nil }
        return QuotaCard(provider: cardKey, headline: failure.summary, details: [failure.summary], status: .warning,
                         remainingUSD: nil, statusBarHint: nil, progress: [], quotaSourceLabel: sourceLabel,
                         displayKimiFailure: failure)
    }

    static func loadSelection(from defaults: UserDefaults = .standard) -> KimiCodeSelection? {
        defaults.data(forKey: selectionKey).flatMap { try? JSONDecoder().decode(KimiCodeSelection.self, from: $0) }
    }

    static func saveSelection(_ selection: KimiCodeSelection?, to defaults: UserDefaults = .standard) {
        if let selection, let data = try? JSONEncoder().encode(selection) {
            defaults.set(data, forKey: selectionKey)
        } else {
            defaults.removeObject(forKey: selectionKey)
        }
    }

}

// MARK: - Connection flow

/// Thread-safe cancellation shared with a detached pin.
final class KimiCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// Discovery, review and execution share one ticket, separate from the
/// usage store. Disconnect invalidates the ticket: an
/// outstanding pin is cancelled and its late result never writes preferences
/// or starts a usage read.
@MainActor final class KimiConnectionFlow {
    struct Preselection: Equatable {
        fileprivate let ticket: UInt64
        let pair: KimiFixedInstall.Pair
    }

    typealias Pin = @Sendable (String, String, @escaping @Sendable () -> Bool) -> Result<KimiCodeSelection, KimiCodeFailure>
    private(set) var generation: UInt64 = 0
    private(set) var connecting = false
    private var flag: KimiCancelFlag?
    private let fixedPinner: Pin
    private let discover: @Sendable () -> Result<KimiFixedInstall.Pair, KimiCodeFailure>
    var hasPinInFlight: Bool { flag != nil }
    private(set) var locating = false
    private(set) var preselection: Preselection?
    var busy: Bool { flag != nil || preselection != nil }

    init(fixedPin: @escaping Pin = { KimiCodeQuota.pin(nodePath: $0, entryPath: $1, requireCanonicalPaths: true, cancelled: $2) },
         discover: @escaping @Sendable () -> Result<KimiFixedInstall.Pair, KimiCodeFailure> = {
             KimiFixedInstall.resolve().flatMap(KimiCodeQuota.fixedSelectionShape)
         }) {
        fixedPinner = fixedPin
        self.discover = discover
    }

    /// Captured when the user starts looking for a local installation.
    func begin() -> UInt64 { generation }

    @discardableResult
    func preselectFixed(ticket: UInt64, drained: @escaping () -> Void = {},
                        completion: @escaping (Result<Preselection, KimiCodeFailure>) -> Void) -> Bool {
        guard ticket == generation, !busy else { return false }
        generation &+= 1
        let mine = generation, discovery = discover
        let flag = KimiCancelFlag()
        self.flag = flag
        locating = true
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                flag.isCancelled ? .failure(KimiCodeFailure.cancelled) : discovery()
            }.value
            guard let self else { return }
            self.locating = false
            self.flag = nil
            guard self.generation == mine, !flag.isCancelled else { drained(); return }
            let shown = result.map { Preselection(ticket: mine, pair: $0) }
            self.preselection = try? shown.get()
            completion(shown)
        }
        return true
    }

    /// Consume the single displayed pair. The normal pin revalidates those
    /// paths immediately before executing; it never discovers another pair.
    @discardableResult
    func pinPreselected(_ shown: Preselection, drained: @escaping () -> Void = {},
                        completion: @escaping (Result<KimiCodeSelection, KimiCodeFailure>) -> Void) -> Bool {
        guard preselection == shown, shown.ticket == generation, flag == nil else { return false }
        preselection = nil
        let pinner = fixedPinner, pair = shown.pair, mine = shown.ticket
        let flag = KimiCancelFlag()
        self.flag = flag
        connecting = true
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                flag.isCancelled ? .failure(KimiCodeFailure.cancelled) : pinner(pair.node, pair.entry, { flag.isCancelled })
            }.value
            guard let self else { return }
            self.connecting = false
            self.flag = nil
            if self.generation == mine, !flag.isCancelled { completion(result) }
            else { drained() }
        }
        return true
    }

    func cancel(_ shown: Preselection) {
        if preselection == shown { invalidate() }
    }

    func invalidate() {
        generation &+= 1
        flag?.cancel()
        preselection = nil
        locating = false
        // Keep the cancelled worker reserved until it finishes teardown.
        connecting = false
    }
}
