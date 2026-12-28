import SwiftUI
import SwiftData
import AppKit
import UniformTypeIdentifiers
import WhispCore
import WhispPlatform
import WhispInput
import WhispLLM
import WhispASR

/// The Settings section of the main window: a tab per category, each a card form.
struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var updater: UpdaterController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow
    @Query(sort: \DictionaryEntry.term) private var entries: [DictionaryEntry]
    @State private var newTerm = ""
    @State private var newReplacement = ""
    @SceneStorage("settingsCategory") private var category: SettingsCategory = .general

    @AppStorage("dictationLanguages") private var dictationLanguages = "en-US"
    @AppStorage("enhancementStyle") private var enhancementStyle = "auto"
    @AppStorage("commandModeEnabled") private var commandModeEnabled = false
    @AppStorage("appLanguage") private var appLanguage = "system"
    @AppStorage(ThemePalette.storageKey) private var themePalette = ThemePalette.default.rawValue
    @AppStorage("colorScheme") private var colorSchemeRaw = "system"
    @AppStorage("enhancementProvider") private var enhancementProviderID = "openai"
    @AppStorage("enhancementModel") private var enhancementModel = ""
    @AppStorage("enhancementPrompt") private var enhancementPrompt = "Clean up grammar and punctuation."
    @AppStorage("firstLaunch") private var firstLaunch = Date.now.timeIntervalSince1970
    @AppStorage("hotkeyKeyCode") private var hotkeyKeyCode = 49
    @AppStorage("hotkeyModifiers") private var hotkeyModifiers = HotkeyModifiers.option.rawValue
    @AppStorage("hotkeyMode") private var hotkeyMode = HotkeyMode.toggle
    @AppStorage("conferenceHotkeyKeyCode") private var conferenceHotkeyKeyCode = 49
    @AppStorage("conferenceHotkeyModifiers") private var conferenceHotkeyModifiers = HotkeyModifiers([.control, .option]).rawValue
    @AppStorage("filePickerHotkeyKeyCode") private var filePickerHotkeyKeyCode = 31
    @AppStorage("filePickerHotkeyModifiers") private var filePickerHotkeyModifiers = HotkeyModifiers([.command, .option]).rawValue
    @AppStorage("trimSilence") private var trimSilence = true
    @AppStorage("autoStopOnSilence") private var autoStopOnSilence = false
    @AppStorage("playSoundCues") private var playSoundCues = true
    @AppStorage("transcriptionEngine") private var transcriptionEngine = "auto"
    @AppStorage("audioInputDeviceUID") private var audioInputDeviceUID = ""
    @AppStorage("audioOutputDeviceUID") private var audioOutputDeviceUID = ""
    @AppStorage("forceLocalEnhancement") private var forceLocalEnhancement = false
    @AppStorage("conferenceMode") private var conferenceMode = "duo"
    @AppStorage("didOnboard") private var didOnboard = false
    @State private var audioDevices = AudioDevicesModel()
    @State private var micLevel = MicLevelMonitor()
    @State private var apiKey = ""
    @State private var licenseKey = ""
    @State private var testing = false
    @State private var testMessage: String?
    @State private var testOK = false
    @State private var customModelMode = false

    private let keychain = KeychainSecretStore()
    private var enhancementProvider: EnhancementProvider { EnhancementProvider(rawValue: enhancementProviderID) ?? .openAI }

    enum SettingsCategory: String, CaseIterable, Identifiable {
        case general, audio, appearance, ai, dictionary, data
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .general:    "General"
            case .audio:      "Audio"
            case .appearance: "Appearance"
            case .ai:         "AI"
            case .dictionary: "Dictionary"
            case .data:       "Data"
            }
        }
        var symbol: String {
            switch self {
            case .general:    "slider.horizontal.3"
            case .audio:      "waveform"
            case .appearance: "paintbrush"
            case .ai:         "sparkles"
            case .dictionary: "character.book.closed"
            case .data:       "lock.shield"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Rectangle().fill(Theme.hairline).frame(height: 1)
            content(for: category)
                .formStyle(.cards)
        }
        .background(Theme.windowBG)
        .onAppear {
            apiKey = ((try? keychain.get(enhancementProvider.secretKey)) ?? nil) ?? ""
            licenseKey = ((try? keychain.get(.licenseKey)) ?? nil) ?? ""
            if enhancementModel.isEmpty { enhancementModel = enhancementProvider.defaultModel }
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsCategory.allCases) { item in
                let selected = category == item
                Button { category = item } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.symbol).font(.title2).frame(height: 22)
                        Text(item.title).font(.callout.weight(selected ? .semibold : .regular))
                    }
                    .foregroundStyle(selected ? Theme.accent : Theme.secondaryText)
                    .frame(width: 86, height: 54)
                    .background(Theme.accent.opacity(selected ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Content

    @ViewBuilder private func content(for category: SettingsCategory) -> some View {
        switch category {
        case .general:    generalContent
        case .audio:      audioContent
        case .appearance: appearanceContent
        case .ai:         aiContent
        case .dictionary: dictionaryContent
        case .data:       dataContent
        }
    }

    private var audioContent: some View {
        Form {
            Section {
                // Verify: check menu Picker selected values with a forced light/dark scheme on macOS 26.
                Picker(selection: $audioInputDeviceUID) {
                    ForEach(deviceOptions(audioDevices.inputs,
                                          defaultName: audioDevices.defaultInputName,
                                          selected: audioInputDeviceUID), id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                } label: {
                    Text("Microphone")
                    Text("Input device whisp records from (dictation & meetings).")
                }
                .pickerStyle(.menu)
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack {
                            if micLevel.running { MicLevelMeter(level: micLevel.level) }
                            Button(micLevel.running ? "Stop test" : "Test microphone") {
                                if micLevel.running { micLevel.stop() } else { micLevel.start() }
                            }
                            .buttonStyle(.whisp(.prominent))
                        }
                        if let error = micLevel.errorMessage {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                    }
                } label: {
                    Text("Input level")
                    Text("Test the microphone for 10 seconds. Off until you start the test.")
                }
                Picker(selection: $audioOutputDeviceUID) {
                    ForEach(deviceOptions(audioDevices.outputs,
                                          defaultName: audioDevices.defaultOutputName,
                                          selected: audioOutputDeviceUID), id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                } label: {
                    Text("Output")
                    Text("Where whisp plays its start / stop sound cues.")
                }
                .pickerStyle(.menu)
            } footer: {
                Text("System Default follows macOS — the active device is shown in the menu. Picking a specific device affects whisp only, not the system.")
            }

            Section {
                ForEach(ConferenceMode.allCases) { mode in
                    Button { conferenceMode = mode.rawValue } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: conferenceMode == mode.rawValue ? "largecircle.fill.circle" : "circle")
                                .font(.title3)
                                .foregroundStyle(conferenceMode == mode.rawValue ? Theme.accent : Theme.secondaryText)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(mode.title).font(.headline).foregroundStyle(.primary)
                                Text(mode.hint).font(.callout).foregroundStyle(Theme.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Meeting transcription")
            } footer: {
                Text("Applies to the next meeting you transcribe. Switching to Speakers downloads small on-device diarization models the first time.")
            }
        }
        .onAppear { audioDevices.start() }
        .onDisappear { audioDevices.stop(); micLevel.stop() }
        .onChange(of: audioInputDeviceUID) { _, _ in micLevel.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            micLevel.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
            micLevel.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in
            micLevel.stop()
        }
    }

    /// `[(uid, name)]` for the device menu: a "System Default" row (showing the live default device),
    /// the connected devices, and — if the chosen device is unplugged — a placeholder so it still shows.
    private func deviceOptions(_ devices: [AudioDeviceInfo], defaultName: String, selected: String) -> [(String, LocalizedStringKey)] {
        var options: [(String, LocalizedStringKey)] = [("", defaultName.isEmpty ? "System Default" : "System Default — \(defaultName)")]
        options += devices.map { ($0.uid, LocalizedStringKey($0.name)) }
        if !selected.isEmpty, !devices.contains(where: { $0.uid == selected }) {
            options.append((selected, "Selected device (disconnected)"))
        }
        return options
    }

    private var generalContent: some View {
        Form {
            Section {
                Picker(selection: $hotkeyMode) {
                    ForEach(HotkeyMode.allCases, id: \.self) { mode in
                        Text(LocalizedStringKey(modeName(mode))).tag(mode)
                    }
                } label: {
                    Text("Mode")
                    Text("How the dictation hotkey behaves.")
                }
                .pickerStyle(.menu)
                if hotkeyMode != .middleClick {
                    LabeledContent {
                        ShortcutField(keyCode: $hotkeyKeyCode, modifiers: $hotkeyModifiers)
                    } label: {
                        Text("Shortcut")
                        Text("Or tap a single modifier (🌐 ⌃ ⌥ ⌘).")
                    }
                }
                LabeledContent {
                    ShortcutField(keyCode: $conferenceHotkeyKeyCode, modifiers: $conferenceHotkeyModifiers)
                } label: {
                    Text("Meeting hotkey")
                    Text("Start/stop recording a meeting (mic + system audio).")
                }
                LabeledContent {
                    ShortcutField(keyCode: $filePickerHotkeyKeyCode, modifiers: $filePickerHotkeyModifiers)
                } label: {
                    Text("Attach file hotkey")
                    Text("Open Finder to pick an audio/video file to transcribe.")
                }
                Picker(selection: $transcriptionEngine) {
                    Text("Auto (best available)").tag("auto")
                    Text("Parakeet").tag(TranscriptionBackendID.fluidAudioParakeet.rawValue)
                    Text("WhisperKit").tag(TranscriptionBackendID.whisper.rawValue)
                    Text("whisper.cpp").tag(TranscriptionBackendID.whisperCpp.rawValue)
                } label: {
                    Text("Engine")
                    Text("On-device speech-recognition model.")
                }
                .pickerStyle(.menu)
                LabeledContent {
                    languagesMenu
                } label: {
                    Text("Languages")
                    Text("Recognized dictation languages.")
                }
            }
            Section {
                Toggle(isOn: $trimSilence) {
                    Text("Trim silence")
                    Text("Sends only speech to the model, skipping pauses and noise.")
                }
                Toggle(isOn: $autoStopOnSilence) {
                    Text("Stop on silence")
                    Text("In Toggle mode, ends dictation automatically after a natural pause.")
                }
                Toggle(isOn: $playSoundCues) {
                    Text("Sound on start / stop")
                    Text("Plays a short cue when recording begins and ends.")
                }
            }
            Section {
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 6) {
                        Button("Check for Updates…") {
                            updater.checkForUpdates()
                        }
                        .buttonStyle(.whisp())
                        .disabled(!updater.canCheckForUpdates)

                        if let message = updater.status.settingsMessage {
                            Text(message)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 220, alignment: .trailing)
                        }
                    }
                } label: {
                    Text("Updates")
                    Text("Check for a new whisp release and follow Sparkle's install prompt.")
                }
            }
        }
    }

    private var languagesMenu: some View {
        Menu {
            ForEach(DictationLanguage.all) { language in
                Toggle(language.name, isOn: Binding(
                    get: { DictationLanguage.selectedIDs(dictationLanguages).contains(language.id) },
                    set: { _ in dictationLanguages = DictationLanguage.toggle(language.id, in: dictationLanguages) }))
            }
        } label: {
            HStack(spacing: 8) {
                Text(DictationLanguage.summary(dictationLanguages))
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var appearanceContent: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(ThemePalette.allCases) { palette in
                        let tokens = palette.tokens(dark: colorScheme == .dark)
                        let selected = themePalette == palette.rawValue
                        Button { themePalette = palette.rawValue } label: {
                            VStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(themeColor(tokens.window))
                                    .overlay {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Capsule()
                                                .fill(themeColor(tokens.accent))
                                                .frame(width: 32, height: 5)
                                            Capsule()
                                                .fill(themeColor(tokens.muted))
                                                .frame(height: 3)
                                            Capsule()
                                                .fill(themeColor(tokens.muted))
                                                .frame(width: 48, height: 3)
                                        }
                                        .padding(10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(themeColor(tokens.surface), in: RoundedRectangle(cornerRadius: 5))
                                        .padding(10)
                                    }
                                    .frame(width: 120, height: 76)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8)
                                            .strokeBorder(themeColor(tokens.accent), lineWidth: selected ? 2 : 0)
                                    }
                                    .overlay(alignment: .topTrailing) {
                                        if selected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(themeColor(tokens.onAccent), themeColor(tokens.accent))
                                                .padding(5)
                                        }
                                    }
                                Text(palette.displayName)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(palette.displayName)
                        .accessibilityLabel(palette.displayName)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            } header: {
                Text("Theme")
            } footer: {
                Text("Used across the app.")
            }
            Section("Appearance") {
                LabeledContent {
                    CapsuleSegments(options: [("light", "Light"), ("dark", "Dark"), ("system", "Match Mac")],
                                    selection: $colorSchemeRaw)
                } label: {
                    Text("Color scheme")
                    Text("Light, dark, or follow the system.")
                }
                Picker(selection: $appLanguage) {
                    Text("System").tag("system")
                    Text("English").tag("en")
                    Text("Русский").tag("ru")
                } label: {
                    Text("App language")
                    Text("Interface language. \"System\" follows macOS.")
                }
                .pickerStyle(.menu)
            }
        }
    }

    private func themeColor(_ value: UInt32) -> Color {
        Color(.sRGB, red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255, opacity: 1)
    }

    private var currentStyle: EnhancementStyle { EnhancementStyle(rawValue: enhancementStyle) ?? .auto }

    /// Cloud enhancement is "Active" only when the selected provider has a key AND the user hasn't
    /// switched to Local. Otherwise everything runs on-device.
    private var cloudActive: Bool { !apiKey.isEmpty && !forceLocalEnhancement }

    private var aiContent: some View {
        Form {
            // Status + local cleanup
            Section {
                LabeledContent {
                    CapsuleSegments(options: [(true, "Local"), (false, "Cloud")],
                                    selection: Binding(get: { forceLocalEnhancement || apiKey.isEmpty },
                                                       set: { forceLocalEnhancement = $0 }))
                        .disabled(apiKey.isEmpty)
                } label: {
                    Text("Enhancement")
                    if apiKey.isEmpty { Text("Add an API key to use Cloud") }
                }
                LabeledContent {
                    if cloudActive {
                        Label("Active", systemImage: "checkmark.circle.fill")
                            .font(.body.weight(.medium)).foregroundStyle(.green)
                    } else {
                        Label("Local", systemImage: "checkmark.shield.fill")
                            .font(.body.weight(.medium)).foregroundStyle(.secondary)
                    }
                } label: {
                    Text("Text enhancement")
                    if cloudActive {
                        Text("Active — \(enhancementProvider.displayName) rewrites your transcribed text. Audio never leaves your Mac.")
                    } else {
                        Text("Local — whisp cleans up dictation on-device. Add a cloud key below for smarter formatting.")
                    }
                }
                if !cloudActive {
                    Toggle(isOn: Binding(
                        get: { currentStyle != .raw },
                        set: { enhancementStyle = $0 ? "cleanUp" : "raw" })) {
                        Text("Clean up dictation")
                        Text("Remove filler words and fix punctuation on-device.")
                    }
                }
            }

            // Cloud enhancement (optional) — extra rows appear only once a key is connected.
            Section {
                Picker(selection: $enhancementProviderID) {
                    ForEach(EnhancementProvider.allCases) { provider in
                        Text(LocalizedStringKey(provider.displayName)).tag(provider.rawValue)
                    }
                } label: {
                    Text("Cloud provider")
                    Text("Optional. Pick a provider and add its key to enable LLM formatting.")
                }
                .pickerStyle(.menu)
                LabeledContent {
                    HStack(spacing: 8) {
                        SecureField("\(enhancementProvider.displayName) key", text: $apiKey)
                            .onChange(of: apiKey) { _, value in
                                try? keychain.set(value.isEmpty ? nil : value, for: enhancementProvider.secretKey)
                                NotificationCenter.default.post(name: .whispCloudKeyChanged, object: nil)
                                testMessage = nil; testOK = false   // stale result no longer applies
                            }
                            .cardField(width: 190)
                        Button("Test") { Task { await testKey() } }
                            .buttonStyle(.whisp(.prominent))
                            .disabled(apiKey.isEmpty || testing)
                        if testing {
                            ProgressView().controlSize(.small)
                        } else if testMessage != nil {
                            Image(systemName: testOK ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.title2)
                                .foregroundStyle(testOK ? .green : .red)
                        }
                    }
                } label: {
                    Text("API key")
                    if let testMessage {
                        Text(LocalizedStringKey(testMessage))
                    }
                }
                if !apiKey.isEmpty {
                    Picker(selection: modelPickerBinding) {
                        ForEach(enhancementProvider.models, id: \.self) { model in
                            Text(LocalizedStringKey(model)).tag(model)
                        }
                        Text("Custom…").tag("__custom__")
                    } label: {
                        Text("Model")
                    }
                    .pickerStyle(.menu)
                    if showCustomModelField {
                        LabeledContent {
                            TextField("", text: $enhancementModel).cardField(width: 200)
                        } label: {
                            Text("Model id")
                        }
                    }
                }
                if cloudActive {
                    Picker(selection: $enhancementStyle) {
                        ForEach(EnhancementStyle.allCases) { style in
                            Text(LocalizedStringKey(style.name)).tag(style.rawValue)
                        }
                    } label: {
                        Text("Formatting")
                        Text("How the model rewrites your dictation.")
                    }
                    .pickerStyle(.menu)
                    if currentStyle == .custom {
                        LabeledContent {
                            TextField("", text: $enhancementPrompt, axis: .vertical)
                                .cardField(width: 240)
                        } label: {
                            Text("Custom prompt")
                        }
                    }
                }
            }

            // Command Mode needs the cloud LLM — only shown when it can actually run.
            if cloudActive {
                Section {
                    Toggle(isOn: $commandModeEnabled) {
                        Text("Command Mode")
                        Text("Select text in any app, dictate an instruction — whisp replaces it with the AI-edited result.")
                    }
                }
            }
        }
        .onChange(of: enhancementProviderID) { _, _ in
            apiKey = ((try? keychain.get(enhancementProvider.secretKey)) ?? nil) ?? ""
            enhancementModel = enhancementProvider.defaultModel
            customModelMode = false
            testMessage = nil
        }
    }

    private var dictionaryContent: some View {
        Form {
            Section {
                if entries.isEmpty {
                    Text("No terms yet — add one below to auto-replace it in transcriptions.")
                        .foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    HStack(spacing: 10) {
                        Text(entry.term)
                        Image(systemName: "arrow.right").font(.subheadline).foregroundStyle(.secondary)
                        Text(entry.replacement.isEmpty ? "—" : entry.replacement).foregroundStyle(.secondary)
                        Spacer()
                        Button("Delete", systemImage: "trash") { deleteEntry(entry) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.whisp(.icon))
                    }
                }
                HStack(spacing: 8) {
                    TextField("Term", text: $newTerm).cardField(width: 200)
                    TextField("Replacement", text: $newReplacement).cardField(width: 200)
                    Button("Add", action: addEntry).buttonStyle(.whisp(.prominent)).disabled(newTerm.isEmpty)
                }
            }
        }
    }

    private var dataContent: some View {
        Form {
            Section {
                LabeledContent {
                    Button("Show again") {
                        openWindow(id: "main")
                        NSApp.activate(ignoringOtherApps: true)
                        didOnboard = false
                    }.buttonStyle(.whisp())
                } label: {
                    Text("Welcome guide")
                    Text("Replay the onboarding — permissions, mic check, and a tour of the features.")
                }
            }
            Section {
                LabeledContent {
                    Button("Export…", action: exportSettings).buttonStyle(.whisp())
                } label: {
                    Text("Export settings")
                    Text("Save your preferences to a file. API keys and the license are never exported.")
                }
                LabeledContent {
                    Button("Import…", action: importSettings).buttonStyle(.whisp())
                } label: {
                    Text("Import settings")
                }
            }
            Section {
                LabeledContent {
                    Button("Activate") {
                        try? keychain.set(licenseKey.isEmpty ? nil : licenseKey, for: .licenseKey)
                    }
                    .buttonStyle(.whisp(.prominent)).disabled(licenseKey.isEmpty)
                } label: {
                    Text("License")
                    Text(licenseLabel)
                }
                LabeledContent {
                    SecureField("", text: $licenseKey).cardField(width: 220)
                } label: {
                    Text("License key")
                }
            }
        }
    }

    // MARK: - Logic

    private func modeName(_ mode: HotkeyMode) -> String {
        switch mode {
        case .toggle:      "Toggle"
        case .pushToTalk:  "Push-to-Talk"
        case .hybridHold:  "Hybrid (double-tap = toggle, hold = talk)"
        case .middleClick: "Middle Mouse Button"
        }
    }

    private var isCustomModel: Bool { !enhancementProvider.models.contains(enhancementModel) }
    private var showCustomModelField: Bool { customModelMode || isCustomModel }

    private var modelPickerBinding: Binding<String> {
        Binding(
            get: { (customModelMode || isCustomModel) ? "__custom__" : enhancementModel },
            set: { value in
                if value == "__custom__" { customModelMode = true }
                else { customModelMode = false; enhancementModel = value }
            })
    }

    @MainActor
    private func testKey() async {
        testing = true
        testMessage = nil
        defer { testing = false }
        do {
            _ = try await URLSessionLLMEnhancer(apiKey: apiKey)
                .enhance("ping", prompt: "Reply with OK.",
                         provider: enhancementProvider.llmProvider(model: enhancementModel))
            testOK = true
            testMessage = "Key works"
        } catch let error as LLMError {
            testOK = false
            switch error {
            case .badResponse(404):
                testMessage = "Model or endpoint not found (HTTP 404). Check the Model selection; the provider may have retired it."
            case .badResponse(401):
                testMessage = "API key rejected (HTTP 401). Check your key."
            case .badResponse(let code): testMessage = "HTTP \(code)"
            case .emptyResponse:         testMessage = "Empty response"
            }
        } catch {
            testOK = false
            testMessage = error.localizedDescription
        }
    }

    private var licenseState: LicenseState {
        LicenseEvaluator.evaluate(firstLaunch: Date(timeIntervalSince1970: firstLaunch),
                                  licenseKey: licenseKey.isEmpty ? nil : licenseKey)
    }

    private var licenseLabel: LocalizedStringKey {
        switch licenseState {
        case .trial(let days): "Trial — \(days) days left"
        case .licensed:        "Licensed"
        case .expired:         "Trial expired"
        }
    }

    private func addEntry() {
        modelContext.insert(DictionaryEntry(term: newTerm, replacement: newReplacement))
        try? modelContext.save()
        newTerm = ""
        newReplacement = ""
    }

    private func deleteEntry(_ entry: DictionaryEntry) {
        modelContext.delete(entry)
        try? modelContext.save()
    }

    private func exportSettings() {
        let backup = SettingsBackup(enhancementEnabled: currentStyle != .raw, defaultPrompt: enhancementPrompt)
        guard let data = try? backup.exportJSON() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "whisp-settings.json"
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url { try? data.write(to: url) }
    }

    private func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              let backup = try? SettingsBackup.from(data) else { return }
        enhancementStyle = backup.enhancementEnabled ? "auto" : "raw"
        enhancementPrompt = backup.defaultPrompt
    }
}

// MARK: - Microphone level meter

/// Segmented input-level meter: lit segments track the live 0…1 level (accent → orange near the top).
private struct MicLevelMeter: View {
    let level: Float
    private let segments = 14

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<segments, id: \.self) { i in
                let threshold = Float(i + 1) / Float(segments)
                let lit = level >= threshold
                Capsule()
                    // Unlit segments keep a faint visible track so the meter shows even in silence.
                    .fill(lit ? (threshold > 0.85 ? Color.orange : Theme.accent)
                              : Theme.primaryText.opacity(0.12))
                    .frame(width: 6, height: 16)
            }
        }
        .animation(.easeOut(duration: 0.08), value: level)
        .help("Live microphone input level")
    }
}
