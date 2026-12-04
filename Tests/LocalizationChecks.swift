import Foundation

/// Exercises app language selection and the catalogs in the built app, without
/// launching AppKit or touching the shipping app's preferences.
@main
enum LocalizationChecks {
    static func main() {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else { fatalError(message) }
        }

        check(AppLanguage.resolve(saved: nil, preferred: ["zh-CN"]) == .simplifiedChinese, "mainland Chinese")
        check(AppLanguage.resolve(saved: "system", preferred: ["zh-SG"]) == .simplifiedChinese, "Singapore Chinese")
        check(AppLanguage.resolve(saved: nil, preferred: ["zh-Hans-US"]) == .simplifiedChinese, "explicit simplified script")
        check(AppLanguage.resolve(saved: nil, preferred: ["zh-Hant-CN"]) == .english, "traditional script wins over region")
        check(AppLanguage.resolve(saved: nil, preferred: ["zh-TW", "zh-Hans"]) == .simplifiedChinese, "second supported language")
        check(AppLanguage.resolve(saved: nil, preferred: ["en-GB", "zh-Hans"]) == .english, "preferred English")
        check(AppLanguage.resolve(saved: "invalid", preferred: ["fr-FR"]) == .english, "invalid preference fallback")
        check(AppLanguage.resolve(saved: "invalid", preferred: ["zh-Hans"]) == .simplifiedChinese, "invalid preference follows system")
        check(AppLanguage.resolve(saved: "en", preferred: ["zh-Hans"]) == .english, "explicit English")
        check(AppLanguage.resolve(saved: "zh-Hans", preferred: ["en-US"]) == .simplifiedChinese, "explicit Chinese")
        // This standalone test has no command-line appDisplayLanguage domain;
        // the two product runs use that domain to test both locales read-only.
        let suite = "com.local.aiquotabar.localization-checks.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Cannot open isolated defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        check(AppLanguage.load(from: defaults) == .system, "unset language follows System")
        defaults.set(true, forKey: "quotaRailEnabled")
        AppLanguage.simplifiedChinese.save(to: defaults)
        check(defaults.persistentDomain(forName: suite)?[AppLanguage.preferenceKey] as? String == "zh-Hans",
              "the isolated persistent domain stores the stable locale ID")
        guard let reopened = UserDefaults(suiteName: suite) else { fatalError("Cannot reopen isolated defaults") }
        check(AppLanguage.load(from: reopened) == .simplifiedChinese, "explicit language survives reopening the suite")
        check(reopened.bool(forKey: "quotaRailEnabled"), "language change preserves other preferences")
        AppLanguage.system.save(to: reopened)
        check(AppLanguage.load(from: defaults) == .system, "switch back to System")

        guard CommandLine.arguments.count == 2, let bundle = Bundle(path: CommandLine.arguments[1]) else {
            fatalError("Pass the built .app path")
        }
        let english = AppLocalization(language: .english, bundle: bundle)
        let chinese = AppLocalization(language: .simplifiedChinese, bundle: bundle)
        check(english.text("common.settings") == "Settings", "bundled English")
        check(chinese.text("common.settings") == "\u{8bbe}\u{7f6e}", "bundled Chinese")
        check(chinese.text("test.missing.key", fallback: "fallback") == "fallback", "missing key fallback")
        let identity = "/opt/homebrew/bin/node"
        let entry = "/opt/homebrew/lib/node_modules/@moonshot-ai/kimi-code/dist/main.mjs"
        check(english.format("kimi.paths", arguments: [identity, entry]) == "Node: \(identity)\nEntry: \(entry)",
              "format inserts the exact supplied paths")
        check(chinese.format("kimi.paths", arguments: [identity, entry]).contains(entry), "translated copy preserves the CLI path")

        func catalog(_ locale: String) throws -> [String: String] {
            let path = bundle.bundleURL.appendingPathComponent("Contents/Resources/\(locale).lproj/Localizable.strings")
            return try PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil) as! [String: String]
        }
        let en = try! catalog("en")
        let zh = try! catalog("zh-Hans")
        check(Set(en.keys) == Set(zh.keys), "catalog key parity")
        let placeholders = try! NSRegularExpression(pattern: #"%(?:[0-9]+\$)?(?:@|%)"#)
        func signature(_ value: String) -> [String] {
            let ns = value as NSString
            return placeholders.matches(in: value, range: NSRange(location: 0, length: ns.length))
                .map { ns.substring(with: $0.range) }.sorted()
        }
        for (key, value) in en {
            check(!value.isEmpty && !(zh[key] ?? "").isEmpty, "empty translation: \(key)")
            let translated = zh[key] ?? ""
            check(signature(value) == signature(translated), "format mismatch: \(key)")
            for phrase in [value, translated] {
                let range = NSRange(phrase.startIndex..., in: phrase)
                let remainder = placeholders.stringByReplacingMatches(in: phrase, range: range, withTemplate: "")
                check(!remainder.contains("%"), "unrecognized format token: \(key)")
            }
        }
        print("Localization: language resolution, fallback and \(en.count) packaged catalog entries passed")
    }
}
