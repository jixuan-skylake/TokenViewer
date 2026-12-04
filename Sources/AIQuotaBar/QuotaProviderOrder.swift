import Foundation

/// Stable preference IDs are independent of display names and collector availability.
enum QuotaProvider: String, CaseIterable {
    // Declaration order preserves the original quota popover. New providers
    // are appended: a saved order missing them then loads as the new default
    // (missing entries are appended), so existing users keep their layout.
    case claude, codex, antigravity, kimi, deepSeek, kimiCode

    var title: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .kimi: return "Kimi Work"
        case .deepSeek: return "DeepSeek Harness"
        case .kimiCode: return "Kimi Code"
        }
    }
}

/// Popover-only ranking. The first provider is featured even when no snapshot
/// or quota is available. Persisted values always load as a full permutation.
struct QuotaProviderOrder {
    static let preferenceKey = "quotaPopoverProviderOrder"
    private(set) var providers: [QuotaProvider]

    static func load(from defaults: UserDefaults = .standard) -> Self {
        let stored = defaults.array(forKey: preferenceKey) ?? []
        var seen: Set<QuotaProvider> = []
        let preferred = stored.compactMap { ($0 as? String).flatMap(QuotaProvider.init(rawValue:)) }
        return Self(providers: (preferred + QuotaProvider.allCases).filter { seen.insert($0).inserted })
    }

    /// Swap with the adjacent provider without dropping or adding any entries.
    @discardableResult
    mutating func move(_ provider: QuotaProvider, by offset: Int) -> Bool {
        guard offset == -1 || offset == 1, let index = providers.firstIndex(of: provider),
              providers.indices.contains(index + offset) else { return false }
        providers.swapAt(index, index + offset)
        return true
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(providers.map(\.rawValue), forKey: Self.preferenceKey)
    }

    static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: preferenceKey)
    }
}

extension QuotaProviderOrder {
    /// Deterministic, isolated preferences check. An empty result means all checks passed.
    @MainActor static func selfTest() -> [String] {
        let suite = "AIQuotaBar.provider-order-self-test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return ["create isolated defaults"] }
        defer { defaults.removePersistentDomain(forName: suite) }

        let original: [QuotaProvider] = [.claude, .codex, .antigravity, .kimi, .deepSeek, .kimiCode]
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if !condition { failures.append(name) }
        }

        var order = Self.load(from: defaults)
        check(order.providers == original, "default popover ordering")
        check(!order.move(.claude, by: -1), "cannot move above first")
        check(!order.move(.kimiCode, by: 1), "cannot move below last")
        check(!order.move(.codex, by: Int.max), "only adjacent moves are supported")
        check(order.move(.codex, by: -1), "promote Codex")
        check(order.move(.kimi, by: 1), "move Kimi down")
        order.save(to: defaults)
        check(Self.load(from: defaults).providers == [.codex, .claude, .antigravity, .deepSeek, .kimi, .kimiCode],
              "restore custom featured provider and compact row positions")

        defaults.set(["deepSeek", "unknown", "deepSeek", "kimi", 42] as [Any], forKey: preferenceKey)
        check(Self.load(from: defaults).providers == [.deepSeek, .kimi, .claude, .codex, .antigravity, .kimiCode],
              "keep recognized unique providers and append omitted defaults")
        // 0.2.40 saved the five-provider default explicitly; it must still be
        // the default ranking (original artboard) after Kimi Code is added.
        defaults.set(["claude", "codex", "antigravity", "kimi", "deepSeek"], forKey: preferenceKey)
        check(Self.load(from: defaults).providers == QuotaProvider.allCases, "0.2.40 default order migrates to the default")
        defaults.set(["codex", "claude", "antigravity", "kimi", "deepSeek"], forKey: preferenceKey)
        check(Self.load(from: defaults).providers.last == .kimiCode, "0.2.40 custom order keeps its rows and appends Kimi Code")
        defaults.set("codex", forKey: preferenceKey)
        check(Self.load(from: defaults).providers == original, "ignore non-array preference")
        order.save(to: defaults)
        Self.reset(in: defaults)
        check(defaults.object(forKey: preferenceKey) == nil && Self.load(from: defaults).providers == original,
              "reset clears custom ranking")
        return failures + QuotaPopover.providerOrderSelfTest(defaults: defaults)
            + QuotaSettingsWindow.providerOrderSelfTest(defaults: defaults)
    }
}
