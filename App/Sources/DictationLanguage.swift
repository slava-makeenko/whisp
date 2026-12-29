import SwiftUI

/// A dictation language offered in the menu / settings (BCP-47 id + native display name).
struct DictationLanguage: Identifiable, Hashable {
    let id: String
    let name: String

    static let all: [DictationLanguage] = [
        .init(id: "en-US", name: "English (US)"),
        .init(id: "ru-RU", name: "Русский"),
        .init(id: "de-DE", name: "Deutsch"),
        .init(id: "fr-FR", name: "Français"),
        .init(id: "es-ES", name: "Español"),
        .init(id: "it-IT", name: "Italiano"),
        .init(id: "pt-BR", name: "Português (BR)"),
        .init(id: "nl-NL", name: "Nederlands"),
        .init(id: "uk-UA", name: "Українська"),
        .init(id: "ja-JP", name: "日本語"),
        .init(id: "zh-CN", name: "中文"),
    ]

    /// Until the user chooses: the languages this Mac is set to, in the user's order.
    static let systemDefault: String = {
        var ids: [String] = []
        for tag in Locale.preferredLanguages {
            guard let code = Locale(identifier: tag).language.languageCode?.identifier,
                  let match = all.first(where: { $0.id.hasPrefix(code + "-") }), !ids.contains(match.id) else { continue }
            ids.append(match.id)
        }
        return ids.isEmpty ? "en-US" : ids.joined(separator: ",")
    }()

    // Multi-select is stored as a comma-separated list of ids in AppStorage.
    static func selectedIDs(_ raw: String) -> [String] {
        raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    static func toggle(_ id: String, in raw: String) -> String {
        var ids = selectedIDs(raw)
        if let index = ids.firstIndex(of: id) { ids.remove(at: index) } else { ids.append(id) }
        return ids.joined(separator: ",")
    }

    static func summary(_ raw: String) -> String {
        let names = selectedIDs(raw).compactMap { id in all.first { $0.id == id }?.name }
        return names.isEmpty ? L10n.text("Auto-detect") : names.joined(separator: ", ")
    }

    /// First language name only; if more are selected appends " +" (e.g. "English (US) +").
    static func compactSummary(_ raw: String) -> String {
        let names = selectedIDs(raw).compactMap { id in all.first { $0.id == id }?.name }
        guard let first = names.first else { return "Auto" }
        return names.count > 1 ? "\(first) +" : first
    }
}

/// The checkable language list, shared by Settings, Home and the menu bar.
struct DictationLanguageOptions: View {
    @AppStorage("dictationLanguages") private var dictationLanguages = DictationLanguage.systemDefault

    var body: some View {
        ForEach(DictationLanguage.all) { language in
            Toggle(language.name, isOn: Binding(
                get: { DictationLanguage.selectedIDs(dictationLanguages).contains(language.id) },
                set: { _ in dictationLanguages = DictationLanguage.toggle(language.id, in: dictationLanguages) }))
        }
    }
}
