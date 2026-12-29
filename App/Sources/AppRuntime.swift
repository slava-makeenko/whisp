import AppKit
import ApplicationServices
import Observation
import SwiftUI
import WhispASR
import WhispCore
import WhispInput

/// The stored preferences the running app acts on, read in one place so a change made anywhere —
/// Settings, the menu bar, an import — applies whether or not a window is open.
struct RuntimeSettings: Equatable {
    struct Key: Equatable { var keyCode: Int; var modifiers: Int }
    struct Shortcuts: Equatable {
        var dictation: Key, meeting: Key, file: Key
        var mode: HotkeyMode
    }
    var shortcuts: Shortcuts
    var languages: String
    var engine: String
    var trimSilence: Bool
    var autoStop: Bool
    var commandMode: Bool

    static var stored: RuntimeSettings {
        let defaults = UserDefaults.standard
        func int(_ key: String, _ fallback: Int) -> Int { defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key) }
        func bool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key) }
        return RuntimeSettings(
            shortcuts: Shortcuts(
                dictation: Key(keyCode: int("hotkeyKeyCode", 49),
                               modifiers: int("hotkeyModifiers", HotkeyModifiers.option.rawValue)),
                meeting: Key(keyCode: int("conferenceHotkeyKeyCode", 49),
                             modifiers: int("conferenceHotkeyModifiers", HotkeyModifiers([.control, .option]).rawValue)),
                file: Key(keyCode: int("filePickerHotkeyKeyCode", 31),   // O
                          modifiers: int("filePickerHotkeyModifiers", HotkeyModifiers([.command, .option]).rawValue)),
                mode: defaults.string(forKey: "hotkeyMode").flatMap(HotkeyMode.init(rawValue:)) ?? .toggle),
            languages: defaults.string(forKey: "dictationLanguages") ?? DictationLanguage.systemDefault,
            engine: defaults.string(forKey: "transcriptionEngine") ?? "auto",
            trimSilence: bool("trimSilence", true),
            autoStop: bool("autoStopOnSilence", false),
            // Without a cloud model Command Mode can only swallow what was said, so it stays off.
            commandMode: bool("commandModeEnabled", false) && TextPipeline.cloudAvailable)
    }

    var transcriptionOptions: TranscriptionOptions {
        TranscriptionOptions(languages: DictationLanguage.selectedIDs(languages).map { Locale(identifier: $0) },
                             useVAD: trimSilence,
                             preferredBackend: TranscriptionBackendID(rawValue: engine))   // "auto" → nil → best available
    }
}

/// Everything that has to keep working while the main window is closed: global shortcuts, settings
/// that feed the controllers, and unfinished work when the app quits.
@MainActor
@Observable
final class AppRuntime {
    enum Shortcut: CaseIterable { case dictation, meeting, file }

    /// For the app delegate, which SwiftUI creates on its own.
    @ObservationIgnored private(set) static var current: AppRuntime?

    /// The visible section of the main window. Lives here so ⌘, and shortcuts can choose it first.
    var section: RootView.Section? = .dashboard
    /// Whether the search panel is open over the main window.
    var isSearching = false
    /// The search result to show next; taken by the section it belongs to.
    var searchRequest: SearchRequest?
    /// The Settings tab to show next; cleared once shown.
    var requestedSettings: SettingsView.SettingsCategory?
    /// Why a shortcut doesn't work, as an English key for the UI to translate.
    private(set) var shortcutProblems: [Shortcut: String] = [:]
    private(set) var accessibilityGranted = AXIsProcessTrusted()
    /// Set by views that can open windows; stays valid after they are gone.
    @ObservationIgnored var openMainWindow: (() -> Void)?

    @ObservationIgnored private let dictation: DictationController
    @ObservationIgnored private let conference: ConferenceController
    @ObservationIgnored private let files: FileQueueModel
    @ObservationIgnored private var applied: RuntimeSettings?
    @ObservationIgnored private var keyMonitors: [Shortcut: CarbonHotkeyMonitor] = [:]
    @ObservationIgnored private var modifierMonitors: [Shortcut: ModifierTapMonitor] = [:]
    @ObservationIgnored private let middleClick = CGEventHotkeyMonitor()

    init(dictation: DictationController, conference: ConferenceController, files: FileQueueModel) {
        self.dictation = dictation
        self.conference = conference
        self.files = files
        Self.current = self
        for (index, shortcut) in Shortcut.allCases.enumerated() {
            let keys = CarbonHotkeyMonitor(id: UInt32(index + 1)), modifiers = ModifierTapMonitor()
            keyMonitors[shortcut] = keys
            modifierMonitors[shortcut] = modifiers
            modifiers.onEvent = { [weak self] event in self?.fire(shortcut, event) }
            Task { [weak self] in for await event in keys.events { self?.fire(shortcut, event) } }
        }
        Task { [weak self, middleClick] in for await event in middleClick.events { self?.fire(.dictation, event) } }
        observe()
        settingsChanged()
        conference.resumeUnfinished()
    }

    private func observe() {
        func on(_ name: Notification.Name, from center: NotificationCenter = .default,
                _ action: @escaping @MainActor (AppRuntime) -> Void) {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
        }
        on(UserDefaults.didChangeNotification) { $0.settingsChanged() }
        on(.whispCloudKeyChanged) { $0.settingsChanged() }
        on(.whispToggleDictation) { $0.dictation.toggle() }
        on(NSApplication.didBecomeActiveNotification) { $0.checkAccessibility() }
        // While a ShortcutField records, our own registered shortcuts would swallow the very combo
        // being captured (Carbon consumes it before keyDown), so they are all released meanwhile.
        on(.whispHotkeyCaptureBegan) { $0.releaseShortcuts() }
        on(.whispHotkeyCaptureEnded) { $0.applyShortcuts() }
        // Sent when an app's Accessibility access changes; the new state is readable a moment later.
        on(Notification.Name("com.apple.accessibility.api"), from: DistributedNotificationCenter.default()) { runtime in
            Task { try? await Task.sleep(for: .seconds(1)); runtime.checkAccessibility() }
        }
    }

    // MARK: - Settings

    private func settingsChanged() {
        let new = RuntimeSettings.stored, old = applied
        guard new != old else { return }
        applied = new
        if new.shortcuts != old?.shortcuts { applyShortcuts() }
        dictation.commandModeEnabled = new.commandMode
        // Hands-free auto-stop only makes sense for Toggle mode (push-to-talk ends on key release).
        dictation.autoStopOnSilence = new.autoStop && new.shortcuts.mode == .toggle
        if old == nil || new.languages != old?.languages || new.engine != old?.engine || new.trimSilence != old?.trimSilence {
            loadEngine()
        }
    }

    /// Warms the chosen engine so the first dictation is instant. Also the "Retry" after a failure.
    func loadEngine() {
        dictation.options = RuntimeSettings.stored.transcriptionOptions
        dictation.prewarm()
    }

    // MARK: - Shortcuts

    private func fire(_ shortcut: Shortcut, _ event: HotkeyEvent) {
        switch shortcut {
        case .dictation: Task { await dictation.handleHotkey(event) }
        case .meeting:   if event == .toggle { conference.toggle() }
        case .file:      if event == .toggle { pickFiles() }
        }
    }

    private func releaseShortcuts() {
        keyMonitors.values.forEach { $0.stop() }
        modifierMonitors.values.forEach { $0.stop() }
        middleClick.stop()
    }

    private func applyShortcuts() {
        guard let shortcuts = applied?.shortcuts else { return }
        releaseShortcuts()
        shortcutProblems = [:]
        // The dictation shortcut follows the chosen mode; the other two always fire on press.
        if shortcuts.mode == .middleClick {
            do { try middleClick.start(HotkeyBinding(), mode: .middleClick) }
            catch { shortcutProblems[.dictation] = "Allow whisp in System Settings → Privacy & Security → Input Monitoring." }
        } else {
            register(.dictation, shortcuts.dictation, mode: shortcuts.mode, taken: [])
        }
        let dictationKey = shortcuts.mode == .middleClick ? [] : [shortcuts.dictation]
        register(.meeting, shortcuts.meeting, mode: .toggle, taken: dictationKey)
        register(.file, shortcuts.file, mode: .toggle, taken: dictationKey + [shortcuts.meeting])
    }

    private func register(_ shortcut: Shortcut, _ key: RuntimeSettings.Key, mode: HotkeyMode, taken: [RuntimeSettings.Key]) {
        guard !taken.contains(key) else {
            shortcutProblems[shortcut] = "Already used by another whisp shortcut. Choose a different one."
            return
        }
        let modifiers = HotkeyModifiers(rawValue: key.modifiers)
        if key.keyCode < 0 {
            // Carbon can't bind a bare modifier, so a flagsChanged monitor drives it instead.
            modifierMonitors[shortcut]?.start(modifier: modifiers, mode: mode)
            if !accessibilityGranted {
                shortcutProblems[shortcut] = "Works only inside whisp until Accessibility is allowed in System Settings."
            }
        } else {
            do { try keyMonitors[shortcut]?.start(HotkeyBinding(keyCode: UInt16(key.keyCode), modifiers: modifiers), mode: mode) }
            catch { shortcutProblems[shortcut] = "Another app already uses this shortcut. Choose a different one." }
        }
    }

    /// Key monitors installed before access was granted stay deaf, so they are installed again.
    private func checkAccessibility() {
        let granted = AXIsProcessTrusted()
        guard granted != accessibilityGranted else { return }
        accessibilityGranted = granted
        applyShortcuts()
    }

    // MARK: - Window

    func search() {
        show(section ?? .dashboard)
        isSearching = true
    }

    func takeSearchRequest(for source: SearchHit.Source) -> SearchRequest? {
        guard let request = searchRequest, request.hit.source == source else { return nil }
        searchRequest = nil
        return request
    }

    /// Opens Settings on a given tab.
    func showSettings(_ category: SettingsView.SettingsCategory) {
        requestedSettings = category
        show(.settings)
    }

    func show(_ section: RootView.Section) {
        self.section = section
        NSApp.activate(ignoringOtherApps: true)
        openMainWindow?()
    }

    private func pickFiles() {
        FileQueueModel.outsideMainQueue { [self] in
            NSApp.activate(ignoringOtherApps: true)
            if files.pickFiles() { show(.files) }
        }
    }

    // MARK: - Quitting

    /// Saves a running recording and asks about files, whose progress would be lost. Unfinished
    /// meetings need no question: they continue at the next launch.
    func shouldTerminate(systemIsShuttingDown: Bool) -> Bool {
        let unfinished = files.jobs.filter { !$0.isFinished || files.unsavedIDs.contains($0.id) }.count
        if unfinished > 0, !systemIsShuttingDown {
            let alert = NSAlert()
            alert.messageText = L10n.text("Files are still being transcribed")
            alert.informativeText = L10n.text("If you quit now, you'll have to add them again.")
            alert.addButton(withTitle: L10n.text("Keep Working"))
            alert.addButton(withTitle: L10n.text("Quit Anyway"))
            if alert.runModal() == .alertFirstButtonReturn { return false }
        }
        conference.prepareForTermination()
        return true
    }
}
