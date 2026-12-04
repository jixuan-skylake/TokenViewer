import Foundation
import Darwin
import Security

// DeepSeek Harness signed-in wallet, read from the local receipt published by
// the TokenViewer DSH extension (Extensions/DeepSeekHarnessQuota).
//
// The extension calls the official host `deepseekAccount.getBalance` only on
// a deliberate user command and exports nothing but a version, source,
// observation time, status and per-currency decimal buckets. Recharge and
// bonus wallets stay separate lists; nothing is summed or converted.
//
// The receipt carries no liveness claim. TokenViewer therefore always shows
// it as a historical observation with its timestamp, accepts it only while
// its observation time lies in (now − 15 minutes, now] on the shared system
// clock (no future tolerance), and simply stops displaying it afterwards —
// it never deletes the extension's file and never falls back to older data.

struct DSHWalletBucket: Equatable {
    enum Currency: String { case CNY, USD }
    let currency: Currency
    let balance: Decimal

    /// Exact amount with its currency; no rounding to cents.
    var text: String {
        let number = NSDecimalNumber(decimal: balance)
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSize = 3
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 38
        let amount = formatter.string(from: number) ?? number.stringValue
        return currency == .CNY ? "¥\(amount)" : "US$\(amount)"
    }
}

struct DSHWalletReceipt: Equatable {
    enum Status: String { case ready, failed, signedOut = "signed-out" }
    let status: Status
    let observedAt: Date
    /// Recharge ("normal") wallets, one per currency.
    let recharge: [DSHWalletBucket]
    /// Bonus wallets, one per currency, never added to recharge.
    let bonus: [DSHWalletBucket]
}

enum DSHWalletQuota {
    static let maximumAge: TimeInterval = 15 * 60
    static let source = "deepseek-harness-extension"
    static let receiptName = "receipt.json"
    static let sourceLabel = "DSH 扩展 · 历史值"
    private static let maximumSize = 8192
    private static let maximumBuckets = 8
    private static let maximumExponent = 40
    private static let maximumSafeInteger: Int64 = 9_007_199_254_740_991

    /// `~/Library/Application Support/AIQuotaBar/DSHWallet`, from the account
    /// record rather than TokenViewer's environment.
    static var defaultDirectory: URL? {
        KimiCodeQuota.accountHome().map {
            URL(fileURLWithPath: $0, isDirectory: true)
                .appendingPathComponent("Library/Application Support/AIQuotaBar/DSHWallet", isDirectory: true)
        }
    }

    // MARK: Decimal

    /// Upstream grammar (DSH details.ts, big.js compatible):
    /// `^-?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?$`, case-insensitive, ASCII
    /// digits only. Additionally bounded: ≤ 64 characters, ≤ 38 significant
    /// digits and |exponent| ≤ 40, so every accepted value is exact.
    static func parseDecimal(_ text: String) -> Decimal? {
        let bytes = Array(text.utf8)
        guard (1...64).contains(bytes.count) else { return nil }
        var index = 0
        func digits() -> [UInt8] {
            let start = index
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            return Array(bytes[start..<index])
        }
        let negative = bytes[0] == 0x2D
        if negative { index = 1 }
        let integer = digits()
        var fraction: [UInt8] = []
        if index < bytes.count, bytes[index] == 0x2E {
            index += 1
            fraction = digits()
        }
        guard !integer.isEmpty || !fraction.isEmpty else { return nil }
        var exponent = 0
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
            index += 1
            var exponentNegative = false
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D {
                exponentNegative = bytes[index] == 0x2D
                index += 1
            }
            let exponentDigits = digits()
            guard (1...3).contains(exponentDigits.count),
                  let value = Int(String(decoding: exponentDigits, as: UTF8.self)), value <= maximumExponent else { return nil }
            exponent = exponentNegative ? -value : value
        }
        guard index == bytes.count else { return nil }
        var significant = (integer + fraction).drop { $0 == 0x30 }
        var scale = exponent - fraction.count
        while significant.count > 1, significant.last == 0x30 {
            significant = significant.dropLast()
            scale += 1
        }
        guard significant.count <= 38, (-128...127).contains(scale) else { return nil }
        guard !significant.isEmpty else { return 0 }
        guard let mantissa = Decimal(string: String(decoding: significant, as: UTF8.self),
                                     locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let value = Decimal(sign: negative ? .minus : .plus, exponent: scale, significand: mantissa)
        return value.isNaN ? nil : value
    }

    // MARK: Receipt

    enum ReceiptResult: Equatable {
        case unavailable, expired
        case snapshot(DSHWalletReceipt)
    }

    static func parse(_ data: Data, now: Date = Date()) -> DSHWalletReceipt? {
        guard case let .snapshot(receipt) = parseResult(data, now: now) else { return nil }
        return receipt
    }

    /// A stale but valid envelope has its own state. It never releases
    /// amounts or its old status; malformed and future samples are unavailable.
    static func parseResult(_ data: Data, now: Date = Date()) -> ReceiptResult {
        guard data.count <= maximumSize,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .unavailable }
        let required: Set<String> = ["version", "source", "observedAt", "status"]
        guard required.isSubset(of: object.keys),
              Set(object.keys).isSubset(of: required.union(["recharge", "bonus"])),
              integer(object["version"]) == 1, object["source"] as? String == source,
              let observed = integer(object["observedAt"]), observed > 0, observed <= maximumSafeInteger,
              let status = (object["status"] as? String).flatMap(DSHWalletReceipt.Status.init(rawValue:)) else { return .unavailable }
        // Shared local clock: valid only for (now − 15 min, now], no future skew.
        let milliseconds = (now.timeIntervalSince1970 * 1000).rounded(.down)
        guard milliseconds >= 0, milliseconds <= Double(maximumSafeInteger) else { return .unavailable }
        let nowMillis = Int64(milliseconds)
        guard observed <= nowMillis else { return .unavailable }
        let recharge: [DSHWalletBucket]
        let bonus: [DSHWalletBucket]
        switch status {
        case .ready:
            guard let parsedRecharge = buckets(object["recharge"]), let parsedBonus = buckets(object["bonus"]) else { return .unavailable }
            recharge = parsedRecharge
            bonus = parsedBonus
        case .failed, .signedOut:
            // Failure and sign-out never carry (and never retain) amounts.
            for key in ["recharge", "bonus"] where object[key] != nil {
                guard (object[key] as? [Any])?.isEmpty == true else { return .unavailable }
            }
            recharge = []
            bonus = []
        }
        guard observed > nowMillis - Int64(maximumAge * 1000) else { return .expired }
        return .snapshot(DSHWalletReceipt(status: status, observedAt: Date(timeIntervalSince1970: Double(observed) / 1000),
                                          recharge: recharge, bonus: bonus))
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double, abs(double) <= Double(maximumSafeInteger) else { return nil }
        return number.int64Value
    }

    /// One bucket per currency per list; duplicates fail closed rather than
    /// being summed. Only `currency` and a decimal-string `balance`.
    private static func buckets(_ value: Any?) -> [DSHWalletBucket]? {
        guard let list = value as? [Any], list.count <= maximumBuckets else { return nil }
        var seen: Set<DSHWalletBucket.Currency> = []
        var result: [DSHWalletBucket] = []
        for item in list {
            guard let fields = item as? [String: Any], Set(fields.keys) == ["currency", "balance"],
                  let currency = (fields["currency"] as? String).flatMap(DSHWalletBucket.Currency.init(rawValue:)),
                  let text = fields["balance"] as? String, let balance = parseDecimal(text),
                  seen.insert(currency).inserted else { return nil }
            result.append(DSHWalletBucket(currency: currency, balance: balance))
        }
        return result
    }

    // MARK: File

    /// Opens the private directory without following symlinks, then the
    /// receipt relative to that descriptor: owner-only directory, regular
    /// owner-only single-link file, at most 8 KiB.
    static func read(directory: URL, now: Date = Date()) -> DSHWalletReceipt? {
        guard case let .snapshot(receipt) = readResult(directory: directory, now: now) else { return nil }
        return receipt
    }

    static func readResult(directory: URL, now: Date = Date()) -> ReceiptResult {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return .unavailable }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else { return .unavailable }
        let fd = openat(folder, receiptName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0, info.st_size <= maximumSize,
              let data = try? handle.read(upToCount: maximumSize + 1), data.count <= maximumSize else { return .unavailable }
        return parseResult(data, now: now)
    }
}

// MARK: - Presentation and settings

extension DSHWalletQuota {
    static let cardKey = "DeepSeek Harness 钱包"
    /// Default off: the bridge is experimental until the four-part desktop
    /// gate (extension loading, balance service and session watch, in-host
    /// refresh command, private atomic receipt) has been verified by the user.
    static let enabledKey = "dshWalletReceiptExperimental"
    static let rechargePrefix = "充值 "
    static let bonusPrefix = "赠送 "

    /// Hard gate. Stays false until the real four-part desktop smoke (extension
    /// loading, balance service plus session watch, in-host refresh command,
    /// private atomic receipt) has passed; changing it is a reviewed code
    /// change, never a user preference. No setting can enable the general
    /// reader while this is false; the narrower receipt preview has its own gate.
    static let desktopGateVerified = false

    static func readerEnabled(preference: Bool, gate: Bool = desktopGateVerified) -> Bool { gate && preference }

    // The rc.5 desktop produced a private receipt on explicit command. This
    // is narrower than general desktop acceptance: no live lifecycle claim,
    // no vendor access and no migration from the old experimental toggle.
    static let previewEnabledKey = "dshWalletManualReceiptPreview"
    private static let supportedPreviewHost = PreviewHost(path: "/Applications/DeepSeek Harness.app",
                                                          bundleID: "com.deepseek.dsh", version: "0.2.2-rc.5",
                                                          build: "0.2.2-rc.5", signatureVerified: true)
    struct PreviewHost: Equatable {
        let path: String
        let bundleID: String
        let version: String
        let build: String
        let signatureVerified: Bool
    }
    enum PreviewState: Equatable {
        case unsupported, off, unavailable, expired
        case snapshot(DSHWalletReceipt)
    }

    static func supportsPreview(_ host: PreviewHost?) -> Bool { host == supportedPreviewHost }

    /// Repaint-time probes use only local file identity stamps. Cache both
    /// outcomes briefly; a changed or unreadable stamp cannot reuse approval.
    /// The bounded age covers changes elsewhere in the sealed resource tree.
    struct PreviewVerificationCache<Stamp: Equatable> {
        private var entry: (stamp: Stamp, checkedAt: TimeInterval, host: PreviewHost?)?

        mutating func resolve(stamp: Stamp?, now: TimeInterval, verify: () -> PreviewHost?) -> PreviewHost? {
            guard let stamp else { entry = nil; return nil }
            if let entry, entry.stamp == stamp, now >= entry.checkedAt, now - entry.checkedAt < 60 {
                return entry.host
            }
            let host = verify()
            entry = (stamp, now, DSHWalletQuota.supportsPreview(host) ? host : nil)
            return entry?.host
        }
    }

    struct PreviewFileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        fileprivate init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    /// Only the fixed installation is considered. No profile
    /// inspection, executable launch, or network-backed trust checks.
    static func installedPreviewHost(cache: inout PreviewVerificationCache<[PreviewFileStamp]>) -> PreviewHost? {
        let path = supportedPreviewHost.path
        let stamp = previewStamp(at: path)
        return cache.resolve(stamp: stamp, now: ProcessInfo.processInfo.systemUptime) {
            guard let host = verifyPreviewSignature(at: path),
                  previewStamp(at: path) == stamp else { return nil }
            return host
        }
    }

    private static func previewStamp(at path: String) -> [PreviewFileStamp]? {
        let parts: [(String, mode_t)] = [
            ("", S_IFDIR), ("/Contents", S_IFDIR), ("/Contents/Info.plist", S_IFREG),
            ("/Contents/MacOS", S_IFDIR), ("/Contents/MacOS/DeepSeek Harness", S_IFREG),
            ("/Contents/_CodeSignature", S_IFDIR), ("/Contents/_CodeSignature/CodeResources", S_IFREG)
        ]
        var stamps: [PreviewFileStamp] = []
        for (part, type) in parts {
            var info = stat()
            guard lstat(path + part, &info) == 0, info.st_mode & S_IFMT == type else { return nil }
            stamps.append(PreviewFileStamp(info))
        }
        return stamps
    }

    private static func verifyPreviewSignature(at path: String) -> PreviewHost? {
        let expected = supportedPreviewHost
        // Developer ID Application leaf and Developer ID CA, pinned to the
        // Apple anchor and team. Version and build are checked on signed Info.plist.
        let expression = """
        anchor apple generic and identifier "\(expected.bundleID)" and
        certificate 1[field.1.2.840.113635.100.6.2.6] exists and
        certificate leaf[field.1.2.840.113635.100.6.1.13] exists and
        certificate leaf[subject.OU] = "NAN929V4UM" and
        info[CFBundleIdentifier] = "\(expected.bundleID)" and
        info[CFBundleShortVersionString] = "\(expected.version)" and
        info[CFBundleVersion] = "\(expected.build)" and
        info[CFBundleExecutable] = "DeepSeek Harness"
        """
        var code: SecStaticCode?
        var requirement: SecRequirement?
        // CSCommon.h publishes kSecCSNoNetworkAccess; Swift does not import it.
        let noNetworkAccess: UInt32 = 1 << 29
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | noNetworkAccess)
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path, isDirectory: true) as CFURL, [], &code) == errSecSuccess,
              let code,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return nil }
        return expected
    }

    /// Lazy load ensures not even a file probe when consent or identity is absent.
    static func previewState(preference: Bool, host: PreviewHost?, load: () -> ReceiptResult) -> PreviewState {
        guard supportsPreview(host) else { return .unsupported }
        guard preference else { return .off }
        switch load() {
        case .unavailable: return .unavailable
        case .expired: return .expired
        case let .snapshot(receipt): return .snapshot(receipt)
        }
    }

    /// No percentage or denominator; amounts are exact per currency and the
    /// observation is always labelled historical.
    static func card(_ receipt: DSHWalletReceipt, now: Date = Date()) -> QuotaCard {
        let minutes = max(0, Int(now.timeIntervalSince(receipt.observedAt) / 60))
        let observed = Formatters.clock(receipt.observedAt) + (minutes == 0 ? "（刚刚）" : "（\(minutes) 分钟前）")
        let wallets = receipt.recharge.map { rechargePrefix + $0.text } + receipt.bonus.map { bonusPrefix + $0.text }
        let headline: String
        switch receipt.status {
        case .ready: headline = "历史值 · \(observed)"
        case .signedOut: headline = "未登录 · \(observed)"
        case .failed: headline = "未读到 · \(observed)"
        }
        let empty = receipt.status == .ready && wallets.isEmpty ? ["账户没有返回钱包"] : []
        return QuotaCard(provider: cardKey, headline: headline,
                         details: wallets + empty + ["观测于 \(Formatters.date(receipt.observedAt))，由 DSH 中的 /tokenviewer-wallet 手动更新；15 分钟后不再显示。"],
                         status: receipt.status == .ready ? .ok : .warning, remainingUSD: nil, statusBarHint: nil,
                         progress: [], note: "历史值，非实时", quotaSourceLabel: sourceLabel,
                         displayWallet: (receipt, minutes))
    }

    /// Wallet lines of a DSH card, in recharge-then-bonus order.
    static func walletLines(_ card: QuotaCard?) -> [String] {
        card?.details.filter { $0.hasPrefix(rechargePrefix) || $0.hasPrefix(bonusPrefix) } ?? []
    }

    /// Exact bonus amounts for a second line, so a bonus-only wallet is visible.
    static func bonusValue(_ card: QuotaCard?) -> String? {
        let bonus = walletLines(card).filter { $0.hasPrefix(bonusPrefix) }.map { String($0.dropFirst(bonusPrefix.count)) }
        return bonus.isEmpty ? nil : bonusPrefix + bonus.joined(separator: " · ")
    }

    /// Compact value for one row: exact recharge amounts, else the state.
    static func compactValue(_ card: QuotaCard) -> String {
        let recharge = walletLines(card).filter { $0.hasPrefix(rechargePrefix) }.map { String($0.dropFirst(rechargePrefix.count)) }
        if !recharge.isEmpty { return recharge.joined(separator: " · ") }
        if card.headline.hasPrefix("未登录") { return "未登录" }
        if card.headline.hasPrefix("未读到") { return "未读到" }
        return walletLines(card).isEmpty ? "无钱包" : "无充值钱包"
    }

    static let extensionNotice = """
    DeepSeek Harness 钱包读取是实验功能，尚未在桌面版完成验证。在真实桌面验收通过之前，本版的读取开关保持停用，TokenViewer 不会读取凭条。

    启用方法（由你在 DSH 中亲自操作，TokenViewer 不会自动安装）：
    1. 在 Finder 中打开 TokenViewer 附带的扩展目录（下方按钮）。
    2. 在终端运行 dsh plugin --profile <你的配置名> add <扩展目录路径>，然后重新启动 DeepSeek Harness 桌面版。
    3. 在 DSH 输入框输入 /tokenviewer-wallet。扩展只在此时调用官方账户服务读取钱包，不重试、不定时；若登录已过期，官方宿主会使过期登录失效并请你重新登录。
    4. 回到这里打开“读取 DSH 钱包凭条”。

    显示规则：只显示 15 分钟内的观测，始终标为历史值；充值与赠送、人民币与美元分开显示，不相加、不换算。登出、切换账号、重启 DSH 或扩展停用时凭条会被清除。

    断开：关闭本开关，并运行 dsh plugin --profile <配置名> remove tokenviewer-dsh-wallet。
    """
}

/// Event-based invalidation: any create, replace or erase inside the receipt
/// folder (the extension's atomic rename or its sign-out/account-change
/// unlink) calls back on the main queue at once, independent of the refresh
/// cadence or a paused timer.
final class DSHReceiptWatcher {
    private var source: DispatchSourceFileSystemObject?
    private(set) var directory: String?

    var isWatching: Bool { source != nil }

    @discardableResult
    func start(directory path: String, onChange: @escaping () -> Void) -> Bool {
        if directory == path, source != nil { return true }
        stop()
        let fd = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename, .extend, .attrib, .link, .revoke], queue: .main)
        source.setEventHandler { [weak self] in
            // The folder itself went away: stop, so the next display re-arms.
            if let self, let data = self.source?.data, !data.intersection([.delete, .rename, .revoke]).isEmpty { self.stop() }
            onChange()
        }
        source.setCancelHandler { close(fd) }
        self.source = source
        directory = path
        source.resume()
        return true
    }

    func stop() {
        source?.cancel()
        source = nil
        directory = nil
    }

    deinit { stop() }
}
