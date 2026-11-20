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
    private var wordsThisWeek: Int {
        Self.wordsThisWeek(
            transcriptions.map { (date: $0.createdAt, words: $0.text.split(whereSeparator: \.isWhitespace).count) },
            on: currentDay
        )
    }
    private var dayStreak: Int { Self.dayStreak(transcriptions.map(\.createdAt), through: currentDay) }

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
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 40)
            .padding(.top, 24)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .topLeading)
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
                .font(.title.weight(.semibold))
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
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(Color.green).frame(width: 6, height: 6)
                Text("\(engineName) · on-device")
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .overlay(Capsule().stroke(Theme.hairline, lineWidth: 1))
            Button {
                NotificationCenter.default.post(name: .whispOpenSettings, object: nil)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkle").foregroundStyle(Theme.accent)
                    if currentStyle == .raw {
                        Text("Enhancement off")
                    } else {
                        Text("\(effectiveCloud ? enhancementProvider.displayName : String(localized: "On-device cleanup")) · \(String(localized: String.LocalizationValue(currentStyle.name)))")
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .contentShape(Capsule())
                .overlay(Capsule().stroke(Theme.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Enhancement settings")
            Text(DictationLanguage.summary(dictationLanguages))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .overlay(Capsule().stroke(Theme.hairline, lineWidth: 1))
        }
        .font(.callout)
        .foregroundStyle(Theme.primaryText)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Refresh the existing Local/Cloud status on provider/key changes and app activation.
    private func refreshCloudKey() {
        let key = (try? KeychainSecretStore().get(enhancementProvider.secretKey)) ?? nil
        cloudKeyConfigured = !(key ?? "").isEmpty
    }

    // MARK: - Stats

    private var statsRow: some View {
        VStack(alignment: .leading, spacing: 20) {
            Divider().overlay(Theme.hairline)
            HStack(alignment: .top, spacing: 40) {
                stat(Text(wordsThisWeek.formatted()), caption: "words this week")
                stat(Text("\(Int(summary.timeSavedMinutes)) min"), caption: "saved vs. typing")
                stat(Text("\(Int(summary.avgWPM))"), caption: "words per minute")
                stat(Text("\(dayStreak) days"), caption: "in a row")
            }
            Divider().overlay(Theme.hairline)
        }
        .foregroundStyle(Theme.primaryText)
    }

    private func stat(_ value: Text, caption: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            value.font(.title.weight(.semibold).monospacedDigit())
            Text(caption).font(.callout).foregroundStyle(Theme.secondaryText)
        }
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

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(LocalizedStringKey(fileQueue.jobs.isEmpty ? "Files" : "Transcribing"))
                    .font(.headline)
                    .foregroundStyle(Theme.primaryText)
                Spacer()
                Button("Add file", systemImage: "plus", action: pickFiles)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
            }

            if fileQueue.jobs.isEmpty {
                Text("Drop audio or video here, or Add file")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Theme.accentSoft.opacity(dropTargeted ? 1 : 0),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(dropTargeted ? Theme.accent : Theme.hairline,
                                          style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
                    )
            } else {
                VStack(spacing: 8) {
                    ForEach(fileQueue.jobs) { job in
                        jobRow(job)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .overlay {
            if dropTargeted && !fileQueue.jobs.isEmpty {
                RoundedRectangle(cornerRadius: 10).stroke(Theme.accent, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        // Keep the whole section as a drop target, including the queue rows.
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(from: providers); return true
        }
    }

    @ViewBuilder private func jobRow(_ job: TranscriptionJob) -> some View {
        if case .running(let progress) = job.state {
            runningJobRow(job, progress: progress)
        } else {
            inactiveJobRow(job)
        }
    }

    private func runningJobRow(_ job: TranscriptionJob, progress: Double) -> some View {
        let progress = min(1, max(0, progress))
        return HStack(spacing: 12) {
            Image(systemName: "waveform").foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(job.url.lastPathComponent)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Theme.primaryText)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Text(job.mode == .speakers ? job.stage : String(localized: "Transcribing"))
                        .font(.callout).foregroundStyle(Theme.secondaryText)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                GeometryReader { geometry in
                    Capsule().fill(Theme.hairline)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Theme.accent)
                                .frame(width: geometry.size.width * CGFloat(progress))
                        }
                }
                .frame(height: 4)
                .accessibilityLabel("Transcribing")
                .accessibilityValue("\(Int(progress * 100))%")
            }
            Text("\(Int(progress * 100))%")
                .font(.callout.monospacedDigit()).foregroundStyle(Theme.secondaryText)
            Button { fileQueue.remove(job.id) } label: {
                Image(systemName: "xmark").font(.caption)
            }
            .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
            .help("Cancel").accessibilityLabel("Cancel")
        }
        .padding(12)
        .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
    }

    @ViewBuilder private func inactiveJobRow(_ job: TranscriptionJob) -> some View {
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
                    .font(.headline).foregroundStyle(Theme.primaryText)
                Spacer()
                Button("Show all history") {
                    NotificationCenter.default.post(name: .whispOpenHistory, object: nil)
                }
                .buttonStyle(.plain).foregroundStyle(Theme.accent)
                .font(.callout.weight(.semibold))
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

    private static func wordsThisWeek(_ records: [(date: Date, words: Int)], on date: Date,
                                      calendar: Calendar = .current) -> Int {
        guard let week = calendar.dateInterval(of: .weekOfYear, for: date) else { return 0 }
        return records.reduce(0) { total, record in
            total + (record.date >= week.start && record.date < week.end ? record.words : 0)
        }
    }

    private static func dayStreak(_ dates: [Date], through date: Date, calendar: Calendar = .current) -> Int {
        let days = Set(dates.map { calendar.startOfDay(for: $0) })
        var day = calendar.startOfDay(for: date)
        // No dictation yet today: the streak stays alive until the day ends, so count from yesterday.
        if !days.contains(day), let yesterday = calendar.date(byAdding: .day, value: -1, to: day) { day = yesterday }
        var count = 0
        while days.contains(day) {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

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
                .frame(width: 52, alignment: .leading)

            Text(text)
                .font(.body).foregroundStyle(Theme.primaryText)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            Text(sourceAppName)
                .font(.callout).foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
                .frame(maxWidth: 100, alignment: .trailing)
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: copy)
        .contextMenu { Button("Copy", action: copy) }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
