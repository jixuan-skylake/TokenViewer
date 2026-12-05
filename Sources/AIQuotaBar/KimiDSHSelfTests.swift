import AppKit
import Darwin

/// Kimi Code and DeepSeek Harness wallet regression tests. Everything here is
/// synthetic: a throwaway fake `@moonshot-ai/kimi-code` package run by a local
/// Node, `/bin/sh` process-group fixtures and handwritten receipts. No real
/// account, login store, provider endpoint or installed CLI is touched.
enum KimiDSHSelfTests {
    @MainActor static func run(_ reporter: TestReporter) {
#if KIMI_CLEANUP_R3_TEST
        testKimiCleanupR3(reporter)
#else
        testKimiParse(reporter)
        testKimiBootLine(reporter)
        testKimiStore(reporter)
        testKimiEnvironment(reporter)
        testKimiSupervisor(reporter)
        testKimiPinning(reporter)
        testKimiEndToEnd(reporter)
        testKimiPortClosureWait(reporter)
        testKimiConnectionFlow(reporter)
        testSetupConnectionPaths(reporter)
        testKimiFirstReadConsent(reporter)
        testDSHDecimals(reporter)
        testDSHReceipts(reporter)
        testDSHManualPreview(reporter)
        testDSHFiles(reporter)
        testDSHExtensionCompatibility(reporter)
        testPresentation(reporter)
        testDSHWatcher(reporter)
        testKimiVersionGate(reporter)
        testKimiExitDisposition(reporter)
        testKimiCleanupR3(reporter)
        // Last: before the R2 fix this input traps the whole process.
        testKimiChunkBounds(reporter)
#endif
    }

    private static func testKimiCleanupR3(_ reporter: TestReporter) {
        reporter.group("Kimi R3 · 取消与清理确认")
        // Bind an owned ephemeral address without listening. No request can
        // be served; cancellation must win over its connection refusal.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return reporter.check("创建合成地址", false) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let inspected = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard bound == 0, inspected == 0 else { return reporter.check("取得合成地址", false) }
        let result = KimiLoopbackHTTP.get(port: UInt16(bigEndian: address.sin_port), path: "/", bearer: "synthetic",
                                         timeout: 1, maximumBody: 256, cancelled: { true })
        reporter.equal("连接前已经取消不返回传输失败", result.failure, .cancelled)

        // Deterministic pending-connect path, without sockets or an endpoint.
        var tick: TimeInterval = 0
        var slices: [Int32] = []
        let interrupted = KimiLoopbackHTTP.waitForConnect(until: 1, cancelled: { tick >= 0.05 }, uptime: { tick }) { millis in
            slices.append(millis)
            tick += Double(millis) / 1000
            return .ready // Cancellation racing readiness must still win.
        }
        reporter.equal("取消优先于迟到的连接就绪", interrupted, .cancelled)
        reporter.equal("待连接取消在第一个 50ms 时间片后返回", slices, [50])
        tick = 0
        slices = []
        let timeout = KimiLoopbackHTTP.waitForConnect(until: 0.12, cancelled: { false }, uptime: { tick }) { millis in
            slices.append(millis)
            tick += Double(millis) / 1000
            return .pending
        }
        reporter.equal("未取消的待连接返回超时", timeout, .timeout)
        reporter.check("每次轮询都受原截止时间限制", slices.count == 3 && slices.allSatisfy { (1...50).contains($0) } && tick < 0.122)
        let failed = KimiLoopbackHTTP.waitForConnect(until: 1, cancelled: { false }, uptime: { 0 }) { _ in .failed }
        reporter.equal("非重试轮询错误不是超时", failed, .transport)

        func forced(owned: Bool = true, leader: Bool = true, sent: Bool = true,
                    reaped: Bool = true, absent: Bool = true) -> (KimiStopVerdict, [String]) {
            var calls: [String] = []
            let verdict = KimiSupervisedProcess.confirmForcedStop(
                ownsUnreapedChild: { calls.append("owned"); return owned },
                isGroupLeader: { calls.append("leader"); return leader },
                signalGroup: { calls.append("signal"); return sent },
                reapedAfterSIGKILL: { calls.append("reap"); return reaped },
                groupGone: { calls.append("absence"); return absent }
            )
            return (verdict, calls)
        }
        let lost = forced(owned: false)
        reporter.check("丢失子进程身份时不查组也不发送信号", lost.0 == .incomplete && lost.1 == ["owned"])
        let moved = forced(leader: false)
        reporter.check("不是已验证组长时不发送信号", moved.0 == .incomplete && moved.1 == ["owned", "leader"])
        let signalFailed = forced(sent: false)
        reporter.check("发送失败不宣称强制清理", signalFailed.0 == .incomplete && signalFailed.1.last == "signal")
        let unreaped = forced(reaped: false)
        reporter.check("没有真实 SIGKILL 回收证据不宣称清理", unreaped.0 == .incomplete && unreaped.1.last == "reap")
        reporter.equal("仅回收 supervisor、组还存在时清理不完整", forced(absent: false).0, .incomplete)
        reporter.equal("只有完成发送、真实回收与整组消失才报告强制清理", forced().0, .forced)

        for mismatch: KimiCodeFailure in [.unsupportedNode, .unsupportedCLI] {
            reporter.equal("预检保留清理不完整 (\(mismatch))",
                           KimiCodeQuota.pinVersionFailure(.cleanupIncomplete, mismatch: mismatch), .cleanupIncomplete)
            reporter.equal("预检保留取消 (\(mismatch))",
                           KimiCodeQuota.pinVersionFailure(.cancelled, mismatch: mismatch), .cancelled)
            reporter.equal("非清理失败保留原版本错误分类 (\(mismatch))",
                           KimiCodeQuota.pinVersionFailure(.startup, mismatch: mismatch), mismatch)
        }

        // Exercise the production receipt/ownership/absence checks on only
        // our supervisor and a harmless, owned fixture. No shell or vendor CLI.
        guard let dir = temporaryDirectory("kimi-r3-cleanup") else { return reporter.check("创建进程测试目录", false) }
        defer { try? FileManager.default.removeItem(at: dir) }
        func launchFixture() -> KimiSupervisedProcess? {
            KimiSupervisedProcess.launch(program: "/usr/bin/true", arguments: [], environment: [:],
                                         directory: dir.path, graceMillis: 100)
        }
        if let clean = launchFixture() {
            let outcome = clean.readUntilExit(maxBytes: 256, timeout: 2)
            reporter.equal("合成命令正常退出", outcome, .exited(.code(0), Data()))
            reporter.equal("生产正常清理有明确的整组消失证据", clean.stop(), .clean)
        } else { reporter.check("生成正常退出的合成进程", false) }
        if let hung = launchFixture() {
            let outcome = hung.readUntilExit(maxBytes: 256, timeout: 2)
            let canStop = outcome == .exited(.code(0), Data()) && hung.pid > 1 &&
                getpgid(hung.pid) == hung.pid && hung.pid != getpgrp()
            if canStop && kill(hung.pid, SIGSTOP) == 0 {
                let start = ProcessInfo.processInfo.systemUptime
                let verdict = hung.stop()
                reporter.equal("生产后备清理确认已拥有的合成组消失", verdict, .forced)
                reporter.check("后备清理有界", ProcessInfo.processInfo.systemUptime - start < 5)
                reporter.check("合成组被回收后查无此组", killpg(hung.pid, 0) == -1 && errno == ESRCH)
            } else {
                _ = hung.stop()
                reporter.check("验证并挂起本次专属 supervisor", false)
            }
        } else { reporter.check("生成专属后备清理合成进程", false) }
    }

    // MARK: - Fixtures

    private static func temporaryDirectory(_ label: String) -> URL? {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tv-kd-\(label)-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            return realURL(url)
        } catch { return nil }
    }

    /// realpath(3); URL.resolvingSymlinksInPath strips `/private` from `/private/var`.
    private static func realURL(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    /// Test-only Node lookup. Production never discovers Node; the user selects it.
    private static func testNode() -> String? {
        ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func writeScript(_ url: URL, _ body: String) -> Bool {
        do {
            try Data(body.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return true
        } catch { return false }
    }

    private static func alive(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    private static func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < end {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    private static func pids(in file: URL) -> [pid_t] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { pid_t($0) }
    }

    private static let fakeCLI = #"""
    import { readFileSync, appendFileSync, closeSync } from 'node:fs';
    import { createServer } from 'node:http';
    import { spawn } from 'node:child_process';
    import { fileURLToPath } from 'node:url';
    import { dirname, join } from 'node:path';
    const here = dirname(fileURLToPath(import.meta.url));
    const mode = JSON.parse(readFileSync(join(here, 'mode.json'), 'utf8'));
    const log = (value) => appendFileSync(join(here, 'events.jsonl'), JSON.stringify(value) + '\n');
    const args = process.argv.slice(2);
    log({ pid: process.pid, args });
    if (args.length === 1 && args[0] === '--version') {
      const version = (mode.version ?? '2.8.1') + '\n';
      const exitCode = mode.versionExit ?? 0;
      if (mode.versionLinger) {
        // Correct output, then stdout closes but the process never exits.
        process.stdout.write(version, () => { closeSync(1); setInterval(() => {}, 1000); });
      } else if (mode.versionLate) {
        setTimeout(() => process.stdout.write(version, () => process.exit(exitCode)), 200);
      } else {
        process.stdout.write(version, () => process.exit(exitCode));
      }
    } else if (args.join(' ') === 'web --port 0 --json') {
      let server;
      process.on('SIGTERM', () => {
        if (mode.ignoreTerm) return;
        if (server) server.close();
        process.exit(0);
      });
      if (mode.descendant) {
        const child = spawn(process.execPath,
          ['-e', "process.on('SIGTERM',()=>{});setInterval(()=>{},1000)"], { stdio: 'ignore' });
        log({ descendant: child.pid });
      }
      if (mode.hang) {
        setInterval(() => {}, 1000);
      } else {
        server = createServer((req, res) => {
          log({ method: req.method, url: req.url, authorization: req.headers.authorization ?? null,
                headers: Object.keys(req.headers).sort() });
          if (mode.redirect) {
            res.writeHead(302, { location: 'http://127.0.0.1:9/api/v1/oauth/usage' });
            res.end();
            return;
          }
          const body = typeof mode.body === 'string' ? mode.body : JSON.stringify(mode.body ?? {});
          res.writeHead(mode.status ?? 200, { 'content-type': 'application/json' });
          res.end(body);
        });
        server.listen(0, '127.0.0.1', () => {
          const port = server.address().port;
          log({ port });
          const token = 'SyntheticToken_0123456789-abcdefghijklmnopqrstu';
          const line = mode.bootLine
            ? mode.bootLine.replaceAll('PORT', String(port)).replaceAll('TOKEN', token)
            : JSON.stringify({ origin: `http://127.0.0.1:${port}`, ws_url: `ws://127.0.0.1:${port}/api/v1/ws`,
                               token, kimi_agent_protocol_version: mode.protocol ?? '1.0.0' });
          process.stdout.write(line + '\n');
        });
      }
    } else {
      process.exit(2);
    }
    """#

    private struct FakePackage {
        let root: URL
        let dist: URL
        var entry: URL { dist.appendingPathComponent("main.mjs") }
        var events: URL { dist.appendingPathComponent("events.jsonl") }

        func setMode(_ mode: [String: Any]) -> Bool {
            try? FileManager.default.removeItem(at: events)
            guard let data = try? JSONSerialization.data(withJSONObject: mode) else { return false }
            return (try? data.write(to: dist.appendingPathComponent("mode.json"))) != nil
        }

        func eventLines() -> [[String: Any]] {
            guard let text = try? String(contentsOf: events, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }
        }

        func recordedPids() -> [pid_t] {
            eventLines().flatMap { line -> [pid_t] in
                ["pid", "descendant"].compactMap { (line[$0] as? NSNumber).map { pid_t($0.int32Value) } }
            }
        }
    }

    private static func makeFakePackage(in base: URL, name: String = "@moonshot-ai/kimi-code",
                                        version: String = "2.8.1") -> FakePackage? {
        let root = base.appendingPathComponent("lib/node_modules/@moonshot-ai/kimi-code", isDirectory: true)
        let dist = root.appendingPathComponent("dist", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
            let manifest: [String: Any] = ["name": name, "version": version, "type": "module",
                                           "bin": ["kimi": "dist/main.mjs"], "engines": ["node": ">=22.19.0"]]
            try JSONSerialization.data(withJSONObject: manifest).write(to: root.appendingPathComponent("package.json"))
            try Data(fakeCLI.utf8).write(to: dist.appendingPathComponent("main.mjs"))
            let package = FakePackage(root: root, dist: dist)
            return package.setMode([:]) ? package : nil
        } catch { return nil }
    }

    private static let fastLimits: KimiCodeQuota.Limits = {
        var limits = KimiCodeQuota.Limits()
        limits.versionTimeout = 8
        limits.startupTimeout = 1.5
        limits.requestTimeout = 4
        limits.graceMillis = 300
        return limits
    }()

    // MARK: - Kimi parsing

    private static func usage(_ usages: Any, kind: String = "ok", code: Int = 0) -> Data {
        let object: [String: Any] = ["code": code, "msg": "", "request_id": "r",
                                     "data": ["kind": kind, "quota": ["usages": usages, "extraUsage": NSNull()]]]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private static func testKimiParse(_ reporter: TestReporter) {
        reporter.group("Kimi Code 额度响应解析（仅 ratio）")
        let upstream = Data(#"""
        {"code":0,"msg":"","request_id":"r","data":{"kind":"ok","quota":{"usages":{
          "limit5h":{"usedRatio":0.3,"resetAt":"2030-01-01T00:00:00.000Z"},
          "monthTotal":{"usedRatio":0.4,"resetAt":"2030-02-01T00:00:00.000Z"},
          "monthCode":{"usedRatio":0.25}},
          "extraUsage":{"balanceCents":500,"totalCents":1000,"monthlyChargeLimitEnabled":true,
            "monthlyChargeLimitCents":2000,"monthlyUsedCents":1500,"currency":"CNY"}}}}
        """#.utf8)
        if case let .success(reading) = KimiCodeQuota.parse(upstream) {
            reporter.equal("上游样例得到三个已知窗口", reading.windows.map(\.kind), [.fiveHour, .monthCode, .monthTotal])
            reporter.equal("五小时剩余 70%", reading.windows.first?.remainingPercent, 70)
            reporter.equal("月度 Code 剩余 75%", reading.windows.first { $0.kind == .monthCode }?.remainingPercent, 75)
            reporter.check("保留有效重置时间", reading.windows.first?.resetAt == Date(timeIntervalSince1970: 1_893_456_000))
            reporter.check("缺少重置时间时不补造", reading.windows.first { $0.kind == .monthCode }?.resetAt == nil)
        } else {
            reporter.check("上游样例可以解析", false)
        }
        if case let .success(reading) = KimiCodeQuota.parse(usage(["limit7d": ["usedRatio": 0.5]])) {
            reporter.equal("旧套餐每周窗口单独保留", reading.windows.map(\.kind), [.weekly])
        } else { reporter.check("旧套餐每周窗口可以解析", false) }
        if case let .success(reading) = KimiCodeQuota.parse(usage(["limit5h": ["usedRatio": 1], "monthCode": ["usedRatio": 1.7]])) {
            reporter.equal("真实用尽为 0% 剩余", reading.windows.first?.remainingPercent, 0)
            reporter.equal("超额使用饱和为 0% 而不是负数", reading.windows.last?.remainingPercent, 0)
        } else { reporter.check("用尽与超额可以解析", false) }
        if case let .success(reading) = KimiCodeQuota.parse(usage(["limit5h": ["usedRatio": 0]])) {
            reporter.equal("未使用为 100% 剩余", reading.windows.first?.remainingPercent, 100)
        } else { reporter.check("零用量可以解析", false) }

        let partial = usage(["limit5h": ["usedRatio": -0.1], "limit7d": ["usedRatio": "0.3"],
                             "monthCode": ["usedRatio": true], "monthTotal": ["usedRatio": 0.2, "resetAt": "not-a-date"]])
        if case let .success(reading) = KimiCodeQuota.parse(partial) {
            reporter.equal("负数、字符串和布尔 ratio 都被丢弃", reading.windows.map(\.kind), [.monthTotal])
            reporter.check("无效重置时间不补造", reading.windows.first?.resetAt == nil)
        } else { reporter.check("部分畸形窗口仍保留有效窗口", false) }

        let capacityOnly = usage(["limit5h": ["limit": 0, "used": 0], "monthCode": ["remaining": 10, "limit": 0]])
        reporter.equal("只有容量没有 ratio 时不推算", KimiCodeQuota.parse(capacityOnly).failure, .noValidWindow)
        reporter.equal("空 usages 不可用", KimiCodeQuota.parse(usage([String: Any]())).failure, .noValidWindow)
        reporter.equal("只有未知窗口不可用", KimiCodeQuota.parse(usage(["limit_day": ["usedRatio": 0.1]])).failure, .noValidWindow)
        reporter.equal("全部已知窗口畸形不可用",
                       KimiCodeQuota.parse(usage(["limit5h": ["usedRatio": "x"], "monthCode": NSNull()])).failure, .noValidWindow)
        reporter.equal("缺少 usages 不可用", KimiCodeQuota.parse(Data(#"{"code":0,"data":{"kind":"ok","quota":{}}}"#.utf8)).failure, .noValidWindow)
        reporter.equal("信封 code 非 0 视为账号错误", KimiCodeQuota.parse(usage(["limit5h": ["usedRatio": 0.1]], code: 40001)).failure, .accountError)
        reporter.equal("401 错误视为需要重新授权",
                       KimiCodeQuota.parse(Data(#"{"code":0,"data":{"kind":"error","message":"x","status":401}}"#.utf8)).failure, .authorization)
        reporter.equal("其他账号错误不可用",
                       KimiCodeQuota.parse(Data(#"{"code":0,"data":{"kind":"error","message":"x","status":500}}"#.utf8)).failure, .accountError)
        reporter.equal("未知 kind 失败关闭",
                       KimiCodeQuota.parse(Data(#"{"code":0,"data":{"kind":"partial","quota":{}}}"#.utf8)).failure, .malformed)
        reporter.equal("code 为布尔值时失败关闭",
                       KimiCodeQuota.parse(Data(#"{"code":false,"data":{"kind":"ok","quota":{"usages":{"limit5h":{"usedRatio":0.1}}}}}"#.utf8)).failure, .malformed)
        let oversized = Data(repeating: 0x20, count: 70 * 1024) + usage(["limit5h": ["usedRatio": 0.1]])
        reporter.equal("超长响应拒绝", KimiCodeQuota.parse(oversized).failure, .malformed)
        reporter.equal("非 JSON 拒绝", KimiCodeQuota.parse(Data("<html>".utf8)).failure, .malformed)
    }

    private static func testKimiBootLine(_ reporter: TestReporter) {
        reporter.group("Kimi JSON 启动行校验")
        let token = "SyntheticToken_0123456789-abcdefghijklmnopqrstu"
        func line(origin: String = "http://127.0.0.1:41234", ws: String = "ws://127.0.0.1:41234/api/v1/ws",
                  token: String = token, protocolVersion: String = "1.0.0", extra: [String: Any] = [:]) -> String {
            var object: [String: Any] = ["origin": origin, "ws_url": ws, "token": token,
                                         "kimi_agent_protocol_version": protocolVersion]
            object.merge(extra) { $1 }
            return String(data: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), encoding: .utf8) ?? ""
        }
        reporter.equal("接受纯 127.0.0.1 临时端口", try? KimiCodeQuota.parseBootLine(line()).get(),
                       KimiBootLine(port: 41234, token: token))
        reporter.equal("拒绝 localhost", KimiCodeQuota.parseBootLine(line(origin: "http://localhost:41234")).failure, .originRejected)
        reporter.equal("拒绝带路径的 origin", KimiCodeQuota.parseBootLine(line(origin: "http://127.0.0.1:41234/x")).failure, .originRejected)
        reporter.equal("拒绝带凭据的 origin", KimiCodeQuota.parseBootLine(line(origin: "http://u:p@127.0.0.1:41234")).failure, .originRejected)
        reporter.equal("拒绝 https/其他主机", KimiCodeQuota.parseBootLine(line(origin: "https://127.0.0.1:41234")).failure, .originRejected)
        reporter.equal("拒绝 0.0.0.0", KimiCodeQuota.parseBootLine(line(origin: "http://0.0.0.0:41234")).failure, .originRejected)
        reporter.equal("拒绝端口 0", KimiCodeQuota.parseBootLine(line(origin: "http://127.0.0.1:0", ws: "ws://127.0.0.1:0/api/v1/ws")).failure, .originRejected)
        reporter.equal("拒绝越界端口", KimiCodeQuota.parseBootLine(line(origin: "http://127.0.0.1:70000", ws: "ws://127.0.0.1:70000/api/v1/ws")).failure, .originRejected)
        reporter.equal("ws_url 与 origin 不一致时拒绝", KimiCodeQuota.parseBootLine(line(ws: "ws://127.0.0.1:1/api/v1/ws")).failure, .originRejected)
        reporter.equal("协议版本不是 1.0.0 时拒绝", KimiCodeQuota.parseBootLine(line(protocolVersion: "1.1.0")).failure, .protocolMismatch)
        reporter.equal("令牌含换行时拒绝", KimiCodeQuota.parseBootLine(line(token: "abc\r\nX-Evil: 1")).failure, .malformed)
        reporter.equal("空令牌拒绝", KimiCodeQuota.parseBootLine(line(token: "")).failure, .malformed)
        reporter.equal("多余字段失败关闭", KimiCodeQuota.parseBootLine(line(extra: ["debug": true])).failure, .malformed)
        reporter.equal("非 JSON 启动行拒绝", KimiCodeQuota.parseBootLine("Kimi server: http://127.0.0.1:1/#token=x").failure, .malformed)
    }

    private static func testKimiStore(_ reporter: TestReporter) {
        reporter.group("Kimi 读数清除与迟到结果")
        let reading = KimiCodeReading(windows: [KimiCodeWindow(kind: .fiveHour, usedRatio: 0.2, resetAt: nil)],
                                      observedAt: Date())
        let store = KimiCodeStore()
        var ticket = store.begin(fingerprint: "a")
        reporter.check("成功结果被接受", store.finish(ticket, .success(reading)) && store.reading == reading)
        ticket = store.begin(fingerprint: "a")
        store.finish(ticket, .failure(.authorization))
        reporter.check("先有有效读数，再遇到授权失败后清空", store.reading == nil && store.lastFailure == .authorization)
        ticket = store.begin(fingerprint: "a")
        store.finish(ticket, .success(reading))
        ticket = store.begin(fingerprint: "a")
        store.finish(ticket, .failure(.timeout))
        reporter.check("先有有效读数，再超时后清空", store.reading == nil && store.lastFailure == .timeout)
        ticket = store.begin(fingerprint: "a")
        store.reconfigure()
        reporter.check("配置变更后迟到的成功结果被丢弃", !store.finish(ticket, .success(reading)) && store.reading == nil)
        ticket = store.begin(fingerprint: "a")
        store.finish(ticket, .success(reading))
        store.disconnect()
        reporter.check("断开后立即清空", store.reading == nil)
        let late = store.begin(fingerprint: "a")
        store.disconnect()
        reporter.check("断开后迟到的结果被丢弃", !store.finish(late, .success(reading)) && store.reading == nil)
        let first = store.begin(fingerprint: "a")
        let second = store.begin(fingerprint: "a")
        store.finish(second, .failure(.startup))
        reporter.check("较早的刷新不能覆盖最新失败", !store.finish(first, .success(reading)) && store.reading == nil)
    }

    // MARK: - Environment and process group

    private static func testKimiEnvironment(_ reporter: TestReporter) {
        reporter.group("Kimi 子进程白名单环境")
        let env = KimiCodeQuota.environment(home: "/Users/example", temporary: "/private/var/folders/x/T/run/tmp")
        reporter.equal("只含 HOME/TMPDIR/PATH/遥测关闭", Set(env.keys), ["HOME", "TMPDIR", "PATH", "KIMI_DISABLE_TELEMETRY"])
        reporter.equal("固定关闭匿名遥测", env["KIMI_DISABLE_TELEMETRY"], "1")
        reporter.equal("固定可信搜索路径", env["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")

        guard let dir = temporaryDirectory("env") else { return reporter.check("创建环境测试目录", false) }
        defer { try? FileManager.default.removeItem(at: dir) }
        let dump = dir.appendingPathComponent("dump.sh")
        guard writeScript(dump, "#!/bin/sh\n/usr/bin/env\necho \"CWD_PROBE=$(pwd -P)\"\n") else { return reporter.check("写入环境探针", false) }
        let sentinels = ["KIMI_CODE_BASE_URL": "http://127.0.0.1:9/sentinel", "HTTPS_PROXY": "http://127.0.0.1:9",
                         "NODE_OPTIONS": "--require=/sentinel.js", "KIMI_DISABLE_TELEMETRY": "0",
                         "KIMI_HOME": "/sentinel-home", "ALL_PROXY": "socks5://127.0.0.1:9"]
        for (key, value) in sentinels { setenv(key, value, 1) }
        defer { for key in sentinels.keys { unsetenv(key) } }
        guard let process = KimiSupervisedProcess.launch(program: dump.path, arguments: [], environment: env,
                                                         directory: dir.path, graceMillis: 300),
              case let .exited(.code(0), output) = process.readUntilExit(maxBytes: 4096, timeout: 5) else {
            return reporter.check("经 supervisor 启动环境探针", false)
        }
        let verdict = process.stop()
        let seen = Dictionary(String(decoding: output, as: UTF8.self).split(separator: "\n").compactMap { line -> (String, String)? in
            guard let eq = line.firstIndex(of: "=") else { return nil }
            return (String(line[..<eq]), String(line[line.index(after: eq)...]))
        }, uniquingKeysWith: { $1 })
        reporter.equal("子进程只看到白名单变量（父进程哨兵均被忽略）", Set(seen.keys).subtracting(["PWD", "SHLVL", "_", "OLDPWD", "CWD_PROBE"]),
                       Set(env.keys))
        reporter.equal("子进程收到固定遥测开关", seen["KIMI_DISABLE_TELEMETRY"], "1")
        reporter.check("工作目录是指定的独立目录", seen["CWD_PROBE"] == dir.path, seen["CWD_PROBE"] ?? "nil")
        reporter.check("探针结束后 supervisor 干净退出", verdict == .clean, "\(verdict)")
    }

    private static func testKimiSupervisor(_ reporter: TestReporter) {
        reporter.group("Kimi 独立进程组与父进程退出")
        guard let dir = temporaryDirectory("group") else { return reporter.check("创建进程组测试目录", false) }
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = ["PATH": "/usr/bin:/bin"]

        // 1. Cooperative CLI with an ordinary descendant: both leave on TERM.
        let polite = dir.appendingPathComponent("polite.sh")
        let politePids = dir.appendingPathComponent("polite.pids")
        _ = writeScript(polite, "#!/bin/sh\n( while :; do sleep 1; done ) &\necho \"$$ $!\" > \"$1\"\nwhile :; do sleep 1; done\n")
        if let process = KimiSupervisedProcess.launch(program: polite.path, arguments: [politePids.path], environment: env,
                                                      directory: dir.path, graceMillis: 1500) {
            _ = waitUntil(3) { pids(in: politePids).count == 2 }
            let recorded = pids(in: politePids)
            let leader = process.pid
            reporter.check("supervisor 是独立进程组组长，CLI 与子孙进程留在该组",
                           recorded.count == 2 && getpgid(leader) == leader && leader != getpgrp() &&
                            recorded.allSatisfy { getpgid($0) == leader })
            let verdict = process.stop()
            reporter.check("正常停止：TERM 后整组退出且无需升级", verdict == .clean, "\(verdict)")
            reporter.check("正常停止：CLI 与子孙进程均已结束", waitUntil(2) { recorded.allSatisfy { !alive($0) } } && recorded.count == 2)
            reporter.check("supervisor 已被回收", !alive(leader))
        } else { reporter.check("启动合成 CLI", false) }

        // 2. Hung CLI and descendant that ignore TERM: bounded escalation.
        let stubborn = dir.appendingPathComponent("stubborn.sh")
        let stubbornPids = dir.appendingPathComponent("stubborn.pids")
        _ = writeScript(stubborn, "#!/bin/sh\ntrap '' TERM\n( trap '' TERM; while :; do sleep 1; done ) &\necho \"$$ $!\" > \"$1\"\nwhile :; do :; done\n")
        if let process = KimiSupervisedProcess.launch(program: stubborn.path, arguments: [stubbornPids.path], environment: env,
                                                      directory: dir.path, graceMillis: 300) {
            _ = waitUntil(3) { pids(in: stubbornPids).count == 2 }
            let recorded = pids(in: stubbornPids)
            let started = ProcessInfo.processInfo.systemUptime
            let verdict = process.stop()
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            reporter.check("挂起进程：宽限后升级为整组 SIGKILL", verdict == .escalated, "\(verdict)")
            reporter.check("挂起进程：停止耗时有界", elapsed >= 0.25 && elapsed < 3, "\(elapsed)")
            reporter.check("挂起进程：CLI 与子孙进程均已结束", waitUntil(2) { recorded.allSatisfy { !alive($0) } } && recorded.count == 2)
        } else { reporter.check("启动挂起的合成 CLI", false) }

        // 3. Parent closes the lifetime channel without a stop request (crash path).
        let orphanPids = dir.appendingPathComponent("orphan.pids")
        if let process = KimiSupervisedProcess.launch(program: stubborn.path, arguments: [orphanPids.path], environment: env,
                                                      directory: dir.path, graceMillis: 300) {
            _ = waitUntil(3) { pids(in: orphanPids).count == 2 }
            let recorded = pids(in: orphanPids)
            process.abandonControlChannel()
            reporter.check("生命周期通道 EOF：supervisor 自行清理整组",
                           waitUntil(4) { recorded.allSatisfy { !alive($0) } } && recorded.count == 2)
            reporter.check("生命周期通道 EOF：supervisor 自身退出", process.reap(timeout: 3))
        } else { reporter.check("启动通道测试 CLI", false) }

        // 4. A real synthetic parent process is SIGKILLed while holding the channel.
        let killedPids = dir.appendingPathComponent("killed.pids")
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        parent.arguments = ["--kimi-supervisor-parent-fixture", stubborn.path, killedPids.path]
        var fixtureEnvironment = env
        fixtureEnvironment["AIQUOTABAR_KD_FIXTURE"] = "1"
        parent.environment = fixtureEnvironment
        let pipe = Pipe()
        parent.standardOutput = pipe
        parent.standardError = FileHandle.nullDevice
        do {
            try parent.run()
            let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            let supervisor = pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            _ = waitUntil(3) { pids(in: killedPids).count == 2 }
            let recorded = pids(in: killedPids)
            kill(parent.processIdentifier, SIGKILL)
            parent.waitUntilExit()
            reporter.check("被杀父进程：supervisor 检测到断开并清理整组",
                           supervisor > 0 && recorded.count == 2 && waitUntil(4) { recorded.allSatisfy { !alive($0) } })
            reporter.check("被杀父进程：supervisor 不残留", waitUntil(3) { !alive(supervisor) })
        } catch { reporter.check("启动合成父进程", false) }
        testFixtureScope(reporter, directory: dir, allowed: stubborn)
    }

    /// Independent assertions on the fixture's refusal paths.
    private static func testFixtureScope(_ reporter: TestReporter, directory: URL, allowed: URL) {
        reporter.group("Kimi 父进程夹具的使用范围")
        let scope = KimiSupervisedProcess.fixtureProgramAllowed
        reporter.check("本人 tv-kd 测试目录中的合成程序可用", scope(allowed.path))
        reporter.check("系统程序 /bin/sh 被拒绝", !scope("/bin/sh"))
        let outward = directory.appendingPathComponent("outward-link")
        try? FileManager.default.createSymbolicLink(atPath: outward.path, withDestinationPath: "/bin/sleep")
        reporter.check("指向测试目录之外的符号链接被拒绝", !scope(outward.path))
        let nested = directory.appendingPathComponent("nested", isDirectory: true)
        _ = mkdir(nested.path, 0o700)
        let deep = nested.appendingPathComponent("program.sh")
        _ = writeScript(deep, "#!/bin/sh\nexit 0\n")
        reporter.check("测试目录下更深一层的程序被拒绝", !scope(deep.path))
        reporter.check("不存在的路径被拒绝", !scope(directory.appendingPathComponent("absent").path))

        // Each refusal is its own process with a watchdog; a fixture that
        // ignored the gate would still be running and fail the check.
        let executable = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        func refusalStatus(program: String, environment: [String: String]) -> Int32 {
            let fixture = Process()
            fixture.executableURL = executable
            fixture.arguments = ["--kimi-supervisor-parent-fixture", program]
            fixture.environment = environment
            fixture.standardOutput = FileHandle.nullDevice
            fixture.standardError = FileHandle.nullDevice
            guard (try? fixture.run()) != nil else { return -1 }
            let watchdog = DispatchWorkItem { if fixture.isRunning { fixture.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: watchdog)
            fixture.waitUntilExit()
            watchdog.cancel()
            return fixture.terminationReason == .exit ? fixture.terminationStatus : -2
        }
        reporter.equal("没有测试开关时夹具立即退出 125",
                       refusalStatus(program: allowed.path, environment: ["PATH": "/usr/bin:/bin"]), 125)
        reporter.equal("开关打开但程序在测试目录之外时夹具退出 125",
                       refusalStatus(program: "/bin/sleep", environment: ["PATH": "/usr/bin:/bin", "AIQUOTABAR_KD_FIXTURE": "1"]), 125)
        reporter.equal("开关取值不是 1 时夹具退出 125",
                       refusalStatus(program: allowed.path, environment: ["PATH": "/usr/bin:/bin", "AIQUOTABAR_KD_FIXTURE": "yes"]), 125)
    }

    // MARK: - Pinning

    private static func testKimiPinning(_ reporter: TestReporter) {
        reporter.group("Kimi Node 与官方入口固定")
        guard let base = temporaryDirectory("pin") else { return reporter.check("创建固定测试目录", false) }
        defer { try? FileManager.default.removeItem(at: base) }
        // A script or wrapper selected as "Node" is rejected before any launch:
        // it would leave a marker if it ever ran.
        let marker = base.appendingPathComponent("wrapper-ran")
        let wrapper = base.appendingPathComponent("node")
        _ = writeScript(wrapper, "#!/bin/sh\ntouch \"\(marker.path)\"\necho v99.0.0\n")
        guard let package = makeFakePackage(in: base) else { return reporter.check("写入合成官方包", false) }
        reporter.equal("脚本或包装器不能作为 Node", KimiCodeQuota.pin(nodePath: wrapper.path, entryPath: package.entry.path,
                                                                    limits: fastLimits).failure, .unsupportedNode)
        reporter.check("被拒绝的包装器从未执行", !FileManager.default.fileExists(atPath: marker.path))
        let text = base.appendingPathComponent("node-text")
        _ = writeScript(text, "not a binary\n")
        reporter.equal("非 Mach-O 文件不能作为 Node", KimiCodeQuota.pin(nodePath: text.path, entryPath: package.entry.path,
                                                                      limits: fastLimits).failure, .unsupportedNode)
        for (version, ok) in [("v22.19.0", true), ("v25.9.0", true), ("v22.18.9", false), ("v20.11.0", false),
                              ("22.19.0", false), ("v22.19", false), ("v22.19.0-nightly", true), ("vX.1.2", false)] {
            reporter.check("Node 版本门槛 \(version) → \(ok ? "接受" : "拒绝")", KimiCodeQuota.nodeVersionSupported(version) == ok)
        }
        reporter.equal("相对路径拒绝", KimiCodeQuota.pin(nodePath: "node", entryPath: package.entry.path).failure, .insecureInputs)
        guard let node = testNode() else {
            return reporter.skip("固定真实 Node 与合成入口", "本机没有可用于测试的 Node")
        }
        let link = base.appendingPathComponent("kimi")
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: package.entry)
        guard case let .success(selection) = KimiCodeQuota.pin(nodePath: node, entryPath: link.path, limits: fastLimits) else {
            return reporter.check("固定 Node 与合成入口", false)
        }
        reporter.equal("入口经符号链接解析为真实路径", selection.entry.path, realURL(package.entry).path)
        reporter.check("Node 记录真实路径", selection.node.path == realURL(URL(fileURLWithPath: node)).path)
        reporter.check("记录 SHA-256 与 inode", selection.entry.sha256.count == 64 && selection.entry.inode > 0)
        reporter.check("未改动时重新校验通过", KimiCodeQuota.verify(selection))
        let forged = KimiCodeSelection(node: KimiPinnedFile(path: wrapper.path, device: selection.node.device,
                                                           inode: selection.node.inode, sha256: selection.node.sha256),
                                       entry: selection.entry)
        reporter.check("已保存的选择若指向脚本也校验失败", !KimiCodeQuota.verify(forged))
        reporter.check("校验脚本选择时同样不执行它", !FileManager.default.fileExists(atPath: marker.path))
        reporter.check("指纹随固定输入稳定", !selection.fingerprint.isEmpty && selection.fingerprint == selection.fingerprint)

        _ = package.setMode(["version": "2.9.0"])
        reporter.equal("CLI 实际版本不是 2.8.1 时拒绝",
                       KimiCodeQuota.pin(nodePath: node, entryPath: package.entry.path, limits: fastLimits).failure, .unsupportedCLI)
        _ = package.setMode([:])

        let original = (try? Data(contentsOf: package.entry)) ?? Data()
        try? (original + Data("\n// changed\n".utf8)).write(to: package.entry)
        reporter.check("入口内容被替换后校验失败", !KimiCodeQuota.verify(selection))
        let staged = package.dist.appendingPathComponent("main.mjs.new")
        try? original.write(to: staged)
        _ = rename(staged.path, package.entry.path)
        reporter.check("同内容新 inode 替换后校验失败", !KimiCodeQuota.verify(selection))

        chmod(package.entry.path, 0o646)
        reporter.equal("其他用户可写的入口拒绝", KimiCodeQuota.pin(nodePath: node, entryPath: package.entry.path, limits: fastLimits).failure,
                       .insecureInputs)
        chmod(package.entry.path, 0o644)
        reporter.check("所有用户隐含所属的 everyone 组不算仅本人可写", !KimiCodeQuota.groupHasNoOtherMembers(12))
        chmod(package.dist.path, 0o777)
        reporter.equal("其他用户可写的上级目录拒绝",
                       KimiCodeQuota.pin(nodePath: node, entryPath: package.entry.path, limits: fastLimits).failure, .insecureInputs)
        chmod(package.dist.path, 0o755)

        guard let otherBase = temporaryDirectory("pin-name"),
              let impostor = makeFakePackage(in: otherBase, name: "kimi-code-lookalike") else { return }
        defer { try? FileManager.default.removeItem(at: otherBase) }
        reporter.equal("包名不是 @moonshot-ai/kimi-code 时拒绝",
                       KimiCodeQuota.pin(nodePath: node, entryPath: impostor.entry.path, limits: fastLimits).failure, .unsupportedCLI)
        let notEntry = package.dist.appendingPathComponent("other.mjs")
        try? Data("export {}\n".utf8).write(to: notEntry)
        reporter.equal("不是 dist/main.mjs 时拒绝",
                       KimiCodeQuota.pin(nodePath: node, entryPath: notEntry.path, limits: fastLimits).failure, .unsupportedCLI)
    }

    // MARK: - End to end with a synthetic CLI

    private static func testKimiEndToEnd(_ reporter: TestReporter) {
        reporter.group("Kimi 合成 CLI 端到端（无远程请求）")
        guard let node = testNode() else { return reporter.skip("Kimi 端到端", "本机没有可用于测试的 Node") }
        guard let base = temporaryDirectory("e2e"), let home = temporaryDirectory("e2e-home"),
              let package = makeFakePackage(in: base),
              case let .success(selection) = KimiCodeQuota.pin(nodePath: node, entryPath: package.entry.path, home: home.path,
                                                              limits: fastLimits) else {
            return reporter.check("准备合成 CLI", false)
        }
        defer { try? FileManager.default.removeItem(at: base); try? FileManager.default.removeItem(at: home) }

        func run(_ mode: [String: Any]) -> (Result<KimiCodeReading, KimiCodeFailure>, FakePackage) {
            _ = package.setMode(mode)
            return (KimiCodeQuota.read(selection: selection, home: home.path, limits: fastLimits), package)
        }
        func allExited(_ package: FakePackage) -> Bool {
            let recorded = package.recordedPids()
            return !recorded.isEmpty && waitUntil(2) { recorded.allSatisfy { !alive($0) } }
        }

        let okBody: [String: Any] = ["code": 0, "msg": "", "request_id": "r",
                                     "data": ["kind": "ok", "quota": ["usages": ["limit5h": ["usedRatio": 0.3],
                                                                                 "monthCode": ["usedRatio": 0.5]],
                                                                      "extraUsage": NSNull()]]]
        var (result, _) = run(["body": okBody])
        if case let .success(reading) = result {
            reporter.equal("合成 CLI 返回两个窗口", reading.windows.map(\.kind), [.fiveHour, .monthCode])
        } else { reporter.check("合成 CLI 读取成功", false, "\(result)") }
        let requests = package.eventLines().filter { $0["url"] != nil }
        reporter.equal("只发送一次请求", requests.count, 1)
        reporter.equal("只请求固定路径", requests.first?["url"] as? String, "/api/v1/oauth/usage")
        reporter.equal("只用 GET", requests.first?["method"] as? String, "GET")
        reporter.equal("携带启动行中的内存令牌", requests.first?["authorization"] as? String,
                       "Bearer SyntheticToken_0123456789-abcdefghijklmnopqrstu")
        reporter.check("没有代理或 Cookie 请求头",
                       !((requests.first?["headers"] as? [String]) ?? []).contains { $0.contains("proxy") || $0 == "cookie" })
        reporter.check("读取结束后合成 CLI 已退出", allExited(package))
        let ports = package.eventLines().compactMap { ($0["port"] as? NSNumber)?.uint16Value }
        reporter.check("读取结束后回环端口已关闭", ports.count == 1 && KimiCodeQuota.portClosed(ports[0]))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? ["?"]
        reporter.check("隔离 HOME 中未留下注册表或令牌文件", leftovers.isEmpty, "\(leftovers)")

        (result, _) = run(["body": ["code": 0, "data": ["kind": "error", "message": "Authorization failed.", "status": 401]]])
        reporter.equal("认证失败映射为需要授权", result.failure, .authorization)
        (result, _) = run(["body": ["code": 0, "data": ["kind": "ok", "quota": ["usages": [String: Any]()]]]])
        reporter.equal("空窗口不可用", result.failure, .noValidWindow)
        (result, _) = run(["redirect": true, "body": okBody])
        reporter.equal("重定向不跟随", result.failure, .httpStatus(302))
        reporter.equal("重定向后仍只有一次请求", package.eventLines().filter { $0["url"] != nil }.count, 1)
        (result, _) = run(["status": 500, "body": okBody])
        reporter.equal("非 200 状态不可用", result.failure, .httpStatus(500))
        (result, _) = run(["bootLine": #"{"origin":"http://localhost:PORT","ws_url":"ws://localhost:PORT/api/v1/ws","token":"TOKEN","kimi_agent_protocol_version":"1.0.0"}"#])
        reporter.equal("非 127.0.0.1 origin 拒绝且不发请求", result.failure, .originRejected)
        reporter.equal("被拒 origin 没有请求", package.eventLines().filter { $0["url"] != nil }.count, 0)
        reporter.check("被拒 origin 后进程已退出", allExited(package))
        (result, _) = run(["protocol": "2.0.0"])
        reporter.equal("协议版本不符拒绝", result.failure, .protocolMismatch)
        (result, _) = run(["bootLine": String(repeating: "x", count: 9000)])
        reporter.equal("超长启动行拒绝", result.failure, .startup)
        let started = ProcessInfo.processInfo.systemUptime
        (result, _) = run(["hang": true, "descendant": true, "ignoreTerm": true])
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        reporter.equal("启动挂起映射为超时", result.failure, .timeout)
        reporter.check("启动挂起总耗时有界", elapsed < 6, "\(elapsed)")
        reporter.check("挂起 CLI 及其忽略 TERM 的子孙进程均已结束", allExited(package))
        (result, _) = run(["body": okBody, "descendant": true])
        reporter.check("带子孙进程的成功读取仍完成清理", (try? result.get()) != nil && allExited(package))
        // TERM-resistant listener: the group is SIGKILLed and the kernel may
        // release the listening socket a moment after the supervisor exits.
        for attempt in 1...3 {
            (result, _) = run(["body": okBody, "ignoreTerm": true])
            let port = package.eventLines().compactMap { ($0["port"] as? NSNumber)?.uint16Value }.first
            reporter.check("忽略 TERM 的监听 CLI 升级清理后读取成功（第 \(attempt) 次）", (try? result.get()) != nil, "\(result)")
            reporter.check("忽略 TERM 的监听 CLI 端口最终关闭且进程已退（第 \(attempt) 次）",
                           port.map(KimiCodeQuota.portClosed) == true && allExited(package))
        }
    }

    /// The port-closure wait is bounded and monotonic, and still fails closed
    /// for a listener that really stays open.
    static func testKimiPortClosureWait(_ reporter: TestReporter) {
        reporter.group("Kimi 端口关闭的有界等待")
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard bound == 0, listen(fd, 4) == 0 else { close(fd); return reporter.check("创建回环监听", false) }
        let port = UInt16(bigEndian: address.sin_port)
        let started = ProcessInfo.processInfo.systemUptime
        let stillOpen = KimiCodeQuota.waitForPortClosure(port, timeout: 0.3)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        reporter.check("真实持续监听在等待上限后仍判为未关闭", !stillOpen)
        reporter.check("等待有上限", elapsed >= 0.28 && elapsed < 1.5, "\(elapsed)")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { close(fd) }
        reporter.check("短暂延迟后关闭的端口在上限内判为已关闭", KimiCodeQuota.waitForPortClosure(port, timeout: 1.5))
    }

    // MARK: - DSH wallet

    private static func testDSHDecimals(_ reporter: TestReporter) {
        reporter.group("DSH 钱包十进制字符串")
        let accepted: [(String, Decimal)] = [("12.34", Decimal(string: "12.34")!), ("0E-16", 0), ("-1.5", Decimal(string: "-1.5")!),
                                             (".5", Decimal(string: "0.5")!), ("5.", 5), ("1e+3", 1000), ("2E2", 200), ("0", 0)]
        for (text, value) in accepted {
            reporter.equal("接受 \(text)", DSHWalletQuota.parseDecimal(text), value)
        }
        for text in ["", "NaN", "Infinity", "-Infinity", "1e999", "1e-41", "1,000", " 1", "1 ", "0x10", "+1", "--1", "1e", ".",
                     "١٢", String(repeating: "9", count: 65), "1.2.3"] {
            reporter.check("拒绝 \(text.isEmpty ? "空字符串" : text)", DSHWalletQuota.parseDecimal(text) == nil)
        }
    }

    private static func receipt(_ fields: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: fields)) ?? Data()
    }

    private static func baseReceipt(observedAt: Date) -> [String: Any] {
        ["version": 1, "source": "deepseek-harness-extension", "observedAt": Int64(observedAt.timeIntervalSince1970 * 1000),
         "status": "ready", "recharge": [["currency": "CNY", "balance": "12.34"], ["currency": "USD", "balance": "0E-16"]],
         "bonus": [["currency": "CNY", "balance": "1.00"]]]
    }

    private static func testDSHReceipts(_ reporter: TestReporter) {
        reporter.group("DSH 本地凭条校验与 15 分钟历史窗口")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fresh = now.addingTimeInterval(-60)
        if let value = DSHWalletQuota.parse(receipt(baseReceipt(observedAt: fresh)), now: now) {
            reporter.equal("充值钱包按币种分开", value.recharge.map(\.currency), [.CNY, .USD])
            reporter.equal("赠送钱包单独保留", value.bonus.map(\.currency), [.CNY])
            reporter.equal("同币种充值与赠送不相加", value.recharge.first?.balance, Decimal(string: "12.34"))
            reporter.equal("0E-16 是真实零而不是缺失", value.recharge.last?.balance, 0)
            reporter.check("观测时间保留到毫秒", abs(value.observedAt.timeIntervalSince(fresh)) < 0.001)
        } else { reporter.check("有效凭条可以解析", false) }

        func parsed(_ change: (inout [String: Any]) -> Void) -> DSHWalletReceipt? {
            var fields = baseReceipt(observedAt: fresh)
            change(&fields)
            return DSHWalletQuota.parse(receipt(fields), now: now)
        }
        let edge = Int64(now.timeIntervalSince1970 * 1000) - 15 * 60 * 1000
        reporter.check("恰好 15 分钟前视为过期", parsed { $0["observedAt"] = edge } == nil)
        reporter.check("15 分钟内最后一毫秒仍显示", parsed { $0["observedAt"] = edge + 1 } != nil)
        reporter.check("当前时刻可以显示", parsed { $0["observedAt"] = Int64(now.timeIntervalSince1970 * 1000) } != nil)
        reporter.check("未来 1 毫秒拒绝（无容差）", parsed { $0["observedAt"] = Int64(now.timeIntervalSince1970 * 1000) + 1 } == nil)
        reporter.check("溢出时间拒绝", parsed { $0["observedAt"] = 1e30 } == nil)
        reporter.check("超出安全整数拒绝", parsed { $0["observedAt"] = Int64(1) << 60 } == nil)
        reporter.check("小数时间拒绝", parsed { $0["observedAt"] = 1_799_999_990_000.5 } == nil)
        reporter.check("字符串时间拒绝", parsed { $0["observedAt"] = "1799999990000" } == nil)
        reporter.check("负数时间拒绝", parsed { $0["observedAt"] = -1 } == nil)
        reporter.check("布尔时间拒绝", parsed { $0["observedAt"] = true } == nil)

        if let signedOut = parsed({ $0["status"] = "signed-out"; $0["recharge"] = []; $0["bonus"] = [] }) {
            reporter.check("已登出状态不带任何金额", signedOut.status == .signedOut && signedOut.recharge.isEmpty && signedOut.bonus.isEmpty)
        } else { reporter.check("已登出状态可以解析", false) }
        if let failed = parsed({ $0["status"] = "failed"; $0.removeValue(forKey: "recharge"); $0.removeValue(forKey: "bonus") }) {
            reporter.check("失败状态不带任何金额", failed.status == .failed && failed.recharge.isEmpty && failed.bonus.isEmpty)
        } else { reporter.check("失败状态可以解析", false) }
        reporter.check("已登出却带金额时拒绝", parsed { $0["status"] = "signed-out" } == nil)
        reporter.check("失败却带金额时拒绝", parsed { $0["status"] = "failed" } == nil)
        reporter.check("未知状态拒绝", parsed { $0["status"] = "stale" } == nil)
        reporter.check("未知字段拒绝", parsed { $0["account"] = "someone@example.invalid" } == nil)
        reporter.check("错误来源拒绝", parsed { $0["source"] = "other" } == nil)
        reporter.check("版本 2 拒绝", parsed { $0["version"] = 2 } == nil)
        reporter.check("不支持的币种拒绝", parsed { $0["recharge"] = [["currency": "EUR", "balance": "1"]] } == nil)
        reporter.check("同一列表重复币种拒绝而不是相加",
                       parsed { $0["recharge"] = [["currency": "CNY", "balance": "1"], ["currency": "CNY", "balance": "2"]] } == nil)
        reporter.check("钱包多余字段拒绝",
                       parsed { $0["recharge"] = [["currency": "CNY", "balance": "1", "total": "9"]] } == nil)
        reporter.check("数字类型余额拒绝", parsed { $0["recharge"] = [["currency": "CNY", "balance": 1]] } == nil)
        reporter.check("非有限余额拒绝", parsed { $0["recharge"] = [["currency": "CNY", "balance": "Infinity"]] } == nil)
        if let empty = parsed({ $0["recharge"] = []; $0["bonus"] = [] }) {
            reporter.check("空钱包数组是有效的就绪状态", empty.status == .ready && empty.recharge.isEmpty)
        } else { reporter.check("空钱包数组可以解析", false) }
        reporter.check("超过 8 个钱包拒绝", parsed { fields in
            fields["bonus"] = (0..<9).map { _ in ["currency": "USD", "balance": "1"] }
        } == nil)
    }

    private static func testDSHFiles(_ reporter: TestReporter) {
        reporter.group("DSH 凭条文件安全读取")
        guard let base = temporaryDirectory("dsh") else { return reporter.check("创建凭条测试目录", false) }
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("DSHWallet", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("receipt.json")
        let now = Date()
        func write(_ data: Data, mode: mode_t = 0o600) {
            try? FileManager.default.removeItem(at: file)
            FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: Int(mode)])
        }
        reporter.check("没有凭条时返回空", DSHWalletQuota.read(directory: folder, now: now) == nil)
        write(receipt(baseReceipt(observedAt: now.addingTimeInterval(-5))))
        reporter.check("私有凭条可以读取", DSHWalletQuota.read(directory: folder, now: now) != nil)
        reporter.equal("安全文件在期限后只报告过期，不公开内容",
                       DSHWalletQuota.readResult(directory: folder, now: now.addingTimeInterval(15 * 60)), .expired)
        reporter.check("同一文件 15 分钟后不再显示（不删除扩展文件）",
                       DSHWalletQuota.read(directory: folder, now: now.addingTimeInterval(15 * 60)) == nil
                        && FileManager.default.fileExists(atPath: file.path))
        reporter.check("时钟回拨使观测时间位于未来时不显示",
                       DSHWalletQuota.read(directory: folder, now: now.addingTimeInterval(-60)) == nil)
        write(receipt(baseReceipt(observedAt: now.addingTimeInterval(-5))), mode: 0o644)
        reporter.equal("不安全的旧文件不是可报告的过期快照",
                       DSHWalletQuota.readResult(directory: folder, now: now.addingTimeInterval(15 * 60)), .unavailable)
        reporter.check("其他用户可读的凭条拒绝", DSHWalletQuota.read(directory: folder, now: now) == nil)
        write(Data(repeating: 0x20, count: 9000) + receipt(baseReceipt(observedAt: now.addingTimeInterval(-5))))
        reporter.check("超过 8 KB 的凭条拒绝", DSHWalletQuota.read(directory: folder, now: now) == nil)
        let real = base.appendingPathComponent("elsewhere.json")
        FileManager.default.createFile(atPath: real.path, contents: receipt(baseReceipt(observedAt: now.addingTimeInterval(-5))),
                                       attributes: [.posixPermissions: 0o600])
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.createSymbolicLink(at: file, withDestinationURL: real)
        reporter.check("符号链接凭条拒绝", DSHWalletQuota.read(directory: folder, now: now) == nil)
        try? FileManager.default.removeItem(at: file)
        _ = link(real.path, file.path)
        reporter.check("硬链接凭条拒绝", DSHWalletQuota.read(directory: folder, now: now) == nil)
        try? FileManager.default.removeItem(at: file)
        write(receipt(baseReceipt(observedAt: now.addingTimeInterval(-5))))
        chmod(folder.path, 0o755)
        reporter.check("非私有目录拒绝", DSHWalletQuota.read(directory: folder, now: now) == nil)
        chmod(folder.path, 0o700)
        let linkedFolder = base.appendingPathComponent("LinkedWallet")
        try? FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: folder)
        reporter.check("符号链接目录拒绝", DSHWalletQuota.read(directory: linkedFolder, now: now) == nil)
    }
}

extension KimiDSHSelfTests {
    /// The bundled extension (or, in a development build, the source tree)
    /// writes a receipt with its real publication code; the Swift reader must
    /// accept exactly that file.
    static func testDSHExtensionCompatibility(_ reporter: TestReporter) {
        reporter.group("DSH 扩展写出的凭条与 TokenViewer 读取器一致")
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("Extensions/DeepSeekHarnessQuota/receipt.js")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Extensions/DeepSeekHarnessQuota/receipt.js")
        guard let module = [bundled, source].compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return reporter.skip("扩展凭条互通", "未找到扩展源文件")
        }
        guard let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return reporter.skip("扩展凭条互通", "本机没有可用于测试的 Node")
        }
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tv-kd-compat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        guard mkdir(base.path, 0o700) == 0, let real = realpath(base.path, nil) else { return reporter.check("创建互通目录", false) }
        let directory = String(cString: real) + "/AIQuotaBar/DSHWallet"
        free(real)
        let script = """
        const { createReceiptStore, projectReceipt, statusReceipt } = await import(process.argv[1]);
        const store = createReceiptStore({ directory: process.argv[2] });
        const balance = { status: 'ready', value: [{ currency: 'CNY', balance: '12.34' }, { currency: 'USD', balance: '0E-16' }],
                          bonusWallets: [{ currency: 'CNY', balance: '1.00' }] };
        const receipt = process.argv[3] === 'ready' ? projectReceipt(balance, Date.now()) : statusReceipt('signed-out', Date.now());
        process.exit(store.publish(receipt) ? 0 : 1);
        """
        func publish(_ kind: String) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: node)
            process.arguments = ["--input-type=module", "-e", script, module.absoluteString, directory, kind]
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        reporter.check("扩展发布就绪凭条", publish("ready"))
        let value = DSHWalletQuota.read(directory: URL(fileURLWithPath: directory))
        reporter.equal("Swift 读取扩展写出的状态", value?.status, .ready)
        reporter.equal("充值钱包币种与顺序一致", value?.recharge.map(\.currency), [.CNY, .USD])
        reporter.equal("充值金额精确", value?.recharge.first?.balance, Decimal(string: "12.34"))
        reporter.equal("赠送钱包单独读取", value?.bonus.map(\.balance), [Decimal(string: "1.00")!])
        reporter.check("扩展创建的目录为 0700", (try? FileManager.default.attributesOfItem(atPath: directory)[.posixPermissions] as? Int) == 0o700)
        reporter.check("扩展发布登出凭条", publish("signed-out"))
        let signedOut = DSHWalletQuota.read(directory: URL(fileURLWithPath: directory))
        reporter.check("登出凭条替换旧金额", signedOut?.status == .signedOut && signedOut?.recharge.isEmpty == true)
    }
}

extension KimiDSHSelfTests {
    /// Cards, rail, popovers and the settings page with synthetic data only.
    @MainActor static func testPresentation(_ reporter: TestReporter) {
        reporter.group("Kimi Code / DSH 界面集成")
        let reading = KimiCodeReading(windows: [
            KimiCodeWindow(kind: .fiveHour, usedRatio: 0.3, resetAt: nil),
            KimiCodeWindow(kind: .monthCode, usedRatio: 1.4, resetAt: Date(timeIntervalSince1970: 1_893_456_000))
        ], observedAt: Date())
        let card = KimiCodeQuota.card(reading: reading, failure: nil)
        reporter.equal("Kimi 卡片窗口标题", card?.progress.map(\.label), ["5 小时", "本月 Code"])
        reporter.equal("Kimi 卡片为剩余百分比，超额为 0", card?.progress.map(\.percent), [70, 0])
        reporter.equal("Kimi 卡片标注官方 CLI 来源", card?.quotaSourceLabel, KimiCodeQuota.sourceLabel)
        reporter.check("Kimi 卡片保留重置时间", card?.progress.last?.detail?.hasPrefix("重置 ") == true)
        let failed = KimiCodeQuota.card(reading: nil, failure: .timeout)
        reporter.check("Kimi 失败卡片没有进度，不显示 0%", failed?.progress.isEmpty == true && failed?.headline == KimiCodeFailure.timeout.summary)
        reporter.check("未连接时没有 Kimi 卡片", KimiCodeQuota.card(reading: nil, failure: nil) == nil &&
                       KimiCodeQuota.card(reading: nil, failure: .notConfigured) == nil)

        let receipt = DSHWalletReceipt(status: .ready, observedAt: Date(), recharge: [
            DSHWalletBucket(currency: .CNY, balance: Decimal(string: "1234567.891")!), DSHWalletBucket(currency: .USD, balance: 0)
        ], bonus: [DSHWalletBucket(currency: .CNY, balance: Decimal(string: "0.000000000001")!)])
        let wallet = DSHWalletQuota.card(receipt)
        reporter.equal("钱包精确金额，不四舍五入", DSHWalletQuota.walletLines(wallet),
                       ["充值 ¥1,234,567.891", "充值 US$0", "赠送 ¥0.000000000001"])
        reporter.check("钱包没有百分比或分母", wallet.progress.isEmpty && wallet.remainingUSD == nil)
        reporter.check("钱包始终标为历史值", wallet.note == "历史值，非实时" && wallet.headline.hasPrefix("历史值 · "))
        reporter.equal("赠送金额单独成行", DSHWalletQuota.bonusValue(wallet), "赠送 ¥0.000000000001")
        reporter.check("只有充值时没有赠送行", DSHWalletQuota.bonusValue(DSHWalletQuota.card(DSHWalletReceipt(
            status: .ready, observedAt: Date(), recharge: [DSHWalletBucket(currency: .CNY, balance: 1)], bonus: []))) == nil)
        reporter.equal("紧凑值只列充值钱包", DSHWalletQuota.compactValue(wallet), "¥1,234,567.891 · US$0")
        let signedOut = DSHWalletQuota.card(DSHWalletReceipt(status: .signedOut, observedAt: Date(), recharge: [], bonus: []))
        reporter.check("登出凭条没有金额", DSHWalletQuota.walletLines(signedOut).isEmpty && DSHWalletQuota.compactValue(signedOut) == "未登录")

        let snapshot = Snapshot(updatedAt: Date(), cards: [card!, wallet])
        reporter.equal("浮条读取 Kimi Code 全部窗口", QuotaRailProvider.kimiCode.metrics(in: snapshot).map(\.label), ["5 小时", "本月 Code"])
        reporter.equal("浮条按选中周期显示 Kimi", QuotaRailProvider.kimiCode.preferredMetric(in: snapshot, label: "本月 Code")?.label, "本月 Code")
        reporter.equal("浮条未选择时默认第一个窗口", QuotaRailProvider.kimiCode.preferredMetric(in: snapshot, label: nil)?.label, "5 小时")
        reporter.equal("Kimi Code 浮条名称不是 Kimi Work", QuotaRailProvider.kimiCode.name, "Kimi Code")
        let domain = "com.local.aiquotabar.selftest.kimidsh.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: domain) {
            let rail = QuotaRail(defaults: defaults, close: {})
            rail.update(claude: nil, codex: nil, appearance: .light, snapshot: snapshot)
            reporter.equal("读到 Kimi Code 后自动加入浮条，钱包不进入浮条", rail.activeProviders, [.kimiCode])
            rail.update(claude: nil, codex: nil, appearance: .light,
                        snapshot: Snapshot(updatedAt: Date(), cards: [failed!, wallet]))
            reporter.check("Kimi 不可用时不占浮条位置", !rail.activeProviders.contains(.kimiCode))
            reporter.equal("弹层两种排序都正确显示 Kimi Code 与钱包", QuotaPopover.kimiDSHSurfaceSelfTest(defaults: defaults), [])
            defaults.removePersistentDomain(forName: domain)
        }

        let settings = QuotaSettingsWindow()
        var calls: [String] = []
        let pane = KimiDSHSourcePane(host: settings, connectKimi: { calls.append("find") },
                                     kimiHelp: { calls.append("kimi-help") },
                                     readKimi: { calls.append("read") },
                                     disconnectKimi: { calls.append("disconnect") }, setDSH: { calls.append("dsh-\($0)") },
                                     dshEnabled: false, showDSHGuide: { calls.append("guide") })
        settings.selectTab(KimiDSHSourcePane.tabTitle)
        reporter.equal("设置中有 Kimi Code / DSH 页", settings.selectedTab, KimiDSHSourcePane.tabTitle)
        reporter.check("未连接时只能连接", pane.connect?.isEnabled == true && pane.read?.isEnabled == false &&
                       pane.disconnect?.isEnabled == false && pane.connect?.title == L("setup.findCLI"))
        reporter.check("没有符合条件的桌面版时，预览开关关闭且停用",
                       pane.dshToggle?.state == .off && pane.dshToggle?.isEnabled == false &&
                       pane.dshToggle?.title == L("setup.preview"))
        pane.connect?.performClick(nil)
        pane.dshToggle?.performClick(nil)
        reporter.equal("查找按钮可用，停用的 DSH 开关不触发操作", calls, ["find"])
        pane.wallet?.performClick(nil)
        reporter.equal("找 CLI 与钱包引导是独立动作", calls, ["find", "guide"])
        reporter.check("硬门未通过时旧偏好不启用通用读取器", !DSHWalletQuota.desktopGateVerified &&
                       !DSHWalletQuota.readerEnabled(preference: true) && DSHWalletQuota.readerEnabled(preference: true, gate: true) &&
                       !DSHWalletQuota.readerEnabled(preference: false, gate: true))
        var forcedOn = pane.state
        forcedOn.dshEnabled = true
        pane.update(forcedOn)
        reporter.check("即使偏好为真，不符合宿主门时仍关闭", pane.dshToggle?.state == .off)
        forcedOn.dshPreviewAvailable = true
        forcedOn.dshEnabled = false
        pane.update(forcedOn)
        reporter.check("符合宿主门仍默认关闭，用户可明确选择预览",
                       pane.dshToggle?.state == .off && pane.dshToggle?.isEnabled == true)
        var connected = KimiDSHSourcePane.State()
        connected.kimiConnected = true
        connected.kimiStatus = "已连接 · 读取于 12:00 · 5 小时 70%"
        connected.kimiPaths = "Node：/opt/homebrew/bin/node\n入口：/x/dist/main.mjs"
        pane.update(connected)
        reporter.check("已连接时可读取、断开和重新选择", pane.read?.isEnabled == true && pane.disconnect?.isEnabled == true &&
                       pane.connect?.title == L("setup.findAgain"))
        connected.kimiBusy = true
        pane.update(connected)
        reporter.check("读取或校验中不能重复操作，但可以断开", pane.read?.isEnabled == false && pane.connect?.isEnabled == false &&
                       pane.disconnect?.isEnabled == true)
        if let content = settings.window?.contentView {
            content.layoutSubtreeIfNeeded()
            func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
            let controls = descendants(content).compactMap { $0 as? NSButton }.filter { !$0.isHidden && $0.window != nil }
            reporter.check("Kimi Code / DSH 页控件均位于窗口内", controls.count >= 6 && controls.allSatisfy {
                let box = content.convert($0.bounds, from: $0)
                return box.width > 0 && box.height > 0 && content.bounds.contains(box)
            })
        } else {
            reporter.check("设置窗口存在内容视图", false)
        }
    }
}

extension KimiDSHSelfTests {
    @MainActor static func testDSHManualPreview(_ reporter: TestReporter) {
        reporter.group("DSH 已支持宿主的手动收据预览")
        let host = DSHWalletQuota.PreviewHost(path: "/Applications/DeepSeek Harness.app",
                                              bundleID: "com.deepseek.dsh", version: "0.2.2-rc.5",
                                              build: "0.2.2-rc.5", signatureVerified: true)
        let other = DSHWalletQuota.PreviewHost(path: host.path, bundleID: host.bundleID, version: "0.2.2",
                                               build: host.build, signatureVerified: true)
        let moved = DSHWalletQuota.PreviewHost(path: "/tmp/DeepSeek Harness.app", bundleID: host.bundleID, version: host.version,
                                               build: host.build, signatureVerified: true)
        let wrongID = DSHWalletQuota.PreviewHost(path: host.path, bundleID: "local.fake.dsh", version: host.version,
                                                 build: host.build, signatureVerified: true)
        let wrongBuild = DSHWalletQuota.PreviewHost(path: host.path, bundleID: host.bundleID, version: host.version,
                                                    build: "0.2.2-rc.4", signatureVerified: true)
        let wrongSignature = DSHWalletQuota.PreviewHost(path: host.path, bundleID: host.bundleID, version: host.version,
                                                        build: host.build, signatureVerified: false)
        let domain = "local.tokenviewer.dsh-preview-tests." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: domain) else { return reporter.check("创建隔离偏好", false) }
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: DSHWalletQuota.enabledKey)
        let previewOptedIn = defaults.bool(forKey: DSHWalletQuota.previewEnabledKey)
        var loads = 0
        func readMissing() -> DSHWalletQuota.ReceiptResult { loads += 1; return .unavailable }
        reporter.equal("即使旧读取偏好打开，新的预览仍为关闭",
                       DSHWalletQuota.previewState(preference: previewOptedIn, host: host, load: readMissing), .off)
        for unsupported in [nil, other, moved, wrongID, wrongBuild, wrongSignature] {
            reporter.equal("版本、路径、标识、build 或签名不符时拒绝读取",
                           DSHWalletQuota.previewState(preference: true, host: unsupported, load: readMissing), .unsupported)
        }
        reporter.equal("未启用或宿主不符时不访问私有文件", loads, 0)
        reporter.equal("明确启用后可以读取，但缺失不代表登出",
                       DSHWalletQuota.previewState(preference: true, host: host, load: readMissing), .unavailable)
        reporter.equal("只调用单一凭条读取器", loads, 1)
        var cache = DSHWalletQuota.PreviewVerificationCache<Int>()
        var checks = 0
        func verify(_ stamp: Int?, _ now: TimeInterval, _ result: DSHWalletQuota.PreviewHost?) -> DSHWalletQuota.PreviewHost? {
            cache.resolve(stamp: stamp, now: now) { checks += 1; return result }
        }
        reporter.equal("首次核验接受符合条件的已签名宿主", verify(1, 100, host), host)
        reporter.equal("同一身份的紧邻重绘复用核验", verify(1, 101, nil), host)
        reporter.equal("宿主变化使旧许可即刻失效", verify(2, 102, nil), nil)
        reporter.equal("同一不合格宿主的重绘复用拒绝", verify(2, 103, host), nil)
        reporter.equal("无法读取身份时不沿用许可", verify(nil, 104, host), nil)
        reporter.equal("缓存失效后重新核验", verify(1, 105, host), host)
        reporter.equal("即使身份标记没变，也在限定时间后停止复用", verify(1, 166, nil), nil)
        reporter.equal("短期重绘及缺失包标记不调用签名验证", checks, 4)
        reporter.check("通用桌面验收门仍关闭", !DSHWalletQuota.desktopGateVerified)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func sample(_ ageMillis: Int64, _ status: String = "ready") -> DSHWalletQuota.ReceiptResult {
            var fields = baseReceipt(observedAt: now)
            fields["observedAt"] = Int64(now.timeIntervalSince1970 * 1000) - ageMillis
            fields["status"] = status
            if status != "ready" { fields["recharge"] = []; fields["bonus"] = [] }
            return DSHWalletQuota.parseResult(receipt(fields), now: now)
        }
        reporter.equal("15 分钟边界区分过期且无金额", sample(900_000), .expired)
        reporter.equal("未来时间不冒充过期或登录状态", sample(-1), .unavailable)
        for expected in [DSHWalletReceipt.Status.signedOut, .failed, .ready] {
            if case let .snapshot(observation) = sample(899_999, expected.rawValue) {
                reporter.equal("保留明示状态 \(expected.rawValue)", observation.status, expected)
            } else { reporter.check("下界后一毫秒可验证", false) }
        }
    }

    @MainActor static func testKimiFirstReadConsent(_ reporter: TestReporter) {
        reporter.group("Kimi 已同意的绑定与重启边界")
        let name = "local.tokenviewer.kimi-consent-test." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: name), let restart = UserDefaults(suiteName: name)
        else { return reporter.check("创建隔离偏好用于重启模型", false) }
        defer { defaults.removePersistentDomain(forName: name) }
        func selection(_ root: String) -> KimiCodeSelection {
            KimiCodeSelection(node: .init(path: root + "/node", device: 1, inode: 1, sha256: "node"),
                              entry: .init(path: root + "/main.mjs", device: 1, inode: 2, sha256: "entry"))
        }
        let original = selection("/prior"), staged = selection("/staged"), auto = selection("/auto")
        var consent = KimiFirstReadConsent()
        func saveStaged() { KimiCodeQuota.saveSelection(staged, to: defaults) }
        consent.stage()
        reporter.check("未同意的手动固定不能后台读，也不在全新启动恢复", consent.awaiting &&
                       !consent.authorizeRead(.dashboard(urgent: false), persist: saveStaged) &&
                       KimiCodeQuota.loadSelection(from: restart) == nil)
        KimiCodeQuota.saveSelection(original, to: defaults)
        consent.stage()
        let cadence = KimiReadTrigger.dashboard(urgent: true)
        reporter.check("改刷新频率的通用手动刷新仅改变紧急程度，不批准 Kimi 首读",
                       cadence.urgent && !consent.authorizeRead(cadence, persist: saveStaged))
        let queued = KimiReadTrigger.dashboard(urgent: true)
        reporter.check("队列重放的通用手动刷新仍不提交 Kimi 绑定",
                       !consent.authorizeRead(queued, persist: saveStaged) && consent.awaiting)
        reporter.equal("未同意的手动替换在重启后不会取代旧绑定", KimiCodeQuota.loadSelection(from: restart), original)
        reporter.check("命名的 Kimi 读取动作才允许保存手动新绑定", consent.authorizeRead(.kimiReadButton, persist: saveStaged))
        reporter.equal("重启只能恢复已明确同意的手动绑定", KimiCodeQuota.loadSelection(from: restart), staged)
        consent.stage()
        reporter.check("明确确认的预选可批准首次读", consent.authorizeRead(.confirmedSelection) {
            KimiCodeQuota.saveSelection(auto, to: defaults)
        })
        reporter.check("连接并读取的同意可立即保存已校验绑定", !consent.awaiting &&
                       KimiCodeQuota.loadSelection(from: restart) == auto)
    }

    @MainActor static func testSetupConnectionPaths(_ reporter: TestReporter) {
        reporter.group("固定安装探测与 DSH 静态扩展副本")
        let entry = "/lib/node_modules/@moonshot-ai/kimi-code/dist/main.mjs"
        let brew = "/opt/homebrew", local = "/usr/local"
        var asked: [String] = []
        let paths = [brew + entry: brew + entry,
                     brew + "/bin/node": brew + "/Cellar/node/24.2.0/bin/node",
                     local + entry: local + entry,
                     local + "/bin/node": local + "/bin/node"]
        let selected = KimiFixedInstall.resolve { path in asked.append(path); return paths[path] }
        reporter.equal("只探固定同前缀的一对文件，Homebrew 可解析到自己的 Cellar", asked, [brew + entry, brew + "/bin/node"])
        reporter.equal("固定安装封装给原校验器的绝对路径", try? selected.get(),
                       KimiFixedInstall.Pair(node: brew + "/Cellar/node/24.2.0/bin/node", entry: brew + entry))
        let cross = KimiFixedInstall.resolve { path in
            [brew + entry: brew + entry, brew + "/bin/node": local + "/bin/node"][path]
        }
        reporter.equal("拒绝跨前缀 Node，不执行或把两份安装拼起来", cross, .failure(.insecureInputs))
        let redirected = KimiFixedInstall.resolve { path in
            path == local + entry ? "/tmp/other/dist/main.mjs" : nil
        }
        reporter.equal("拒绝重定向入口、不接受独立安装器二进制", redirected, .failure(.insecureInputs))
        reporter.equal("不存在的布局不查 PATH 或其他目录", KimiFixedInstall.resolve { _ in nil }, .failure(.notConfigured))

        guard let root = temporaryDirectory("dsh-setup-copy") else {
            return reporter.check("可创建合成发布目录", false)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("bundle", isDirectory: true)
        let destination = root.appendingPathComponent("private-copies", isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: source, withIntermediateDirectories: false)
            for name in DSHSetupPackage.names {
                let text = name == "package.json" ? #"{"name":"tokenviewer-dsh-wallet","version":"0.1.0"}"# : "fixture-" + name
                try Data(text.utf8).write(to: source.appendingPathComponent(name))
            }
            let first = try DSHSetupPackage.prepare(from: source, in: destination)
            reporter.equal("相同内容稳定复用，既不引用 .app 也不覆盖旧版本",
                           try DSHSetupPackage.prepare(from: source, in: destination), first)
            let copiedNames = Set(try fm.contentsOfDirectory(atPath: first.path))
            reporter.check("只复制随附白名单，目标不是原安装包", first.deletingLastPathComponent().path ==
                           destination.resolvingSymlinksInPath().path && copiedNames == Set(DSHSetupPackage.names))
            let changed = source.appendingPathComponent("index.js")
            try Data("changed fixture".utf8).write(to: changed)
            let second = try DSHSetupPackage.prepare(from: source, in: destination)
            reporter.check("变更创建新路径并保留旧依赖", second != first && fm.fileExists(atPath: first.path))
            let command = DSHSetupPackage.desktopCommand(runtime: "/Applications/DSH test's.app/Contents/Resources/runtime/cli/bin/dsh",
                                                           action: .add(second.path))
            reporter.check("备用命令使用 desktop 和桌面自带 dsh，并安全引用绝对路径", command.contains("plugin --profile desktop add") &&
                           command.contains("'\\''") && command.contains(second.path))
            let tampered = second.appendingPathComponent("index.js")
            try Data("tampered fixture".utf8).write(to: tampered)
            reporter.check("已存在的同内容路径若被修改则失败关闭", (try? DSHSetupPackage.prepare(from: source, in: destination)) == nil)
            try fm.removeItem(at: changed)
            try fm.createSymbolicLink(at: changed, withDestinationURL: tampered)
            reporter.check("扩展资源符号链接不随复制", (try? DSHSetupPackage.prepare(from: source, in: destination)) == nil)
            reporter.equal("自动候选若重解析会先拒绝，尚未运行版本检查",
                           KimiCodeQuota.pin(nodePath: tampered.path, entryPath: changed.path, requireCanonicalPaths: true),
                           .failure(.insecureInputs))
        } catch {
            reporter.check("合成扩展副本处理不抛出意外错误", false)
        }
    }

    /// A delayed synthetic pin must not connect after Disconnect.
    @MainActor static func testKimiConnectionFlow(_ reporter: TestReporter) {
        reporter.group("Kimi 连接票据与迟到回调")
        let dummy = KimiPinnedFile(path: "/synthetic", device: 1, inode: 1, sha256: String(repeating: "0", count: 64))
        let selection = KimiCodeSelection(node: dummy, entry: dummy)
        final class Probe: @unchecked Sendable {
            let lock = NSLock()
            var started = false
            var sawCancel = false
            var finished = false
        }
        func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        func delayedPin(_ probe: Probe) -> KimiConnectionFlow.Pin {
            { _, _, cancelled in
                probe.lock.lock(); probe.started = true; probe.lock.unlock()
                let end = ProcessInfo.processInfo.systemUptime + 0.3
                while ProcessInfo.processInfo.systemUptime < end {
                    if cancelled() { probe.lock.lock(); probe.sawCancel = true; probe.lock.unlock() }
                    usleep(10_000)
                }
                probe.lock.lock(); probe.finished = true; probe.lock.unlock()
                return .success(selection)
            }
        }

        func delayedFlow(_ probe: Probe) -> KimiConnectionFlow {
            KimiConnectionFlow(fixedPin: delayedPin(probe), discover: { .success(.init(node: "/n", entry: "/e")) })
        }
        func shownBy(_ flow: KimiConnectionFlow) -> KimiConnectionFlow.Preselection? {
            var shown: KimiConnectionFlow.Preselection?
            _ = flow.preselectFixed(ticket: flow.begin()) { shown = try? $0.get() }
            pump(0.2)
            return shown
        }
        let control = Probe()
        let normal = delayedFlow(control)
        var delivered: [Result<KimiCodeSelection, KimiCodeFailure>] = []
        guard let normalShown = shownBy(normal) else { return reporter.check("正常路径预选返回", false) }
        reporter.check("当前票据可以开始固定", normal.pinPreselected(normalShown) { delivered.append($0) })
        reporter.check("固定期间处于连接中", normal.connecting)
        pump(0.8)
        reporter.check("未断开时结果送达", delivered.count == 1 && (try? delivered.first?.get()) == selection && !normal.connecting)

        let probe = Probe()
        let flow = delayedFlow(probe)
        var late: [Result<KimiCodeSelection, KimiCodeFailure>] = []
        guard let oldShown = shownBy(flow) else { return reporter.check("取消路径预选返回", false) }
        flow.pinPreselected(oldShown) { late.append($0) }
        for _ in 0..<20 {
            probe.lock.lock(); let started = probe.started; probe.lock.unlock()
            if started { break }
            pump(0.01)
        }
        flow.invalidate()
        reporter.check("断开后立即不再处于连接中", !flow.connecting)
        reporter.check("取消尚未清理时不能启动另一固定任务", flow.hasPinInFlight &&
                       !flow.preselectFixed(ticket: flow.begin()) { _ in })
        pump(0.8)
        probe.lock.lock(); let cancelledSeen = probe.sawCancel; let finished = probe.finished; probe.lock.unlock()
        reporter.check("断开取消了进行中的固定", cancelledSeen && finished)
        reporter.check("断开后迟到的固定结果被丢弃，不写偏好也不发起读取", late.isEmpty)
        reporter.check("确认旧任务退出后可再次配对", !flow.hasPinInFlight)
        reporter.check("断开前取得的票据不能再开始固定", !flow.pinPreselected(oldShown) { late.append($0) })

        final class Calls: @unchecked Sendable {
            private let lock = NSLock()
            private var discovered = 0
            private var pinned: [KimiFixedInstall.Pair] = []
            func find() -> KimiFixedInstall.Pair {
                lock.lock(); defer { lock.unlock() }
                discovered += 1
                let root = discovered == 1 ? "/paired" : "/changed"
                return .init(node: root + "/node", entry: root + "/dist/main.mjs")
            }
            func record(_ pair: KimiFixedInstall.Pair) { lock.lock(); defer { lock.unlock() }; pinned.append(pair) }
            var snapshot: (Int, [KimiFixedInstall.Pair]) {
                lock.lock(); defer { lock.unlock() }; return (discovered, pinned)
            }
        }
        let calls = Calls()
        let fixed = KimiConnectionFlow(fixedPin: { node, entry, _ in
                calls.record(.init(node: node, entry: entry))
                return node == "/paired/node" && entry == "/paired/dist/main.mjs" ? .success(selection) : .failure(.insecureInputs)
            }, discover: { .success(calls.find()) })
        var staged: KimiConnectionFlow.Preselection?
        reporter.check("先申请无执行预选", fixed.preselectFixed(ticket: fixed.begin()) { staged = try? $0.get() })
        pump(0.2)
        reporter.check("预选到确认前不得执行也不得重复发现", calls.snapshot.0 == 1 && calls.snapshot.1.isEmpty &&
                       !fixed.preselectFixed(ticket: fixed.begin()) { _ in })
        var auto: Result<KimiCodeSelection, KimiCodeFailure>?
        if let shown = staged {
            reporter.check("同一个预选票据只可显式确认一次", fixed.pinPreselected(shown) { auto = $0 } &&
                           !fixed.pinPreselected(shown) { _ in })
        } else {
            reporter.check("预选返回了可确认路径", false)
        }
        reporter.check("确认校验期间不能并发查找", !fixed.preselectFixed(ticket: fixed.begin()) { _ in })
        pump(0.2)
        reporter.check("确认不重新发现，只校验展示的路径", auto == .success(selection) &&
                       calls.snapshot.0 == 1 && calls.snapshot.1 == [staged?.pair].compactMap { $0 })
        let missing = KimiConnectionFlow(fixedPin: { _, _, _ in .failure(.startup) }, discover: { .failure(.notConfigured) })
        var absent: Result<KimiConnectionFlow.Preselection, KimiCodeFailure>?
        _ = missing.preselectFixed(ticket: missing.begin()) { absent = $0 }
        pump(0.2)
        reporter.equal("没有固定目录时不进入固定校验器", absent, .failure(.notConfigured))
        _ = fixed.preselectFixed(ticket: fixed.begin()) { staged = try? $0.get() }
        pump(0.2)
        if let staged {
            fixed.cancel(staged)
            reporter.check("取消后的预选不可执行", !fixed.pinPreselected(staged) { _ in } && calls.snapshot.1.count == 1)
        } else {
            reporter.check("可重试找到新预选", false)
        }
    }
}

extension KimiDSHSelfTests {
    /// Sign-out (erase) and a new receipt (atomic rename) reach an open
    /// surface through folder events, without any timer or refresh.
    @MainActor static func testDSHWatcher(_ reporter: TestReporter) {
        reporter.group("DSH 凭条事件撤回")
        guard let base = temporaryDirectory("watch") else { return reporter.check("创建监视目录", false) }
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("DSHWallet")
        _ = mkdir(folder.path, 0o700)
        let watcher = DSHReceiptWatcher()
        var events = 0
        reporter.check("开始监视凭条目录", watcher.start(directory: folder.path) { events += 1 })
        func pumpUntil(_ count: Int) -> Bool {
            let end = Date().addingTimeInterval(2)
            while events < count && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return events >= count
        }
        let staged = folder.appendingPathComponent(".receipt-x.tmp")
        FileManager.default.createFile(atPath: staged.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o600])
        _ = rename(staged.path, folder.appendingPathComponent("receipt.json").path)
        reporter.check("原子替换凭条时立即收到事件", pumpUntil(1))
        let before = events
        unlink(folder.appendingPathComponent("receipt.json").path)
        reporter.check("登出或切号删除凭条时立即收到事件", pumpUntil(before + 1))
        watcher.stop()
        reporter.check("停止后不再监视", !watcher.isWatching)
        reporter.check("不存在的目录不会被监视", !watcher.start(directory: base.appendingPathComponent("missing").path) {})
    }
}

extension KimiDSHSelfTests {
    /// R2 items 2 and 3 through the real read path with a synthetic CLI:
    /// cancellation launches nothing, and `--version` succeeds only on an
    /// observed normal exit with code 0.
    static func testKimiVersionGate(_ reporter: TestReporter) {
        reporter.group("Kimi R2：取消先于启动；版本检查须正常退出码 0")
        guard let node = testNode() else { return reporter.skip("Kimi 版本退出码与取消", "本机没有可用于测试的 Node") }
        guard let base = temporaryDirectory("r2"), let home = temporaryDirectory("r2-home"),
              let package = makeFakePackage(in: base),
              case let .success(selection) = KimiCodeQuota.pin(nodePath: node, entryPath: package.entry.path, home: home.path,
                                                              limits: fastLimits) else {
            return reporter.check("准备合成 CLI", false)
        }
        defer { try? FileManager.default.removeItem(at: base); try? FileManager.default.removeItem(at: home) }
        var limits = fastLimits
        limits.versionTimeout = 1.5
        let okBody: [String: Any] = ["code": 0, "msg": "", "request_id": "r",
                                     "data": ["kind": "ok", "quota": ["usages": ["limit5h": ["usedRatio": 0.3]],
                                                                      "extraUsage": NSNull()]]]
        func launches() -> [[String]] { package.eventLines().compactMap { $0["args"] as? [String] } }
        func serverLaunched() -> Bool { launches().contains { $0.first == "web" } }
        func workersGone() -> Bool {
            let recorded = package.recordedPids()
            return waitUntil(2) { recorded.allSatisfy { !alive($0) } }
        }

        _ = package.setMode(["body": okBody])
        var before = KimiSupervisedProcess.launchCount
        var result = KimiCodeQuota.read(selection: selection, home: home.path, limits: limits, cancelled: { true })
        reporter.equal("预先取消的读取返回已取消", result.failure, .cancelled)
        reporter.equal("预先取消时不启动任何受监管进程", KimiSupervisedProcess.launchCount - before, 0)
        reporter.equal("预先取消时合成 CLI 从未运行", launches().count, 0)

        _ = package.setMode(["body": okBody])
        var checks = 0
        before = KimiSupervisedProcess.launchCount
        result = KimiCodeQuota.read(selection: selection, home: home.path, limits: limits, cancelled: {
            checks += 1
            return checks > 1 // not cancelled at entry, cancelled once verification has run
        })
        reporter.equal("输入校验期间取消返回已取消", result.failure, .cancelled)
        reporter.equal("输入校验期间取消时不启动版本检查进程", KimiSupervisedProcess.launchCount - before, 0)
        reporter.equal("输入校验期间取消时合成 CLI 从未运行", launches().count, 0)

        _ = package.setMode(["body": okBody, "versionExit": 3])
        result = KimiCodeQuota.read(selection: selection, home: home.path, limits: limits)
        reporter.equal("版本输出正确但退出码为 3 时失败", result.failure, .startup)
        reporter.check("版本检查失败时不启动额度服务", !serverLaunched())
        reporter.check("退出码非 0 的版本进程已结束", workersGone())

        _ = package.setMode(["body": okBody, "versionLinger": true])
        let started = ProcessInfo.processInfo.systemUptime
        result = KimiCodeQuota.read(selection: selection, home: home.path, limits: limits)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        reporter.equal("输出正确后关闭 stdout 却不退出的版本进程判为超时", result.failure, .timeout)
        reporter.check("滞留版本进程的等待有界", elapsed < limits.versionTimeout + 4, "\(elapsed)")
        reporter.check("滞留版本进程已被整组清理", workersGone())
        reporter.check("版本进程滞留时不启动额度服务", !serverLaunched())

        _ = package.setMode(["body": okBody, "versionLate": true])
        result = KimiCodeQuota.read(selection: selection, home: home.path, limits: limits)
        reporter.check("晚到的版本输出在正常退出码 0 后被采用，额度读取照常", (try? result.get()) != nil, "\(result)")
        reporter.check("额度服务不必等待自身退出即可完成授权读取", serverLaunched() && workersGone())
    }

    /// R2 item 3 at the process level, with `/bin/sh` workers only.
    static func testKimiExitDisposition(_ reporter: TestReporter) {
        reporter.group("Kimi R2：受监管进程的退出结局")
        guard let dir = temporaryDirectory("exit") else { return reporter.check("创建退出结局测试目录", false) }
        defer { try? FileManager.default.removeItem(at: dir) }
        func run(_ name: String, _ body: String, timeout: TimeInterval = 4)
            -> (KimiSupervisedProcess.RunOutcome, KimiStopVerdict, [pid_t]) {
            let script = dir.appendingPathComponent(name + ".sh")
            let pidFile = dir.appendingPathComponent(name + ".pids")
            guard writeScript(script, "#!/bin/sh\necho $$ > \"$1\"\n" + body),
                  let process = KimiSupervisedProcess.launch(program: script.path, arguments: [pidFile.path],
                                                             environment: ["PATH": "/usr/bin:/bin"],
                                                             directory: dir.path, graceMillis: 300) else {
                return (.unavailable, .incomplete, [])
            }
            let outcome = process.readUntilExit(maxBytes: 256, timeout: timeout)
            let verdict = process.stop()
            return (outcome, verdict, pids(in: pidFile))
        }
        let version = Data("2.8.1".utf8)

        var (outcome, verdict, recorded) = run("ok", "printf 2.8.1\nexit 0\n")
        reporter.equal("正常退出码 0 与输出一并报告", outcome, .exited(.code(0), version))
        reporter.check("正常退出后整组清理完成", verdict != .incomplete)
        (outcome, verdict, _) = run("code3", "printf 2.8.1\nexit 3\n")
        reporter.equal("非 0 退出码如实报告", outcome, .exited(.code(3), version))
        (outcome, verdict, _) = run("signal", "printf 2.8.1\nkill -TERM $$\nsleep 5\n")
        reporter.equal("被信号终止如实报告", outcome, .exited(.signal(SIGTERM), version))
        let started = ProcessInfo.processInfo.systemUptime
        (outcome, verdict, recorded) = run("linger", "printf 2.8.1\nexec 1>&-\nsleep 30\n", timeout: 0.6)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        reporter.equal("关闭 stdout 后滞留不算退出", outcome, .timeout)
        reporter.check("滞留进程的等待与清理有界", elapsed < 4 && verdict != .incomplete, "\(elapsed) \(verdict)")
        reporter.check("滞留进程已结束", waitUntil(2) { recorded.allSatisfy { !alive($0) } } && !recorded.isEmpty)
        (outcome, _, _) = run("late", "sleep 0.2\nprintf 2.8.1\nexit 0\n")
        reporter.equal("晚到的输出在退出后仍完整收到", outcome, .exited(.code(0), version))
        let descendantPid = dir.appendingPathComponent("descendant.pid")
        (outcome, verdict, _) = run("descendant", "( sleep 30 ) &\necho $! > \"\(descendantPid.path)\"\nprintf 2.8.1\nexit 0\n")
        let descendant = pids(in: descendantPid)
        reporter.equal("程序已退出、子孙进程仍持有 stdout 时立即报告退出", outcome, .exited(.code(0), version))
        reporter.check("退出后滞留的子孙进程由整组清理结束", verdict != .incomplete &&
                       waitUntil(2) { descendant.allSatisfy { !alive($0) } } && !descendant.isEmpty)
    }

    /// R2 item 1: chunk sizes are bounded before any arithmetic or indexing.
    static func testKimiChunkBounds(_ reporter: TestReporter) {
        reporter.group("Kimi R2：分块长度先界定再运算")
        func decode(_ text: String, maximum: Int = 64, closed: Bool = false) -> Result<Data, KimiCodeFailure>? {
            KimiLoopbackHTTP.dechunk(Data(text.utf8), maximumBody: maximum, closed: closed)
        }
        reporter.equal("正常分块解码", try? decode("5\r\nhello\r\n0\r\n\r\n")?.get(), Data("hello".utf8))
        for closed in [false, true] {
            reporter.equal("已有输出后出现 Int 上限长度判为畸形而非崩溃（closed=\(closed)）",
                           decode("5\r\nhello\r\n7fffffffffffffff\r\n", closed: closed)?.failure, .malformed)
            reporter.equal("已有输出后出现超出 64 位的长度判为畸形（closed=\(closed)）",
                           decode("5\r\nhello\r\nffffffffffffffffff\r\n", closed: closed)?.failure, .malformed)
        }
        reporter.equal("首块即为 Int 上限长度判为畸形", decode("7fffffffffffffff\r\nx")?.failure, .malformed)
        reporter.equal("超长十六进制位数判为畸形", decode(String(repeating: "0", count: 40) + "1\r\nx\r\n")?.failure, .malformed)
        reporter.equal("累计超过上限判为畸形", decode("5\r\nhello\r\n4\r\nabcd\r\n0\r\n\r\n", maximum: 8)?.failure, .malformed)
        reporter.equal("累计恰好等于上限可以解码", try? decode("5\r\nhello\r\n4\r\nabcd\r\n0\r\n\r\n", maximum: 9)?.get(),
                       Data("helloabcd".utf8))
        reporter.equal("带正号的长度判为畸形", decode("+5\r\nhello\r\n0\r\n\r\n")?.failure, .malformed)
        reporter.equal("负数长度判为畸形", decode("-1\r\nx\r\n")?.failure, .malformed)
        reporter.equal("空长度判为畸形", decode("\r\nx\r\n")?.failure, .malformed)
        reporter.check("分块扩展参数仍可解析", (try? decode("5;name=v\r\nhello\r\n0\r\n\r\n")?.get()) == Data("hello".utf8))
        reporter.check("长度行未到齐时等待更多数据", decode("5\r\nhello\r\n7ff") == nil)
        reporter.equal("连接关闭时长度行未到齐判为畸形", decode("5\r\nhello\r\n7ff", closed: true)?.failure, .malformed)
        reporter.check("块数据未到齐时等待更多数据", decode("5\r\nhel") == nil)
    }
}

private extension Result {
    var failure: Failure? {
        if case let .failure(error) = self { return error }
        return nil
    }
}
