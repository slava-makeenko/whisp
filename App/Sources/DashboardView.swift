import SwiftUI
import SwiftData
import AppKit
import WhispCore
import WhispASR
import WhispInput
import WhispPlatform

struct DashboardView: View {
    @Environment(DictationController.self) private var controller
    @Environment(FileQueueModel.self) private var fileQueue
    @Environment(AppRuntime.self) private var runtime
    @Query(sort: \SessionMetric.date, order: .reverse) private var metrics: [SessionMetric]
    @Query(sort: \Transcription.createdAt, order: .reverse) private var transcriptions: [Transcription]

    @AppStorage("hotkeyKeyCode") private var hotkeyKeyCode = 49
    @AppStorage("hotkeyModifiers") private var hotkeyModifiers = HotkeyModifiers.option.rawValue
    @AppStorage("hotkeyMode") private var hotkeyMode = HotkeyMode.toggle
    @AppStorage("dictationLanguages") private var dictationLanguages = DictationLanguage.systemDefault
    @AppStorage("enhancementStyle") private var enhancementStyle = "auto"
    @AppStorage("enhancementProvider") private var enhancementProviderID = "openai"
    @AppStorage("forceLocalEnhancement") private var forceLocalEnhancement = false

    @State private var dropTargeted = false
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
                if !runtime.accessibilityGranted { accessibilityBanner }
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
                    HotkeyChip(label: L10n.text("Middle mouse"))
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
            if mods.contains(.shift)   { caps.append("⇧") }
            return caps.isEmpty ? ["fn"] : caps
        }
        if mods.contains(.control) { caps.append("⌃") }
        if mods.contains(.option)  { caps.append("⌥") }
        if mods.contains(.shift)   { caps.append("⇧") }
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

    /// What the speech engine is really doing, not just which one is chosen.
    @ViewBuilder private var engineChip: some View {
        switch controller.engineStatus {
        case .ready(let id):
            chip {
                Circle().fill(Color.green).frame(width: 6, height: 6)
                Text("\(HistoryView.engineName(id.rawValue)) · on-device")
            }
        case .loading:
            chip {
                ProgressView().controlSize(.mini)
                Text("Loading the speech model…")
            }
        case .unknown:
            chip {
                Circle().fill(Theme.mutedText).frame(width: 6, height: 6)
                Text("Speech model isn't loaded yet")
            }
        case .failed(let reason):
            Button { runtime.loadEngine() } label: {
                chip {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
                    Text("Speech model didn't load. Retry")
                }
            }
            .buttonStyle(.hover(99)).help(L10n.key(reason))
        }
    }

    private func chip<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 6, content: content)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .overlay(Capsule().stroke(Theme.hairline, lineWidth: 1))
    }

    private var statusLine: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                engineChip
                Button { runtime.showSettings(.ai) } label: {
                    chip {
                        if effectiveCloud, currentStyle != .raw, EnhancementHealth.shared.failure != nil {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
                        } else {
                            Image(systemName: "sparkle").foregroundStyle(Theme.accent)
                        }
                        if currentStyle == .raw {
                            Text("Enhancement off")
                        } else {
                            Text("\(effectiveCloud ? enhancementProvider.displayName : L10n.text("On-device cleanup")) · \(L10n.key(currentStyle.name))")
                        }
                    }
                }
                .buttonStyle(.hover(99))
                .help("Enhancement settings")
                Menu { DictationLanguageOptions() } label: {
                    chip { Text(DictationLanguage.summary(dictationLanguages)) }
                }
                .menuStyle(.button).menuIndicator(.hidden)
                .buttonStyle(.hover(99))
                .help("Dictation languages")
            }
            if effectiveCloud, currentStyle != .raw, let failure = EnhancementHealth.shared.failure {
                Text("\(failure). Dictations are cleaned up on this Mac meanwhile.")
                    .foregroundStyle(Theme.danger)
            }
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
            Label(app.map { L10n.text("Inserted into \($0)") } ?? L10n.text("Inserted"), systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium)).foregroundStyle(Theme.secondaryText)
        case .copiedToClipboard:
            Label("Copied. Press ⌘V to paste it.", systemImage: "doc.on.clipboard")
                .font(.callout.weight(.medium)).foregroundStyle(Theme.secondaryText)
        }
    }

    private var statusBadge: some View {
        let (text, color): (String, Color) = switch controller.state {
        case .idle:         ("Ready", Theme.secondaryText)
        case .preparing:    ("Preparing…", Theme.accent)
        case .recording:    (controller.isSpeaking ? "Listening…" : "Recording…", Theme.accent)
        case .transcribing: ("Transcribing…", Theme.accent)
        case .formatting:   ("Formatting the text…", Theme.accent)
        case .injecting:    ("Inserting…", Theme.accent)
        case .error(let m): (m, Theme.danger)
        }
        return Label(LocalizedStringKey(text), systemImage: "circle.fill")
            .font(.callout.weight(.semibold))
            .foregroundStyle(color)
    }

    // MARK: - Files

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Files")
                    .font(.headline)
                    .foregroundStyle(Theme.primaryText)
                Spacer()
                Button("Add file", systemImage: "plus") { fileQueue.pickFiles() }
                    .buttonStyle(.whisp())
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
                FileJobsList()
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
            fileQueue.enqueue(providers); return true
        }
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
                    runtime.section = .history
                }
                .buttonStyle(.whisp(.link))
                .font(.callout)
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
            .buttonStyle(.whisp())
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

}

private struct RecentRow: View {
    let date: Date
    let text: String
    let appBundleID: String?
    @State private var hovering = false

    private var sourceAppName: String {
        guard let appBundleID else { return L10n.text("Unknown app") }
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
            Button("Copy dictation", systemImage: "doc.on.doc") { Feedback.shared.copy(text) }
                .labelStyle(.iconOnly).buttonStyle(.whisp(.quiet)).help("Copy dictation")
                .opacity(hovering ? 1 : 0.35)
                .padding(.vertical, -4)
        }
        .padding(.vertical, 12)
        .hoverWash(10, outset: 8)
        .onHover { hovering = $0 }
        .contextMenu { Button("Copy") { Feedback.shared.copy(text) } }
    }
}
