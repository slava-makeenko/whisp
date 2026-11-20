import SwiftUI
import SwiftData
import AppKit
import ApplicationServices
import WhispCore
import WhispASR
import WhispInput
import WhispPlatform

struct DashboardView: View {
    @Environment(DictationController.self) private var controller
    @Environment(FileQueueModel.self) private var fileQueue
    @Query(sort: \SessionMetric.date, order: .reverse) private var metrics: [SessionMetric]
    @Query(sort: \Transcription.createdAt, order: .reverse) private var transcriptions: [Transcription]

    @AppStorage("hotkeyKeyCode") private var hotkeyKeyCode = 49
    @AppStorage("hotkeyModifiers") private var hotkeyModifiers = HotkeyModifiers.option.rawValue
    @AppStorage("hotkeyMode") private var hotkeyMode = HotkeyMode.toggle
    @AppStorage("transcriptionEngine") private var transcriptionEngine = "auto"
    @AppStorage("dictationLanguages") private var dictationLanguages = "en-US"
    @AppStorage("enhancementStyle") private var enhancementStyle = "auto"
    @AppStorage("enhancementProvider") private var enhancementProviderID = "openai"
    @AppStorage("forceLocalEnhancement") private var forceLocalEnhancement = false

    @State private var dropTargeted = false
    @State private var axTrusted = AXIsProcessTrusted()
    @State private var cloudKeyConfigured = false
    @State private var currentDay = Date()

    private var summary: MetricsSummary { MetricsSummary.from(metrics) }
    private var totalWords: Int {
        transcriptions.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                if controller.state != .idle || !controller.liveText.isEmpty || controller.lastInjection != nil {
                    liveCard
                }
                if !axTrusted { accessibilityBanner }
                statusLine
                statsRow
                filesSection
                todaySection
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(32)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.windowBG)
        .tint(Theme.accent)
        .onAppear {
            currentDay = Date()
            refreshCloudKey()
        }
        .onChange(of: enhancementProviderID) { _, _ in refreshCloudKey() }
        .onReceive(NotificationCenter.default.publisher(for: .whispCloudKeyChanged)) { _ in
            refreshCloudKey()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            currentDay = Date()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            currentDay = Date()
            axTrusted = AXIsProcessTrusted()
            refreshCloudKey()
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ready when you are")
                .font(.geist(size: 26, weight: .semibold))
                .foregroundStyle(Theme.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Text(hotkeyLead)
                if hotkeyMode == .middleClick {
                    HotkeyChip(label: String(localized: "Middle mouse"))
                } else {
                    ForEach(Array(hotkeyKeycaps.enumerated()), id: \.offset) { _, cap in
                        HotkeyChip(label: cap)
                    }
                }
                Text(hotkeyHint)
            }
            .font(.callout)
            .foregroundStyle(Theme.secondaryText)
        }
    }

    private var hotkeyLead: LocalizedStringKey {
        switch hotkeyMode {
        case .pushToTalk, .hybridHold: "Hold"
        case .toggle: hotkeyKeyCode < 0 ? "Double-tap" : "Press"
        case .middleClick: "Click"
        }
    }

    private var hotkeyHint: LocalizedStringKey {
        switch hotkeyMode {
        case .pushToTalk: "to talk in any app"
        case .hybridHold:
            hotkeyKeyCode < 0
                ? "to talk, or double-tap to toggle in any app"
                : "to talk, or tap to toggle in any app"
        case .toggle, .middleClick: "to start or stop dictation in any app"
        }
    }

    /// Hotkey rendered as individual keycaps (modifiers then key).
    private static func keycaps(keyCode: Int, modifiers: Int) -> [String] {
        let mods = HotkeyModifiers(rawValue: modifiers)
        var caps: [String] = []
        if keyCode < 0 {
            // Modifier-only (double-tap) hotkey
            if mods.contains(.fn)      { caps.append("fn") }
            if mods.contains(.command) { caps.append("⌘") }
            if mods.contains(.option)  { caps.append("⌥") }
            if mods.contains(.control) { caps.append("⌃") }
            return caps.isEmpty ? ["fn"] : caps
        }
        if mods.contains(.control) { caps.append("⌃") }
        if mods.contains(.option)  { caps.append("⌥") }
        if mods.contains(.command) { caps.append("⌘") }
        caps.append(KeyNames.name(for: keyCode))
        return caps
    }

    private var hotkeyKeycaps: [String] { Self.keycaps(keyCode: hotkeyKeyCode, modifiers: hotkeyModifiers) }

    // MARK: - Status

    private var enhancementProvider: EnhancementProvider {
        EnhancementProvider(rawValue: enhancementProviderID) ?? .openAI
    }
    private var currentStyle: EnhancementStyle { EnhancementStyle(rawValue: enhancementStyle) ?? .auto }
    private var effectiveCloud: Bool { !forceLocalEnhancement && cloudKeyConfigured }

    private var engineName: String {
        switch TranscriptionBackendID(rawValue: transcriptionEngine) {
        case .nativeSpeech: "Apple Speech"
        case .fluidAudioParakeet: "Parakeet"
        case .whisper: "WhisperKit"
        case .whisperCpp: "whisper.cpp"
        case nil: String(localized: "Auto")
        }
    }

    private var statusLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text("\(engineName) · on-device")
            Button {
                NotificationCenter.default.post(name: .whispOpenSettings, object: nil)
            } label: {
                if currentStyle == .raw {
                    Text("Enhancement off")
                } else {
                    Text("\(effectiveCloud ? enhancementProvider.displayName : String(localized: "On-device cleanup")) · \(String(localized: String.LocalizationValue(currentStyle.name)))")
                }
            }
            .buttonStyle(.borderless)
            .help("Enhancement settings")
            Text(DictationLanguage.summary(dictationLanguages))
        }
        .font(.callout)
        .foregroundStyle(Theme.secondaryText)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Refresh the existing Local/Cloud status on provider/key changes and app activation.
    private func refreshCloudKey() {
        let key = (try? KeychainSecretStore().get(enhancementProvider.secretKey)) ?? nil
        cloudKeyConfigured = !(key ?? "").isEmpty
    }

    // MARK: - Stats

    private var statsRow: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(totalWords.formatted())
                    .font(.title2.weight(.semibold).monospacedDigit())
                Text("Total words")
                    .font(.callout).foregroundStyle(Theme.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(Int(summary.timeSavedMinutes)) min")
                    .font(.title2.weight(.semibold).monospacedDigit())
                Text("Time saved vs typing")
                    .font(.callout).foregroundStyle(Theme.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(Int(summary.avgWPM))")
                    .font(.title2.weight(.semibold).monospacedDigit())
                Text("Words per minute")
                    .font(.callout).foregroundStyle(Theme.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Theme.primaryText)
    }

    // MARK: - Live recording feedback

    private var liveCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if controller.state != .idle {
                HStack(spacing: 10) {
                    if let start = controller.recordingStartedAt {
                        TimelineView(.periodic(from: start, by: 1)) { ctx in
                            Text(Self.elapsed(from: start, to: ctx.date))
                                .font(.callout.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    statusBadge
                    Spacer()
                    if controller.state == .recording {
                        WaveformView(level: controller.level, tint: Theme.accent, barCount: 9, maxBarHeight: 18)
                            .frame(width: 64, height: 18)
                    }
                }
            }
            if !controller.liveText.isEmpty {
                Text(controller.liveText)
                    .textSelection(.enabled)
                    .font(.title3)
                    .foregroundStyle(Theme.primaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Post-dictation outcome — surfaces the clipboard-fallback hint when AX can't auto-insert.
            if controller.state == .idle, let outcome = controller.lastInjection {
                injectionStatus(outcome)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func injectionStatus(_ outcome: InjectionOutcome) -> some View {
        switch outcome {
        case .inserted(let app):
            Label(app.map { "Inserted into \($0)" } ?? "Inserted", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium)).foregroundStyle(Theme.secondaryText)
        case .copiedToClipboard:
            Label("Copied — enable Accessibility to auto-insert", systemImage: "doc.on.clipboard")
                .font(.callout.weight(.medium)).foregroundStyle(Theme.secondaryText)
        }
    }

    private var statusBadge: some View {
        let (text, color): (String, Color) = switch controller.state {
        case .idle:         ("Ready", Theme.secondaryText)
        case .preparing:    ("Preparing…", Theme.accent)
        case .recording:    (controller.isSpeaking ? "Listening…" : "Recording…", Theme.accent)
        case .transcribing: ("Transcribing…", Theme.accent)
        case .injecting:    ("Inserting…", Theme.accent)
        case .error(let m): (m, Theme.secondaryText)
        }
        return Label(LocalizedStringKey(text), systemImage: "circle.fill")
            .font(.callout.weight(.semibold))
            .foregroundStyle(color)
    }

    // MARK: - Files

    private var filesAreTranscribing: Bool {
        fileQueue.jobs.contains { job in
            switch job.state {
            case .queued, .running: true
            case .done, .failed: false
            }
        }
    }

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(LocalizedStringKey(filesAreTranscribing ? "Transcribing" : "Files"))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                Spacer()
                Button("Add file", systemImage: "plus", action: pickFiles)
                    .buttonStyle(.bordered)
            }

            // Compact dropzone — smaller, especially while jobs are listed below.
            HStack(spacing: 10) {
                Image(systemName: "icloud.and.arrow.up")
                    .font(.title2)
                    .foregroundStyle(dropTargeted ? Theme.accent : Theme.mutedText)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Drag and drop a file here")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.primaryText)
                    Text("Audio (.mp3, .wav, .m4a…) and video (.mp4, .mov…)")
                        .font(.subheadline)
                        .foregroundStyle(Theme.mutedText)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12).padding(.horizontal, 14)
            .background(dropTargeted ? Theme.accentSoft : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .strokeBorder(dropTargeted ? Theme.accent : Theme.hairlineStrong,
                                  style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            )

            if !fileQueue.jobs.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(fileQueue.jobs.enumerated()), id: \.element.id) { idx, job in
                        if idx > 0 { Divider().overlay(Theme.hairline) }
                        jobRow(job)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // Keep the whole section as a drop target, including the queue rows.
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(from: providers); return true
        }
    }

    @ViewBuilder private func jobRow(_ job: TranscriptionJob) -> some View {
        let isDone = { if case .done = job.state { return true } else { return false } }()
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if isDone {
                    // Finished: the name becomes a link straight to its saved transcription.
                    Button { openSavedTranscription(job) } label: {
                        HStack(spacing: 5) {
                            Text(job.url.lastPathComponent)
                                .font(.body.weight(.medium)).lineLimit(1)
                            Image(systemName: "arrow.up.forward").font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.borderless).help("Open transcription")
                } else {
                    Text(job.url.lastPathComponent)
                        .font(.body.weight(.medium))
                        .lineLimit(1).foregroundStyle(Theme.primaryText)
                }
                Spacer()
                jobBadge(job.state)
                if isDone {
                    Button { fileQueue.remove(job.id) } label: { Image(systemName: "xmark").font(.caption) }
                        .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText).help("Dismiss")
                }
            }
            if case .running(let progress) = job.state {
                if job.mode == .speakers {
                    HStack {
                        Text(job.stage).font(.subheadline).foregroundStyle(Theme.secondaryText)
                        Spacer()
                        Button("Cancel") { fileQueue.remove(job.id) }.buttonStyle(.borderless)
                    }
                }
                if job.mode == .speakers && progress == 0 {
                    ProgressView().controlSize(.small)
                } else {
                    ProgressView(value: progress).progressViewStyle(.linear).tint(Theme.accent)
                }
            }
            if case .failed(let error) = job.state {
                HStack(alignment: .top, spacing: 8) {
                    Text(error).font(.subheadline).foregroundStyle(Theme.secondaryText).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Retry") { fileQueue.retry(job.id) }
                        .font(.subheadline.weight(.medium)).foregroundStyle(Theme.accent)
                        .buttonStyle(.borderless)
                    Button { fileQueue.remove(job.id) } label: { Image(systemName: "xmark").font(.caption) }
                        .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
                }
            }
        }
        .padding(.vertical, 10)
    }

    // MARK: - Today

    private var recentToday: [Transcription] {
        transcriptions.prefix(3).filter { Calendar.current.isDate($0.createdAt, inSameDayAs: currentDay) }
    }

    private var todaySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Today")
                    .font(.title2.weight(.semibold)).foregroundStyle(Theme.primaryText)
                Spacer()
                Button("Show all history") {
                    NotificationCenter.default.post(name: .whispOpenHistory, object: nil)
                }
                .buttonStyle(.borderless).foregroundStyle(Theme.accent)
            }
            if recentToday.isEmpty {
                Text("No dictations today. Use your shortcut to start talking.")
                    .font(.callout).foregroundStyle(Theme.secondaryText)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(recentToday.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider().overlay(Theme.hairline) }
                        RecentRow(date: item.createdAt, text: item.text, appBundleID: item.appBundleID)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Accessibility

    private var accessibilityBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Theme.secondaryText)
            VStack(alignment: .leading, spacing: 4) {
                Text("Accessibility is off")
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.primaryText)
                Text("whisp can't insert text into other apps until you enable it.")
                    .font(.callout).foregroundStyle(Theme.secondaryText)
            }
            Spacer()
            Button("Open Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Helpers

    private static func elapsed(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .mpeg4Audio, .mp3, .wav, .aiff, .movie, .video, .mpeg4Movie, .quickTimeMovie]
        if panel.runModal() == .OK { fileQueue.enqueue(panel.urls) }
    }

    /// Opens the Files tab on the transcription saved for this finished job.
    private func openSavedTranscription(_ job: TranscriptionJob) {
        NotificationCenter.default.post(name: .whispOpenFiles, object: fileQueue.recordID(for: job.id))
    }

    private func loadURLs(from providers: [NSItemProvider]) {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                DispatchQueue.main.async { self.fileQueue.enqueue([url]) }
            }
        }
    }

    @ViewBuilder private func jobBadge(_ state: TranscriptionJob.State) -> some View {
        switch state {
        case .queued:           Text("Queued").font(.subheadline).foregroundStyle(Theme.mutedText)
        case .running(let p):   Text("\(Int(p * 100))%").font(.subheadline.monospacedDigit()).foregroundStyle(Theme.accent)
        case .done:             Label("Done", systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(Theme.secondaryText)
        case .failed:           Label("Failed", systemImage: "xmark.circle.fill").font(.subheadline).foregroundStyle(Theme.secondaryText)
        }
    }
}

private struct RecentRow: View {
    let date: Date
    let text: String
    let appBundleID: String?

    private var sourceAppName: String {
        guard let appBundleID else { return String(localized: "Unknown app") }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appBundleID) else {
            return appBundleID
        }
        return FileManager.default.displayName(atPath: url.path)
            .replacingOccurrences(of: ".app", with: "")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(date, format: .dateTime.hour().minute())
                .font(.callout.monospacedDigit())
                .foregroundStyle(Theme.mutedText)
                .frame(minWidth: 62, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .font(.body).foregroundStyle(Theme.primaryText)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(sourceAppName)
                    .font(.callout).foregroundStyle(Theme.secondaryText)
            }

            Button(action: copy) {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
            .help("Copy dictation")
            .accessibilityLabel("Copy dictation")
        }
        .padding(.vertical, 12)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
