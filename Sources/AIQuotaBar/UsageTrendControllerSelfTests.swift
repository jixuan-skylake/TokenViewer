#if USAGE_TREND_CONTROLLER_TEST
import Foundation

/// Keep a cancelled worker blocked so tests can prove that a re-enable
/// cannot start a second decoder or publish the first decoder's result.
private actor BlockingHistoryFixture {
    private(set) var starts = 0
    private(set) var running = 0
    private(set) var maxRunning = 0
    private var pending: [CheckedContinuation<UsageTrendProviderReport?, Never>] = []

    func load() async -> UsageTrendProviderReport? {
        starts += 1
        running += 1
        maxRunning = max(maxRunning, running)
        let result = await withCheckedContinuation { pending.append($0) }
        running -= 1
        return result
    }

    func complete(_ report: UsageTrendProviderReport) {
        if !pending.isEmpty { pending.removeFirst().resume(returning: report) }
    }
}

@main
@MainActor
enum UsageTrendControllerSelfTests {
    static func main() async throws {
        let suite = "AIQuotaBar.usage-trend-controller-test." + UUID().uuidString
        guard let prefs = UserDefaults(suiteName: suite) else { exit(1) }
        defer { prefs.removePersistentDomain(forName: suite) }
        let fixture = BlockingHistoryFixture()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_796_180_000)
        let today = calendar.startOfDay(for: now)
        let history = UsageTrendController(defaults: prefs, supported: [.claude],
                                           calendar: { calendar }, clock: { now }) { _, _, _, _ in
            await fixture.load()
        }
        var checks = 0
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            checks += 1
            if !ok { failures += 1; print("FAIL " + label) }
        }
        func awaitValue(_ action: () async -> Bool) async -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 4
            while ProcessInfo.processInfo.systemUptime < deadline {
                if await action() { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return false
        }
        func report(_ tokens: Int64) -> UsageTrendProviderReport {
            UsageTrendProviderReport(days: [today: .init(coverage: .complete, staleSince: nil,
                                                          parts: [.init(model: "fixture", tokens: tokens)])])
        }
        var publishedTotals: [Int64] = []
        history.didChange = {
            if let tokens = history.snapshot()?.days.last?.providers["claude"]?.parts.first?.tokens {
                publishedTotals.append(tokens)
            }
        }
        check(history.enabled.isEmpty && history.snapshot() == nil, "defaults off with no snapshot")
        history.setEnabled(.codex, true)
        check(history.enabled.isEmpty && prefs.object(forKey: UsageTrendSource.codex.preferenceKey) == nil,
              "unsupported sources cannot be persisted as enabled")
        history.setEnabled(.claude, true)
        history.request()
        check(await fixture.starts == 0, "enable and refresh while hidden perform no read")
        history.setVisible(true)
        guard await awaitValue({ await fixture.starts == 1 }) else { print("FAIL first worker"); exit(1) }
        history.request()
        check(await fixture.starts == 1, "coalesce refresh while a worker is pending")
        history.setEnabled(.claude, false)
        check(history.snapshot() == nil, "disabling removes the current provider immediately")
        history.setEnabled(.claude, true)
        check(await fixture.starts == 1, "reenable waits for the cancelled worker to unwind")
        await fixture.complete(report(999))
        guard await awaitValue({ await fixture.starts == 2 }) else { print("FAIL replacement worker"); exit(1) }
        check(!publishedTotals.contains(999), "cancelled generation never publishes a late batch")
        await fixture.complete(report(7))
        check(await awaitValue({ publishedTotals.contains(7) }), "new generation publishes its own batch")
        check(await fixture.maxRunning == 1, "one decoder active even across cancellation")
        let last = history.snapshot()?.days.last?.providers["claude"]
        check(last?.coverage == .partial && last?.parts.first?.tokens == 7, "open day is partial, not verified")
        calendar.timeZone = TimeZone(secondsFromGMT: 3_600)!
        history.request()
        guard await awaitValue({ await fixture.starts == 3 }) else { print("FAIL calendar replacement worker"); exit(1) }
        check(history.snapshot() == nil, "calendar replacement exposes loading, not empty model options")
        await fixture.complete(.init(days: [:], missingCoverage: .unknown))
        history.setVisible(false)
        history.request()
        check(await fixture.starts == 3, "after close refresh never opens another source")
        history.setEnabled(.claude, false)
        check(history.snapshot() == nil && !prefs.bool(forKey: UsageTrendSource.claude.preferenceKey),
              "only consent survives the clear")
        history.didChange = nil

        let dualFixture = BlockingHistoryFixture()
        var dualCalendar = Calendar(identifier: .gregorian)
        dualCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let dual = UsageTrendController(defaults: prefs, supported: [.claude, .codex],
                                        calendar: { dualCalendar }, clock: { now }) { _, _, _, _ in
            await dualFixture.load()
        }
        let codexModel = UsageHistorySnapshot.Series(providerID: "codex", model: "fixture")
        var filter = UsageHistorySelection(providerID: "codex", model: codexModel)
        var published: UsageHistoryPresentation?
        dual.didChange = {
            let projection = UsageHistoryPresentation(snapshot: dual.snapshot(), state: filter)
            filter = projection.state
            published = projection
        }
        dual.setEnabled(.claude, true)
        dual.setEnabled(.codex, true)
        dual.setVisible(true)
        guard await awaitValue({ await dualFixture.starts == 1 }) else { print("FAIL first provider"); exit(1) }
        await dualFixture.complete(report(11))
        guard await awaitValue({ await dualFixture.starts == 2 }) else { print("FAIL second provider"); exit(1) }
        check(filter.model == codexModel && published?.selected?.total == nil &&
              published?.modelOptions.contains(codexModel) == true,
              "first provider completion does not clear another pending model filter")
        await dualFixture.complete(report(23))
        check(await awaitValue({ published?.selected?.total == 23 && filter.model == codexModel }),
              "selected provider completion fills the retained filter")
        dual.didChange = nil
        dual.setVisible(false)
        print("usage trend controller \(checks - failures)/\(checks)")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
