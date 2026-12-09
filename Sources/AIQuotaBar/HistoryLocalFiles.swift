import Darwin
import Foundation

/// The only filesystem entry points. Every component is opened against
/// an already open directory; symlinks and nonregular leaves are never read.
enum HistoryLocalFiles {
    struct Identity: Equatable, Hashable, Sendable {
        let device: Int32
        let inode: UInt64
        let birthSeconds: Int
        let birthNanos: Int
        let generation: UInt32
    }

    struct Stamp: Equatable, Sendable {
        let id: Identity
        let size: Int64
        let mtimeSeconds: Int
        let mtimeNanos: Int
        let ctimeSeconds: Int
        let ctimeNanos: Int
        let type: mode_t
        let links: UInt16

        init(_ info: stat) {
            id = .init(device: info.st_dev, inode: info.st_ino,
                       birthSeconds: info.st_birthtimespec.tv_sec, birthNanos: info.st_birthtimespec.tv_nsec,
                       generation: info.st_gen)
            size = info.st_size
            mtimeSeconds = info.st_mtimespec.tv_sec
            mtimeNanos = info.st_mtimespec.tv_nsec
            ctimeSeconds = info.st_ctimespec.tv_sec
            ctimeNanos = info.st_ctimespec.tv_nsec
            type = info.st_mode & S_IFMT
            links = info.st_nlink
        }
    }

    struct Candidate: Sendable {
        let path: String // Bounded relative path retained only in private checkpoint state.
        let stamp: Stamp
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK

    private static func components(_ path: String, absolute: Bool) -> [Substring]? {
        guard path.hasPrefix("/") == absolute, path.utf8.count < Int(PATH_MAX), !path.utf8.contains(0) else { return nil }
        let pieces = path.split(separator: "/")
        guard !pieces.isEmpty, pieces.count <= 64, pieces.allSatisfy({ $0 != "." && $0 != ".." }) else { return nil }
        return pieces
    }

    static func openRoot(_ absolute: String) -> Int32? {
        guard let pieces = components(absolute, absolute: true) else { return nil }
        let root = open("/", directoryFlags)
        guard root >= 0 else { return nil }
        guard let selected = descend(root, pieces) else { return nil }
        var fs = statfs()
        guard fstatfs(selected, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(selected)
            return nil
        }
        return selected
    }

    /// Takes ownership of the anchor and returns an owned descriptor on success.
    private static func descend(_ anchor: Int32, _ pieces: [Substring], device: Int32? = nil) -> Int32? {
        var current = anchor
        for piece in pieces {
            let next = openat(current, String(piece), directoryFlags)
            close(current)
            guard next >= 0 else { return nil }
            if let device, stamp(next)?.id.device != device {
                close(next)
                return nil
            }
            current = next
        }
        return current
    }

    private static func parent(_ root: Int32, path: String) -> (Int32, String)? {
        guard let pieces = components(path, absolute: false), let leaf = pieces.last,
              let device = stamp(root)?.id.device else { return nil }
        let anchor = fcntl(root, F_DUPFD_CLOEXEC, 0)
        guard anchor >= 0, let parent = descend(anchor, Array(pieces.dropLast()), device: device) else { return nil }
        return (parent, String(leaf))
    }

    static func stamp(_ descriptor: Int32) -> Stamp? {
        var info = stat()
        return fstat(descriptor, &info) == 0 ? Stamp(info) : nil
    }

    private static func named(_ parent: Int32, _ leaf: String) -> Stamp? {
        var info = stat()
        return fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 ? Stamp(info) : nil
    }

    static func inspect(_ root: Int32, relative path: String) -> Stamp? {
        guard let (dir, leaf) = parent(root, path: path) else { return nil }
        defer { close(dir) }
        return named(dir, leaf)
    }

    static func openFile(_ root: Int32, relative path: String, expected: Stamp) -> Int32? {
        guard let (dir, leaf) = parent(root, path: path) else { return nil }
        defer { close(dir) }
        guard expected.type == S_IFREG, expected.links == 1, stamp(root)?.id.device == expected.id.device,
              named(dir, leaf) == expected else { return nil }
        // NONBLOCK prevents a raced FIFO from waiting for a writer. The
        // opened descriptor must match the checked regular file before pread.
        let file = openat(dir, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { return nil }
        guard stamp(file) == expected else { close(file); return nil }
        return file
    }

    struct Catalog {
        var files: [Candidate] = []
        var entries = 0
        var limited = false
        var gap = false
    }

    /// 在已打开的根目录下做有界枚举。
    ///
    /// - `admitDirectory`：目录准入闭包，参数是相对根目录的路径。返回 false 的目录
    ///   既不打开也不递归，并且**不**把 `gap` 置为 true——这是“按格式契约主动不看”，
    ///   不是“想看却没看到”。默认全准入，Claude/Codex 既有遍历行为逐字节不变。
    ///   该目录本身仍计入一次 `entries`（readdir 已经读到它），但其内部条目不再消耗预算。
    /// - `admitFile`：只对 `.jsonl` 叶子生效的文件准入闭包。
    /// - 已进入的目录里遇到符号链接仍按旧规则记 `gap = true`：剪枝只作用于真实目录，
    ///   不会借此放宽对链接的拒绝。
    static func catalog(_ root: Int32, entries: Int, files: Int,
                        admitDirectory: (String) -> Bool = { _ in true },
                        admitFile: (String) -> Bool = { _ in true }, shouldContinue: () -> Bool) -> Catalog {
        var result = Catalog()
        let device = stamp(root)?.id.device
        func walk(_ descriptor: Int32, prefix: String, depth: Int) {
            defer { close(descriptor) }
            // Each enumeration needs its own open file description: dup
            // would share a directory stream offset with another pass.
            let scanFD = openat(descriptor, ".", directoryFlags)
            guard scanFD >= 0 else { result.gap = true; return }
            guard let stream = fdopendir(scanFD) else { close(scanFD); result.gap = true; return }
            defer { closedir(stream) }
            while !result.limited {
                guard shouldContinue(), result.entries < entries else { result.limited = true; return }
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { result.gap = true }
                    return
                }
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
                }
                if name == "." || name == ".." { continue }
                result.entries += 1
                guard let name, !name.isEmpty, !name.contains("/") else { result.gap = true; continue }
                let path = prefix.isEmpty ? name : prefix + "/" + name
                guard path.utf8.count <= 1024, let metadata = named(descriptor, name),
                      metadata.id.device == device else { result.gap = true; continue }
                if metadata.type == S_IFDIR {
                    // 先做格式剪枝，再做深度检查：被剪掉的目录无论多深都与本来源无关。
                    guard admitDirectory(path) else { continue }
                    guard depth < 16 else { result.gap = true; continue }
                    let child = openat(descriptor, name, directoryFlags)
                    guard child >= 0 else { result.gap = true; continue }
                    guard stamp(child)?.id == metadata.id else { close(child); result.gap = true; continue }
                    walk(child, prefix: path, depth: depth + 1)
                } else if metadata.type == S_IFLNK {
                    result.gap = true
                } else if name.hasSuffix(".jsonl"), admitFile(path) {
                    guard metadata.type == S_IFREG, metadata.size >= 0, metadata.links == 1 else { result.gap = true; continue }
                    guard result.files.count < files else { result.limited = true; return }
                    result.files.append(Candidate(path: path, stamp: metadata))
                }
            }
        }
        let anchor = openat(root, ".", directoryFlags)
        if anchor >= 0 { walk(anchor, prefix: "", depth: 0) }
        else { result.gap = true }
        // No qualified date partitions are available. mtime is only a
        // scheduling preference; no conclusion about coverage is drawn.
        result.files = newestFirst(result.files)
        return result
    }

    static func newestFirst(_ files: [Candidate]) -> [Candidate] {
        files.sorted {
            if $0.stamp.mtimeSeconds != $1.stamp.mtimeSeconds { return $0.stamp.mtimeSeconds > $1.stamp.mtimeSeconds }
            if $0.stamp.mtimeNanos != $1.stamp.mtimeNanos { return $0.stamp.mtimeNanos > $1.stamp.mtimeNanos }
            return $0.path < $1.path
        }
    }
}
