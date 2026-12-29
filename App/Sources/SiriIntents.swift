import AppIntents
import Foundation

extension Notification.Name {
    static let whispToggleDictation = Notification.Name("com.slavamakeenko.whisp.toggleDictation")
    static let whispCloudKeyChanged = Notification.Name("com.slavamakeenko.whisp.cloudKeyChanged")
    /// Posted while a ShortcutField is capturing, so the app suspends its global hotkeys — otherwise
    /// an already-registered combo is consumed by Carbon and can never be re-captured.
    static let whispHotkeyCaptureBegan = Notification.Name("com.slavamakeenko.whisp.hotkeyCaptureBegan")
    static let whispHotkeyCaptureEnded = Notification.Name("com.slavamakeenko.whisp.hotkeyCaptureEnded")
}

/// Siri / Shortcuts action that toggles dictation in the running app via a notification.
struct ToggleDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Dictation"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .whispToggleDictation, object: nil)
        return .result()
    }
}

struct WhispShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleDictationIntent(),
            phrases: ["Toggle dictation in \(.applicationName)"],
            shortTitle: "Toggle Dictation",
            systemImageName: "mic.fill")
    }
}
