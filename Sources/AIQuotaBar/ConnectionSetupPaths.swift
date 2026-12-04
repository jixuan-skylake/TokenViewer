import CryptoKit
import Darwin
import Foundation

/// Platform-specific allowlist for global npm installs. This locates a pair;
/// it does not authenticate the package or execute anything. Both paths still
/// go through the same owner, manifest, inode, digest and version pin checks.
enum KimiFixedInstall {
    struct Pair: Equatable, Sendable {
        let node: String
        let entry: String
    }

    static func resolve(_ canonical: (String) -> String? = canonicalPath) -> Result<Pair, KimiCodeFailure> {
        let suffix = "/lib/node_modules/@moonshot-ai/kimi-code/dist/main.mjs"
        for prefix in ["/opt/homebrew", "/usr/local"] {
            let candidate = prefix + suffix
            guard let entry = canonical(candidate) else { continue }
            guard entry == candidate else { return .failure(.insecureInputs) }
            let nodePath = prefix + "/bin/node"
            guard let node = canonical(nodePath) else { return .failure(.unsupportedNode) }
            guard node == nodePath || cellarNode(node, prefix: prefix) else { return .failure(.insecureInputs) }
            return .success(Pair(node: node, entry: entry))
        }
        return .failure(.notConfigured)
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let result = realpath(path, nil) else { return nil }
        defer { free(result) }
        return String(cString: result)
    }

    private static func cellarNode(_ path: String, prefix: String) -> Bool {
        let cellar = prefix + "/Cellar/"
        guard path.hasPrefix(cellar) else { return false }
        let p = path.dropFirst(cellar.count).split(separator: "/", omittingEmptySubsequences: false)
        guard p.count == 4, p[2] == "bin", p[3] == "node", p[1].first?.isASCII == true,
              p[1].first?.isNumber == true else { return false }
        if p[0] == "node" { return true }
        return p[0].hasPrefix("node@") && Int(p[0].dropFirst("node@".count)) != nil
    }
}

/// Dashboard urgency (including queued user refreshes) never grants source
/// consent. Only these two Kimi-specific UI actions can approve a new pin.
enum KimiReadTrigger {
    case dashboard(urgent: Bool)
    case kimiReadButton
    case confirmedSelection

    var urgent: Bool {
        if case let .dashboard(urgent) = self { return urgent }
        return true
    }

    var grantsFirstRead: Bool {
        switch self {
        case .dashboard: return false
        case .kimiReadButton, .confirmedSelection: return true
        }
    }
}

/// A staged pin cannot survive restart as an approved binding until an
/// explicitly Kimi-specific action authorizes its first read.
struct KimiFirstReadConsent {
    private(set) var awaiting = false

    mutating func stage() { awaiting = true }

    mutating func authorizeRead(_ trigger: KimiReadTrigger, persist: () -> Void) -> Bool {
        guard awaiting else { return true }
        guard trigger.grantsFirstRead else { return false }
        persist()
        awaiting = false
        return true
    }
}

/// Stores only bundled files in a private, content-addressed directory. A
/// later TokenViewer update cannot mutate the path DSH installed from, and
/// neither this helper nor its caller installs or changes a DSH profile.
enum DSHSetupPackage {
    enum Action {
        case add(String)
        case remove
    }
    enum Failure: Error { case unavailable, invalid, conflict }
    static let names = ["package.json", "index.js", "receipt.js", "cordis.patch.yml", "README.md"]
    static let packageName = "tokenviewer-dsh-wallet"
    static let runtimeRelativePath = "Contents/Resources/runtime/cli/bin/dsh"
    private static let fileLimit = 256 * 1024

    static func desktopCommand(runtime: String, action: Action) -> String {
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let prefix = quote(runtime) + " plugin --profile desktop "
        switch action {
        case let .add(path): return prefix + "add " + quote(path)
        case .remove: return prefix + "remove " + packageName
        }
    }

    static func prepare(from source: URL, in root: URL) throws -> URL {
        let source = source.standardizedFileURL
        guard source.isFileURL, root.isFileURL, directory(source, privateToUser: false)
        else { throw Failure.unavailable }
        // Resolve the OS-provided Application Support parent (including
        // standard /var aliases); never resolve the app-owned output leaf.
        let root = root.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(root.lastPathComponent, isDirectory: true)
        let bytes = try contents(source)
        guard let manifest = try JSONSerialization.jsonObject(with: bytes[0]) as? [String: Any],
              manifest["name"] as? String == packageName, manifest["version"] as? String == "0.1.0"
        else { throw Failure.invalid }
        var digest = SHA256()
        for (name, data) in zip(names, bytes) {
            digest.update(data: Data(name.utf8))
            digest.update(data: Data(SHA256.hash(data: data)))
        }
        let identity = digest.finalize().map { String(format: "%02x", $0) }.joined()
        if mkdir(root.path, 0o700) != 0 && errno != EEXIST { throw Failure.unavailable }
        guard directory(root, privateToUser: true) else { throw Failure.invalid }
        let target = root.appendingPathComponent("\(packageName)-0.1.0-\(identity)", isDirectory: true)
        var info = stat()
        if lstat(target.path, &info) == 0 {
            guard directory(target, privateToUser: true), try contents(target) == bytes else { throw Failure.conflict }
            return target
        }
        guard errno == ENOENT else { throw Failure.unavailable }
        let pending = root.appendingPathComponent(".staged-" + UUID().uuidString, isDirectory: true)
        guard mkdir(pending.path, 0o700) == 0 else { throw Failure.unavailable }
        defer { try? FileManager.default.removeItem(at: pending) }
        for (name, data) in zip(names, bytes) {
            try data.write(to: pending.appendingPathComponent(name), options: .withoutOverwriting)
        }
        // Publish the whole set at once without replacing a preexisting path.
        guard renamex_np(pending.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.conflict }
        return target
    }

    private static func directory(_ url: URL, privateToUser: Bool) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR &&
            (!privateToUser || (info.st_uid == getuid() && info.st_mode & 0o077 == 0))
    }

    private static func contents(_ url: URL) throws -> [Data] {
        guard Set(try FileManager.default.contentsOfDirectory(atPath: url.path)) == Set(names)
        else { throw Failure.invalid }
        return try names.map { name in
            let path = url.appendingPathComponent(name).path
            let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { throw Failure.invalid }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= fileLimit,
                  let bytes = try handle.read(upToCount: fileLimit + 1), bytes.count == info.st_size
            else { throw Failure.invalid }
            return bytes
        }
    }
}
