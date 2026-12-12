import Foundation

/// Live-switching localization helper backed by standard Apple `.lproj/Localizable.strings`.
/// Reads `UserDefaults.standard.string(forKey: "rita.lang")` ("zh-CN" default, "en" English)
/// so switching language updates every view immediately without restarting Rita.
enum L10n {
    static var currentLangCode: String {
        let saved = UserDefaults.standard.string(forKey: "rita.lang") ?? ""
        return saved == "en" ? "en" : "zh-CN"
    }

    static var isEnglish: Bool {
        currentLangCode == "en"
    }

    private static func localizedBundle(for langCode: String) -> Bundle? {
        let lprojName = (langCode == "en") ? "en" : "zh-Hans"
        // 1. Packaged .app bundle (`Contents/Resources/<lang>.lproj`)
        if let path = Bundle.main.path(forResource: lprojName, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        // 2. Packaged .app SwiftPM resource bundle (`Contents/Resources/Rita_RitaApp.bundle`)
        if let spmBundleURL = Bundle.main.resourceURL?.appendingPathComponent("Rita_RitaApp.bundle"),
           let spmBundle = Bundle(url: spmBundleURL),
           let path = spmBundle.path(forResource: lprojName, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        // 3. `swift run` development binary (`Bundle.module`)
        if let path = Bundle.module.path(forResource: lprojName, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return nil
    }

    private static let english = localizedBundle(for: "en")
    private static let chinese = localizedBundle(for: "zh-CN")

    /// Look up a key from `Localizable.strings` for the active language.
    static func t(_ key: String) -> String {
        if let bundle = isEnglish ? english : chinese {
            let value = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
            if value != key {
                return value
            }
        }
        return key
    }

    /// Look up a format string key and apply arguments.
    static func fmt(_ key: String, _ args: CVarArg...) -> String {
        String(format: t(key), arguments: args)
    }

    /// Inline bilingual helper for dynamic or secondary copy.
    static func pick(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}
