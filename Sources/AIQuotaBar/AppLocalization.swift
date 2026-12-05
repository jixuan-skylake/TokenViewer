import Foundation

/// Stable app-owned preference. No provider setting or system language is written.
enum AppLanguage: String, CaseIterable {
    case system, english = "en", simplifiedChinese = "zh-Hans"

    static let preferenceKey = "appDisplayLanguage"

    static func load(from defaults: UserDefaults) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .system
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.preferenceKey)
    }

    static func resolve(saved: String?, preferred: [String]) -> Self {
        if let saved, let choice = Self(rawValue: saved), choice != .system { return choice }
        for language in preferred {
            let value = Locale.Language(identifier: language)
            switch value.languageCode?.identifier {
            case "en": return .english
            case "zh" where value.script?.identifier == "Hans": return .simplifiedChinese
            default: continue
            }
        }
        return .english
    }

    var title: String {
        switch self {
        case .system: return L("language.system")
        case .english: return "English"
        case .simplifiedChinese: return "\u{7b80}\u{4f53}\u{4e2d}\u{6587}"
        }
    }
}

/// Select catalogs explicitly rather than consulting Bundle.main for every
/// string. Missing entries fall through to English; format arguments are final
/// presentation values and are never used to select a source or a metric.
struct AppLocalization {
    let locale: Locale
    private let selected: Bundle?
    private let english: Bundle?

    static let current = AppLocalization(language: AppLanguage.resolve(
        saved: AppLanguage.load(from: .standard).rawValue, preferred: Locale.preferredLanguages
    ))

    init(language: AppLanguage, bundle: Bundle = .main) {
        let language = language == .system ? AppLanguage.resolve(saved: nil, preferred: Locale.preferredLanguages) : language
        locale = Locale(identifier: language.rawValue)
        func catalog(_ code: String) -> Bundle? {
            bundle.url(forResource: code, withExtension: "lproj").flatMap(Bundle.init(url:))
        }
        english = catalog(AppLanguage.english.rawValue)
        selected = language == .english ? english : catalog(language.rawValue)
    }

    func text(_ key: String, fallback: String? = nil) -> String {
        let base = english?.localizedString(forKey: key, value: fallback ?? key, table: nil) ?? fallback ?? key
        return selected?.localizedString(forKey: key, value: base, table: nil) ?? base
    }

    func format(_ key: String, arguments: [CVarArg]) -> String {
        String(format: text(key), locale: locale, arguments: arguments)
    }
}

/// UI-only lookup. Arguments are inserted after lookup so translators can
/// reorder them without changing the underlying data.
func L(_ key: String, _ arguments: CVarArg...) -> String {
    if arguments.isEmpty { return AppLocalization.current.text(key) }
    return AppLocalization.current.format(key, arguments: arguments)
}
