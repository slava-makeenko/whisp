import Foundation

/// Text for the places SwiftUI's `\.locale` doesn't reach: window titles, menus built from strings,
/// the notch pill, toasts and AppKit panels. Follows the language chosen in Settings.
enum L10n {
    static var bundle: Bundle {
        guard let code = UserDefaults.standard.string(forKey: "appLanguage"), code != "system",
              let path = Bundle.main.path(forResource: code, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return .main }
        return bundle
    }

    static var locale: Locale {
        guard let code = UserDefaults.standard.string(forKey: "appLanguage"), code != "system" else { return .autoupdatingCurrent }
        return Locale(identifier: code)
    }

    static func text(_ value: String.LocalizationValue) -> String {
        String(localized: value, bundle: bundle, locale: locale)
    }

    /// For keys known only at run time (error reasons from the core, enum titles).
    static func key(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: nil)
    }
}
