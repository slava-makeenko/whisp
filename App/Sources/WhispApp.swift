import SwiftUI
import SwiftData
import AppKit
import WhispCore
import WhispAudio
import WhispASR
import WhispInput
import WhispPlatform
import WhispLLM
import UniformTypeIdentifiers

@main
struct WhispApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var controller: DictationController
    @State private var fileQueueModel: FileQueueModel
    @State private var conferenceController: ConferenceController
    @State private var echoCleaningStore = EchoCleaningStore()
    @State private var modelStore = LocalModelStore()
    @State private var onboarding = OnboardingModel(permissions: SystemPermissions())
    @StateObject private var updaterController = UpdaterController()
    @State private var runtime: AppRuntime
    @State private var summaryStore = SummaryStore()
    @AppStorage("didOnboard") private var didOnboard = false
    @AppStorage("appLanguage") private var appLanguage = "system"
    @AppStorage("colorScheme") private var colorSchemeRaw = "system"
    private var preferredScheme: ColorScheme? {
        switch colorSchemeRaw { case "light": .light; case "dark": .dark; default: nil }
    }
    private let container: ModelContainer
    private let notchRecorder = NotchRecorderController()
    private let contextProvider = WorkspaceContextProvider()
    // Held as properties so they stay alive during async playback.
    // NSSound(named:) returns a shared cached instance — calling stop() before play()
    // resets it so the sound fires reliably every time (not just every other time).
    private let soundStart: NSSound? = NSSound(named: "Pop")
    private let soundStop: NSSound? = NSSound(named: "Bottle")
    private let powerMode: PowerModeManager
    private let historyStore: HistoryStore
    private let metricsStore: MetricsStore
    private let dictionaryStore: DictionaryStore

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: ThemePalette.storageKey) == nil {
            let palette = ThemePalette.migrated(themePalette: nil, legacyAccent: defaults.string(forKey: "accentColor"))
            defaults.set(palette.rawValue, forKey: ThemePalette.storageKey)
        }
        defaults.removeObject(forKey: "accentColor")
        defaults.removeObject(forKey: "fontStyle")

        do {
            container = try PersistenceController.makeContainer()
        } catch {
            Self.reportBrokenStore(error)
        }
        if UserDefaults.standard.object(forKey: "firstLaunch") == nil {
            UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: "firstLaunch")
        }
        let historyStore = HistoryStore(modelContainer: container)
        let metricsStore = MetricsStore(modelContainer: container)
        let dictionaryStore = DictionaryStore(modelContainer: container)
        self.historyStore = historyStore
        self.metricsStore = metricsStore
        self.dictionaryStore = dictionaryStore

        let pipeline = TextPipeline(dictionary: dictionaryStore)
        let target = DictationTarget()

        var microphone: any AudioCapturer = AVAudioEngineCapturer()
        #if DEBUG
        if let path = defaults.string(forKey: "debugDictationAudio") { microphone = DebugDictationCapturer(source: URL(fileURLWithPath: path)) }
        #endif

        // Composition root: wire concrete implementations into the orchestrator.
        let controller = DictationController(
            capturer: microphone,
            router: TranscriptionBackends.makeRouter(),
            injector: AccessibilityTextInjector(),
            media: NoOpMediaController(),
            vad: EnergyVAD(),
            onSessionComplete: { record in
                do {
                    try await historyStore.add(text: record.text, durationMs: record.durationMs,
                                               backend: record.backend, appBundleID: target.bundleID)
                } catch {
                    Log.asr.error("saving a dictation failed: \(String(describing: error), privacy: .public)")
                    Feedback.shared.announce(L10n.text("Couldn't save the dictation to History. Check free disk space."))
                }
                try? await metricsStore.record(text: record.text, durationMs: record.durationMs)
            },
            textPostProcessor: { await pipeline.dictation($0, targetBundleID: target.bundleID) },
            vocabularyProvider: { (try? await dictionaryStore.vocabulary()) ?? [] },
            commandProcessor: { command, selection in await pipeline.edit(selection, instruction: command) },
            onCue: { [soundStart, soundStop] cue in
                if cue == .start { target.bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
                guard UserDefaults.standard.object(forKey: "playSoundCues") as? Bool ?? true else { return }
                let sound = cue == .start ? soundStart : soundStop
                let outputUID = UserDefaults.standard.string(forKey: "audioOutputDeviceUID") ?? ""
                sound?.playbackDeviceIdentifier = outputUID.isEmpty ? nil : outputUID
                sound?.volume = 0.5
                sound?.stop()   // reset so play() always fires, even if previous instance hasn't finished
                sound?.play()
            },
            onNotice: { notice in
                switch notice {
                case .noSpeech:          Feedback.shared.announce(L10n.text("No speech was heard. Nothing was inserted."))
                case .copiedToClipboard: Feedback.shared.announce(L10n.text("Copied. Press ⌘V to paste it."), .success)
                case .insertionFailed:   Feedback.shared.announce(L10n.text("Couldn't insert the text. You'll find it in History."))
                case .stillPreparing:    Feedback.shared.announce(L10n.text("The speech engine is still loading. Try again in a moment."))
                case .commandFailed:     break   // the pipeline has already said why
                }
            })
        _controller = State(initialValue: controller)
        let fileQueueModel = FileQueueModel(
            queue: TranscriptionQueue(
                router: TranscriptionBackends.makeRouter(),
                options: { RuntimeSettings.stored.transcriptionOptions },
                textPostProcessor: { await pipeline.file($0) },
                turnPostProcessor: { await pipeline.correct($0) }))
        // Consume the queue from app launch, not from a window `.task` (see FileQueueModel.start).
        fileQueueModel.modelContainer = container
        fileQueueModel.start()
        _fileQueueModel = State(initialValue: fileQueueModel)

        // Power Mode applies the active profile's locale to the next dictation session.
        // Profiles start empty; the management UI is a later refinement.
        powerMode = PowerModeManager(profiles: []) { [weak controller] profile in
            controller?.preferredOptions = profile.flatMap { active in
                active.locale.map { TranscriptionOptions(languages: [Locale(identifier: $0)]) }
            }
        }

        // Conference Mode: its own controller, sharing the data store and the notch indicator.
        var meetingCapturer: any ConferenceCapturing = ConferenceCapturer()
        var microphoneAllowed: @MainActor () async -> Bool = { await AVAudioEngineCapturer.microphoneAllowed() }
        #if DEBUG
        if let path = defaults.string(forKey: "debugMeetingAudio") {   // records from a file: no devices, no permissions
            meetingCapturer = DebugMeetingCapturer(source: URL(fileURLWithPath: path))
            microphoneAllowed = { true }
        }
        #endif
        let conferenceController = ConferenceController(container: container, capturer: meetingCapturer,
                                                        microphoneAllowed: microphoneAllowed,
                                                        correct: { await pipeline.correct($0) })
        _conferenceController = State(initialValue: conferenceController)

        // Always-on notch pill, driven straight off the controllers (not a window's .onChange), so it
        // shows even when whisp runs in the background with its window closed.
        notchRecorder.attach(dictation: controller, conference: conferenceController, files: fileQueueModel)
        _runtime = State(initialValue: AppRuntime(dictation: controller, conference: conferenceController, files: fileQueueModel))
    }

    /// Without its database whisp can't keep anything, so it explains and quits instead of crashing.
    private static func reportBrokenStore(_ error: Error) -> Never {
        Log.asr.fault("data store failed to open: \(String(describing: error), privacy: .public)")
        _ = NSApplication.shared
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.text("whisp can't open its data")
        alert.informativeText = L10n.text("Your recordings are still on this Mac. Check free disk space and restart whisp.") + "\n\n" + error.localizedDescription
        alert.addButton(withTitle: L10n.text("Quit"))
        alert.addButton(withTitle: L10n.text("Show Data in Finder"))
        if alert.runModal() == .alertSecondButtonReturn, let folder = try? AppConstants.applicationSupportDirectory() {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
        exit(1)
    }

    /// Interface language for the SwiftUI scenes. "system" follows macOS; otherwise force en/ru so the
    /// String Catalog resolves that language live (no restart needed).
    private var appLocale: Locale {
        switch appLanguage {
        case "ru": Locale(identifier: "ru")
        case "en": Locale(identifier: "en")
        default:   Locale.autoupdatingCurrent
        }
    }

    @ViewBuilder private var baseRoot: some View {
        RootView(selection: $runtime.section)
            .environment(runtime)
            .environment(summaryStore)
            .environmentObject(updaterController)
            .environment(controller)
            .environment(conferenceController)
            .environment(echoCleaningStore)
            .environment(fileQueueModel)
            .environment(modelStore)
            .environment(\.locale, appLocale)
            .modelContainer(container)
            .task { await startContext() }
            .sheet(isPresented: .init(get: { !didOnboard }, set: { if !$0 { didOnboard = true } })) {
                OnboardingView { didOnboard = true }
                    .environment(onboarding)
                    .environment(\.locale, appLocale)   // sheets don't inherit it
            }
    }

    var body: some Scene {
        Window("whisp", id: "main") {
            baseRoot
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updaterController.checkForUpdates() }
                    .disabled(!updaterController.canCheckForUpdates)
            }
            CommandGroup(replacing: .appSettings) {
                OpenSettingsButton(runtime: runtime)
            }
            CommandGroup(replacing: .help) {
                OpenHelpButton()
            }
        }

        Window("whisp Help", id: "help") {
            HelpView()
                .environment(\.locale, appLocale)
                .tint(Theme.accent)
                .preferredColorScheme(preferredScheme)
        }
        .defaultSize(width: 720, height: 560)

        MenuBarExtra("whisp", image: "MenuBarIcon") {
            MenuBarContent()
                .environment(controller)
                .environment(conferenceController)
                .environment(\.locale, appLocale)
        }
        .menuBarExtraStyle(.menu)
    }

    private func startContext() async {
        contextProvider.start()
        for await context in contextProvider.changes {
            powerMode.update(context)
        }
    }
}

private struct OpenSettingsButton: View {
    let runtime: AppRuntime
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…") {
            runtime.section = .settings
            openWindow(id: "main")
        }
        .keyboardShortcut(",")
    }
}

private struct OpenHelpButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("whisp Help") {
            openWindow(id: "help")
        }
    }
}

private struct MenuBarContent: View {
    @Environment(DictationController.self) private var controller
    @Environment(ConferenceController.self) private var conference
    @Environment(\.openWindow) private var openWindow
    @AppStorage("dictationLanguages") private var dictationLanguages = "en-US"
    @AppStorage("enhancementStyle") private var enhancementStyle = "auto"

    var body: some View {
        Button("Open whisp Window") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button(LocalizedStringKey(controller.state.isCapturing ? "Stop Dictation" : "Start Dictation")) {
            controller.toggle()
        }
        .disabled(controller.state.isProcessing)
        Menu("Language") {
            ForEach(DictationLanguage.all) { language in
                Toggle(language.name, isOn: Binding(
                    get: { DictationLanguage.selectedIDs(dictationLanguages).contains(language.id) },
                    set: { _ in dictationLanguages = DictationLanguage.toggle(language.id, in: dictationLanguages) }))
            }
        }
        Menu("Mode") {
            ForEach(EnhancementStyle.allCases) { style in
                Toggle(LocalizedStringKey(style.name), isOn: Binding(
                    get: { enhancementStyle == style.rawValue },
                    set: { if $0 { enhancementStyle = style.rawValue } }))
            }
        }
        if !controller.liveText.isEmpty {
            Text(controller.liveText).lineLimit(1)
        }
        Divider()
        Button(LocalizedStringKey(conference.isRecording ? "Stop Meeting Recording" : "Start Meeting Recording")) {
            conference.toggle()
        }
        if conference.isRecording {
            Button(LocalizedStringKey(conference.micMuted ? "Unmute microphone" : "Mute microphone")) {
                conference.toggleMute()
            }
        }
        Divider()
        Button("Quit whisp") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

/// The app being dictated into, remembered at the start: by the end another one may be in front.
@MainActor
private final class DictationTarget { var bundleID: String? }

extension DictationController.State {
    var isCapturing: Bool { self == .preparing || self == .recording }
    var isProcessing: Bool { self == .transcribing || self == .formatting || self == .injecting }
}

/// Brings the app and its window forward on launch and on Dock-icon reopen — otherwise the
/// window can open behind Xcode (you'd see only the menu-bar icon).
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var backgroundActivity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Dictation happens while another app is focused, so whisp is in the background. Hold a
        // user-initiated activity to keep App Nap from throttling capture, the notch animation, and
        // text injection when we're not frontmost.
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Background dictation")
    }

    /// Closing the window (red ✕) must NOT quit whisp — it keeps running in the background with the
    /// menu-bar icon and the global hotkey live. Reopen via the menu bar or the Dock icon.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return true   // reopens the window on Dock-icon click
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Logging out or shutting down carries a reason; a question then would hold up the whole Mac.
        let reason = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        return AppRuntime.current?.shouldTerminate(systemIsShuttingDown: reason != nil) == false ? .terminateCancel : .terminateNow
    }
}
