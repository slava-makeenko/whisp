import SwiftUI
import Observation
import SwiftData
import AVFoundation
import AppKit
import UniformTypeIdentifiers
import WhispCore
import WhispAudio

/// The "Meetings" sidebar tab: recordings made in Conference Mode, each with its transcript and a
/// player for the captured audio. Master list on the left, detail (player + transcript) on the right.
struct ConferencesView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(EchoCleaningStore.self) private var echoCleaningStore
    @Environment(SummaryStore.self) private var summaryStore
    @Environment(ConferenceController.self) private var controller
    @Query(sort: \Conference.createdAt, order: .reverse) private var conferences: [Conference]
    @State private var pendingDeletion: Conference?
    @State private var selection: UUID?
    @State private var searchText = ""

    private var selected: Conference? { conferences.first { $0.id == selection } }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                MeetingRecorderCard().padding(12)
                list
            }
            .frame(width: 300)
            Divider()
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.windowBG)
        .searchable(text: $searchText, prompt: "Search")
        .onAppear { if selection == nil { selection = conferences.first?.id } }
        .onChange(of: filtered.map(\.id)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
        .onChange(of: conferences.first?.id) { old, new in
            if let new, conferences.contains(where: { $0.id == old }) || old == nil { selection = new }   // just recorded
        }
        .confirmationDialog("Delete this meeting?", isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
                            presenting: pendingDeletion) { meeting in
            Button("Delete", role: .destructive) { delete(meeting) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The recording and its transcript will be deleted from this Mac. This can't be undone.")
        }
    }

    private var filtered: [Conference] {
        searchText.isEmpty ? conferences : conferences.filter {
            $0.title.range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
                || $0.transcript.range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
        }
    }

    private var sections: [(day: Date, items: [Conference])] {
        Dictionary(grouping: filtered) { Calendar.current.startOfDay(for: $0.createdAt) }
            .map { (day: $0.key, items: $0.value) }
            .sorted { $0.day > $1.day }
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(sections, id: \.day) { section in
                Section {
                    ForEach(section.items) { conf in
                        ConferenceRow(conference: conf)
                            .tag(conf.id)
                            .selectableRow(selected: selection == conf.id)
                    }
                } header: {
                    if Calendar.current.isDateInToday(section.day) { Text("Today") }
                    else if Calendar.current.isDateInYesterday(section.day) { Text("Yesterday") }
                    else { Text(section.day, format: .dateTime.day().month(.wide).year()) }
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(Theme.windowBG)
        .overlay {
            if conferences.isEmpty {
                ContentUnavailableView {
                    Label("No meetings yet", systemImage: "person.2.wave.2")
                } description: {
                    Text("Press Record Meeting or your meeting shortcut. whisp records your microphone and the Mac's sound; the first time, macOS asks for permission.")
                }
            } else if filtered.isEmpty {
                ContentUnavailableView("No search results", systemImage: "magnifyingglass",
                                       description: Text("Try another search."))
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let conf = selected {
            ConferenceDetail(conference: conf) { pendingDeletion = conf }.id(conf.id)
        } else {
            Text("Select a meeting")
                .font(.title3).foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func delete(_ conf: Conference) {
        echoCleaningStore.remove(conf.id)
        summaryStore.remove(conf.id)
        controller.cancelTranscription(of: conf.id)
        if let url = conf.audioURL { try? FileManager.default.removeItem(at: url) }
        if let url = conf.echoCleanedAudioURL { try? FileManager.default.removeItem(at: url) }
        let nextID = filtered.first { $0.id != conf.id }?.id
        modelContext.delete(conf)
        modelContext.saveOrWarn()
        selection = nextID
    }
}

/// Start/stop, and while recording: time, both sound levels and anything that is wrong.
private struct MeetingRecorderCard: View {
    @Environment(ConferenceController.self) private var controller

    var body: some View {
        if controller.isRecording, let started = controller.recordingStartedAt {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle().fill(Theme.danger).frame(width: 8, height: 8)
                    Text("Recording").fontWeight(.semibold)
                    Spacer()
                    Text(started, style: .timer).monospacedDigit().foregroundStyle(Theme.secondaryText)
                }
                level(LocalizedStringKey(controller.micMuted ? "You · muted" : "You"), controller.levels.mic)
                level("Other side", controller.levels.system)
                if let problem = controller.problem {
                    Label(LocalizedStringKey(problem.message), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    if problem == .otherSideSilent {
                        Button("Open Privacy Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                        }
                        .buttonStyle(.whisp())
                    }
                }
                HStack(spacing: 8) {
                    Button(LocalizedStringKey(controller.micMuted ? "Unmute" : "Mute"),
                           systemImage: controller.micMuted ? "mic.slash.fill" : "mic.fill") { controller.toggleMute() }
                        .buttonStyle(.whisp())
                    Button("Stop", systemImage: "stop.fill") { controller.toggle() }.buttonStyle(.whisp(.prominent))
                }
            }
            .font(.callout)
            .foregroundStyle(Theme.primaryText)
            .padding(12)
            .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
        } else {
            Button { controller.toggle() } label: {
                Label("Record Meeting", systemImage: "record.circle").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.whisp(.prominent))
        }
    }

    private func level(_ title: LocalizedStringKey, _ value: Float) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(Theme.secondaryText).frame(width: 104, alignment: .leading)
            Capsule().fill(Theme.hairline).frame(height: 5)
                .overlay {
                    // Speech RMS is small: amplified so a normal voice fills most of the bar.
                    Capsule().fill(Theme.accent).scaleEffect(x: CGFloat(min(1, value * 8)), anchor: .leading)
                        .animation(.easeOut(duration: 0.1), value: value)
                }
                .clipShape(Capsule())
        }
        .accessibilityElement(children: .combine)
    }
}

extension Conference {
    /// One line on what is happening or went wrong; nil for a meeting with a finished transcript.
    @MainActor func statusText(_ activity: ConferenceController.Activity?) -> String? {
        switch activity {
        case .waiting:                    return L10n.text("Waiting to be transcribed")
        case .preparing:                  return L10n.text("Loading the speech model…")
        case .transcribing(let progress): return L10n.text("Transcribing · \(Int(progress * 100))%")
        case nil: break
        }
        switch status {
        case .finished:          return transcript.isEmpty ? L10n.text("Not transcribed yet") : nil
        case .pending, .resumed: return L10n.text("Not transcribed yet")
        case .interrupted:       return L10n.text("Transcription was interrupted")
        case .failed:            return L10n.text("Couldn't transcribe")
        case .noSpeech:          return L10n.text("No speech was found")
        case .noAudio:           return L10n.text("Recorded without sound")
        }
    }
}

private struct ConferenceRow: View {
    let conference: Conference
    @Environment(ConferenceController.self) private var controller

    var body: some View {
        let activity = controller.activities[conference.id]
        VStack(alignment: .leading, spacing: 3) {
            Text(conference.title.isEmpty ? L10n.text("Meeting") : conference.title)
                .font(.body.weight(.semibold)).foregroundStyle(Theme.primaryText).lineLimit(1)
            if let status = conference.statusText(activity) {
                HStack(spacing: 6) {
                    if activity == nil { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger) }
                    Text(status).foregroundStyle(activity == nil ? Theme.danger : Theme.accent).monospacedDigit()
                }
                .font(.callout)
            } else {
                Text(SpeakerNames.readable(conference)).font(.callout).foregroundStyle(Theme.secondaryText).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }
}

private struct ConferenceDetail: View {
    private enum AudioVersion: String, CaseIterable, Identifiable {
        case original, cleaned
        var id: Self { self }
        var title: LocalizedStringKey { self == .original ? "Original" : "Echo cleaned" }
    }

    @Bindable var conference: Conference
    let onDelete: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(EchoCleaningStore.self) private var echoCleaningStore
    @Environment(ConferenceController.self) private var controller
    @State private var isEditingTitle = false
    @State private var draftTitle = ""
    @State private var isRenamingSpeakers = false
    @State private var audioVersion: AudioVersion = .original
    private var isCleaningEcho: Bool { echoCleaningStore[conference.id].task != nil }
    private var echoCleaningError: String? { echoCleaningStore[conference.id].errorMessage }
    /// Speaker names being typed. Kept out of the model until "Done" so the transcript doesn't
    /// re-label on every keystroke.
    @State private var draftNames: [String: String] = [:]
    @FocusState private var titleFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            if isEditingTitle {
                                TextField("Meeting", text: $draftTitle)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.title2.weight(.semibold))
                                    .foregroundStyle(Theme.primaryText)
                                    .focused($titleFocused)
                                    .onSubmit(commitTitle)
                                Button("Done", action: commitTitle).buttonStyle(.whisp(.link))
                            } else {
                                Text(conference.title.isEmpty ? L10n.text("Meeting") : conference.title)
                                    .font(.title2.weight(.semibold)).foregroundStyle(Theme.primaryText)
                                Button("Rename", systemImage: "pencil") { draftTitle = conference.title; isEditingTitle = true }
                                    .labelStyle(.iconOnly).buttonStyle(.whisp(.quiet)).help("Rename")
                            }
                        }
                        HStack(spacing: 6) {
                            Text(conference.createdAt, format: .dateTime.day().month().year().hour().minute())
                            if conference.durationMs > 0 { Text("·"); Text(durationText) }
                        }
                        .font(.callout.monospacedDigit()).foregroundStyle(Theme.secondaryText)
                    }
                    Spacer()
                    if !conference.transcript.isEmpty {
                        Button("Copy transcript", systemImage: "doc.on.doc", action: copyTranscript)
                            .help("Copy transcript")
                        Button("Save transcript", systemImage: "square.and.arrow.down", action: saveTranscript)
                            .help("Save transcript as Markdown or plain text")
                        Button("Transcribe again", systemImage: "arrow.clockwise") { controller.transcribe(conference) }
                            .help("Transcribe again with the current settings")
                            .disabled(controller.activities[conference.id] != nil || !audioExists)
                    }
                    Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
                        .help("Delete")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.whisp(.quiet))
                .onChange(of: isEditingTitle) { _, editing in titleFocused = editing }
                .onChange(of: titleFocused) { _, focused in if !focused && isEditingTitle { commitTitle() } }
                .onDisappear { if isEditingTitle { commitTitle() } }

                if let url = selectedAudioURL, FileManager.default.fileExists(atPath: url.path) {
                    VStack(alignment: .leading, spacing: 10) {
                        if cleanedAudioExists {
                            Picker("Audio", selection: $audioVersion) {
                                ForEach(AudioVersion.allCases) { version in
                                    Text(version.title).tag(version)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: 280)
                        }

                        ConferenceAudioPlayer(url: url)
                            .id(url.absoluteString + "#\(echoCleaningStore[conference.id].audioVersion)")

                        HStack(spacing: 8) {
                            Button(action: cleanEcho) {
                                if isCleaningEcho {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.small)
                                        Text("Cleaning echo…")
                                    }
                                } else {
                                    Label(cleanedAudioExists ? "Clean audio again" : "Clean Audio Echo",
                                          systemImage: "waveform")
                                }
                            }
                            .buttonStyle(.whisp())
                            .disabled(isCleaningEcho)

                            Text("Audio only · transcript stays unchanged · original is kept")
                                .font(.subheadline)
                                .foregroundStyle(Theme.secondaryText)
                        }

                        if let echoCleaningError {
                            Text(echoCleaningError)
                                .font(.subheadline)
                                .foregroundStyle(Theme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    Text("The recording is missing from this Mac.").font(.callout).foregroundStyle(Theme.secondaryText)
                }

                statusBlock

                if !conference.transcript.isEmpty {
                    speakersSection
                    if controller.activities[conference.id] == nil {
                        TranscriptSummaryView(id: conference.id, transcript: SpeakerNames.readable(conference),
                                              summary: conference.summary, save: saveSummary)
                    }
                    DiarizedTranscript(text: conference.transcript, names: SpeakerNames.decode(conference.speakerNames))
                }
            }
            .padding(28)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.windowBG)
        .onChange(of: echoCleaningStore[conference.id].audioVersion) { _, version in
            if version > 0, !isCleaningEcho { audioVersion = .cleaned }
        }
    }

    /// Progress, or what went wrong and how to get the transcript after all.
    @ViewBuilder private var statusBlock: some View {
        let activity = controller.activities[conference.id]
        if let activity {
            VStack(alignment: .leading, spacing: 6) {
                Text(conference.statusText(activity) ?? "").font(.callout.monospacedDigit()).foregroundStyle(Theme.secondaryText)
                if case .transcribing(let progress) = activity {
                    ProgressView(value: min(1, progress)).tint(Theme.accent)
                } else {
                    ProgressView().progressViewStyle(.linear).tint(Theme.accent)
                }
            }
        } else {
            let notes = conference.statusDetail.split(separator: "\n").map(String.init)
            if let status = conference.statusText(nil) {
                HStack(spacing: 10) {
                    Label(status, systemImage: "exclamationmark.triangle.fill").font(.body.weight(.medium)).foregroundStyle(Theme.danger)
                    if audioExists, conference.status != .noAudio {
                        Button("Transcribe") { controller.transcribe(conference) }.buttonStyle(.whisp(.prominent))
                    }
                }
            }
            if conference.status == .noAudio {
                Text("Neither your microphone nor the Mac's sound was captured. Check Microphone and Screen & System Audio Recording in System Settings → Privacy & Security, then restart whisp.")
                    .font(.callout).foregroundStyle(Theme.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(notes, id: \.self) { note in
                Label(LocalizedStringKey(note), systemImage: "info.circle")
                    .font(.callout).foregroundStyle(Theme.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var audioExists: Bool {
        conference.audioURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// Runs when the summary is ready, possibly long after this page is gone.
    private var saveSummary: @MainActor (String) throws -> Void {
        let id = conference.id, context = modelContext
        return { summary in
            let meeting = try context.fetch(FetchDescriptor<Conference>(predicate: #Predicate { $0.id == id })).first
            meeting?.summary = summary
            try context.save()
        }
    }

    /// Speaker rename — collapsed behind a small button; the form opens on demand (diarized only).
    @ViewBuilder private var speakersSection: some View {
        let labels = SpeakerNames.labels(in: conference.transcript)
        if labels.count > 1 {
            if isRenamingSpeakers {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "person.crop.circle").font(.body).foregroundStyle(Theme.accent)
                        Text("Speakers").font(.title3.weight(.semibold)).foregroundStyle(Theme.primaryText)
                        Spacer()
                        Button("Done", action: commitSpeakerNames).font(.callout).buttonStyle(.whisp(.link))
                    }
                    ForEach(labels, id: \.self) { label in
                        HStack(spacing: 10) {
                            Text(SpeakerNames.display(label)).font(.body).foregroundStyle(Theme.secondaryText)
                                .frame(width: 110, alignment: .leading)
                            TextField("Name", text: nameBinding(for: label))
                                .textFieldStyle(.roundedBorder).font(.body).foregroundStyle(Theme.primaryText)
                                .frame(maxWidth: 220)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Button {
                    draftNames = SpeakerNames.decode(conference.speakerNames)
                    withAnimation(.easeOut(duration: 0.15)) { isRenamingSpeakers = true }
                } label: {
                    Label("Rename speakers", systemImage: "person.crop.circle").font(.callout)
                }
                .buttonStyle(.whisp(.link))
            }
        }
    }

    private func nameBinding(for label: String) -> Binding<String> {
        Binding(get: { draftNames[label] ?? "" }, set: { draftNames[label] = $0 })
    }

    /// Applies the typed names to the transcript and closes the form.
    private func commitSpeakerNames() {
        var map: [String: String] = [:]
        for (label, name) in draftNames {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { map[label] = trimmed }
        }
        conference.speakerNames = SpeakerNames.encode(map)
        modelContext.saveOrWarn()
        withAnimation(.easeOut(duration: 0.15)) { isRenamingSpeakers = false }
    }

    private func commitTitle() {
        guard isEditingTitle else { return }
        conference.title = draftTitle
        isEditingTitle = false
        modelContext.saveOrWarn()
    }

    private var cleanedAudioExists: Bool {
        guard let url = conference.echoCleanedAudioURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private var selectedAudioURL: URL? {
        if audioVersion == .cleaned, cleanedAudioExists {
            return conference.echoCleanedAudioURL
        }
        return conference.audioURL
    }

    private func cleanEcho() {
        guard !isCleaningEcho else { return }
        // Release the derived file before "Clean again" replaces it.
        if cleanedAudioExists { audioVersion = .original }
        echoCleaningStore.clean(conference, in: modelContext)
    }

    private var durationText: String {
        let total = conference.durationMs / 1000
        let minutes = total / 60, seconds = total % 60
        return minutes > 0 ? L10n.text("\(minutes) min \(seconds) s") : L10n.text("\(seconds) s")
    }

    /// Copies what the .txt export writes: the record's current title, its metadata, and the
    /// transcript with the speaker names as renamed.
    private func copyTranscript() {
        Feedback.shared.copy(plainTextExport, confirmation: L10n.text("Transcript copied"))
    }

    /// Saves the transcript to disk. The save panel offers Markdown and plain text; the extension of
    /// the chosen file decides how it's rendered. Speakers are written with their custom names, so the
    /// file matches what's on screen.
    private func saveTranscript() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText]
        panel.canCreateDirectories = true
        // Pre-filled with the record's current title — editable, so the file can be named anything.
        panel.nameFieldStringValue = Self.exportFileName(conference.title) + ".md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = url.pathExtension.lowercased() == "txt" ? plainTextExport : markdownExport
        Feedback.shared.perform(success: L10n.text("Transcript saved"), failure: L10n.text("Couldn't save the transcript.")) {
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private var markdownExport: String {
        let names = SpeakerNames.decode(conference.speakerNames)
        var out = ["# \(conference.title.isEmpty ? L10n.text("Meeting") : conference.title)", "", metaLine]
        if !conference.summary.isEmpty { out += ["", "## \(L10n.text("Summary"))", "", conference.summary] }
        out += ["", "## \(L10n.text("Transcript"))", ""]
        for line in conference.transcript.split(separator: "\n").map(String.init) {
            if let turn = SpeakerNames.speakerLine(line) {
                out.append("**\(SpeakerNames.display(turn.speaker, names)):** \(turn.text)")
            } else {
                out.append(line)
            }
            out.append("")   // blank line between turns so Markdown keeps them apart
        }
        return out.joined(separator: "\n")
    }

    private var plainTextExport: String {
        let names = SpeakerNames.decode(conference.speakerNames)
        var out = [conference.title.isEmpty ? L10n.text("Meeting") : conference.title, metaLine]
        if !conference.summary.isEmpty { out += ["", L10n.text("Summary"), "-------", conference.summary] }
        out += ["", L10n.text("Transcript"), "----------"]
        for line in conference.transcript.split(separator: "\n").map(String.init) {
            if let turn = SpeakerNames.speakerLine(line) {
                out.append("\(SpeakerNames.display(turn.speaker, names)): \(turn.text)")
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    private var metaLine: String {
        let date = conference.createdAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale))
        return conference.durationMs > 0 ? "\(date) · \(durationText)" : date
    }

    /// Finder-safe base name: the title minus the separators macOS mangles in file names.
    private static func exportFileName(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? L10n.text("Meeting") : trimmed
        return base.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
    }
}

/// Renders a speaker-labelled transcript ("Я: …" / "Собеседник: …") with the speaker styled, and any
/// non-labelled lines (e.g. a permission hint) as plain secondary text.
private struct DiarizedTranscript: View {
    let text: String
    var names: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                if let turn = Self.parse(line) {
                    (Text((SpeakerNames.display(turn.speaker, names)) + "  ")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(speakerColor(turn.speaker))   // colour by original label (stable)
                     + Text(turn.text)
                        .font(.title3)
                        .foregroundStyle(Theme.primaryText))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(line.hasPrefix("⚠️") ? L10n.key(line) : line)
                        .font(.body)
                        .foregroundStyle(Theme.secondaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var lines: [String] { text.split(separator: "\n").map(String.init) }

    private static func parse(_ line: String) -> (speaker: String, text: String)? {
        SpeakerNames.speakerLine(line)
    }

    private func speakerColor(_ speaker: String) -> Color {
        if speaker == "Я" { return Theme.accent }
        let palette = Theme.speakerColors
        // Numbered labels keep their former colours; other labels use a deterministic fallback.
        let fallback = speaker.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        let number = Int(speaker.split(separator: " ").last ?? "")
        let index = number.map { (max(1, $0) - 1) % palette.count } ?? fallback
        return palette[index]
    }
}

/// Minimal AVAudioPlayer-backed transport: play/pause + a scrub slider + time labels.
private struct ConferenceAudioPlayer: View {
    let url: URL
    @State private var player: AVAudioPlayer?
    @State private var isPlaying = false
    @State private var current: Double = 0
    @State private var duration: Double = 1
    @State private var scrubbing = false
    @State private var failed = false
    private let tick = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    var body: some View {
        if failed {
            Label("The recording can't be opened. The file is missing or damaged.", systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(Theme.danger)
        } else { transport }
    }

    private var transport: some View {
        HStack(spacing: 12) {
            Button(action: toggle) {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.largeTitle).foregroundStyle(Theme.accent)
            }
            .buttonStyle(.hover(99, outset: 3))
            .accessibilityLabel(Text(isPlaying ? "Pause" : "Play"))

            Slider(value: $current, in: 0...max(duration, 0.1)) { editing in
                scrubbing = editing
                if !editing { player?.currentTime = current }
            }
            .tint(Theme.accent)

            Text("\(fmt(current)) / \(fmt(duration))")
                .font(.subheadline).foregroundStyle(Theme.secondaryText)
                .monospacedDigit()
        }
        .onAppear(perform: load)
        .onDisappear { player?.stop() }
        .onReceive(tick) { _ in
            guard let p = player, isPlaying, !scrubbing else { return }
            current = p.currentTime
            if !p.isPlaying { isPlaying = false; current = 0 }
        }
    }

    private func load() {
        player = try? AVAudioPlayer(contentsOf: url)
        failed = player == nil
        player?.prepareToPlay()
        duration = max(player?.duration ?? 1, 0.1)
    }

    private func toggle() {
        guard let p = player else { return }
        if p.isPlaying { p.pause(); isPlaying = false }
        else { p.play(); isPlaying = true }
    }

    private func fmt(_ t: Double) -> String {
        let s = Int(t.rounded()); return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Speaker-name helpers for diarized conferences: distinct labels in a transcript + the persisted
/// label→name map (stored as JSON on `Conference.speakerNames`).
enum SpeakerNames {
    /// A "Speaker: text" line — any speaker label ("Я", "Собеседник 1", …), not a fixed set. The one
    /// parser shared by the transcript view and the file export, so both label lines identically.
    static func speakerLine(_ line: some StringProtocol) -> (speaker: String, text: String)? {
        guard let range = line.range(of: ": "), range.lowerBound != line.startIndex else { return nil }
        let speaker = String(line[line.startIndex..<range.lowerBound])
        // Guard against false positives (a colon deep in a sentence): labels are short.
        guard speaker.count <= 20, !speaker.contains(".") else { return nil }
        return (speaker, String(line[range.upperBound...]))
    }

    /// Distinct "Speaker:" labels in order of first appearance ("Я", "Собеседник 1", …).
    static func labels(in transcript: String) -> [String] {
        var seen = Set<String>(), ordered: [String] = []
        for line in transcript.split(separator: "\n") {
            guard let label = speakerLine(line)?.speaker else { continue }
            if seen.insert(label).inserted { ordered.append(label) }
        }
        return ordered
    }

    /// Labels are stored as "Я" / "Собеседник 2" and shown in the interface language.
    static func display(_ label: String, _ names: [String: String] = [:]) -> String {
        if let name = names[label] { return name }
        if label == "Я" { return L10n.text("Me") }
        guard label.hasPrefix("Собеседник") else { return label }
        guard let number = Int(label.dropFirst("Собеседник ".count)) else { return L10n.text("Participant") }
        return L10n.text("Participant \(number)")
    }

    /// The transcript as it reads on screen.
    static func readable(_ conference: Conference) -> String {
        let names = decode(conference.speakerNames)
        return conference.transcript.split(separator: "\n").map { line in
            speakerLine(line).map { "\(display($0.speaker, names)): \($0.text)" } ?? String(line)
        }.joined(separator: "\n")
    }

    static func decode(_ json: String) -> [String: String] {
        guard let data = json.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }

    static func encode(_ map: [String: String]) -> String {
        guard let data = try? JSONEncoder().encode(map) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// App-owned work and status survive navigation, isolated by the recording's stable UUID.
@MainActor
@Observable
final class EchoCleaningStore {
    struct Entry {
        var task: Task<Void, Never>?
        var errorMessage: String?
        var audioVersion = 0
    }

    private var entries: [UUID: Entry] = [:]

    subscript(id: UUID) -> Entry { entries[id] ?? Entry() }

    func clean(_ conference: Conference, in modelContext: ModelContext) {
        let id = conference.id
        guard entries[id]?.task == nil,
              let inputURL = conference.audioURL,
              let directory = try? AppConstants.conferenceRecordingsDirectory() else { return }

        let baseName = inputURL.deletingPathExtension().lastPathComponent
        let outputFileName = "\(baseName)-aec3.m4a"
        let outputURL = directory.appendingPathComponent(outputFileName)
        // A cancelled worker may finish later; only this task can publish its staging file.
        let stagingURL = directory.appendingPathComponent(".\(baseName)-\(UUID().uuidString).m4a")
        entries[id, default: Entry()].errorMessage = nil
        entries[id, default: Entry()].task = Task { @MainActor in
            defer {
                try? FileManager.default.removeItem(at: stagingURL)
                if !Task.isCancelled { entries[id]?.task = nil }
            }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    _ = try ConferenceEchoCleaner.clean(inputURL: inputURL, outputURL: stagingURL)
                }
                try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                // Re-fetch after suspension. Never publish a file or write to a deleted model.
                let descriptor = FetchDescriptor<Conference>(predicate: #Predicate { $0.id == id })
                guard let savedConference = try modelContext.fetch(descriptor).first,
                      !savedConference.isDeleted, savedConference.modelContext === modelContext else { return }
                if FileManager.default.fileExists(atPath: outputURL.path) {
                    _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: stagingURL)
                } else {
                    try FileManager.default.moveItem(at: stagingURL, to: outputURL)
                }
                savedConference.echoCleanedAudioFileName = outputFileName
                try modelContext.save()
                entries[id]?.audioVersion += 1
            } catch is CancellationError {
                // Deleting the recording cancels silently.
            } catch {
                Log.asr.error("echo cleaning failed: \(String(describing: error), privacy: .public)")
                let reason = (error as? ConferenceEchoCleaningError ?? .processingFailed).localizedDescription
                if !Task.isCancelled { entries[id]?.errorMessage = L10n.key(reason) }
            }
        }
    }

    func remove(_ id: UUID) {
        entries[id]?.task?.cancel()
        entries.removeValue(forKey: id)
    }
}
