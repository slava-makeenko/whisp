import SwiftUI
import Observation
import SwiftData
import AVFoundation
import AppKit
import UniformTypeIdentifiers
import WhispCore
import WhispAudio

/// The "Conference" sidebar tab: recordings made in Conference Mode, each with its transcript and a
/// player for the captured audio. Master list on the left, detail (player + transcript) on the right.
struct ConferencesView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(EchoCleaningStore.self) private var echoCleaningStore
    @Query(sort: \Conference.createdAt, order: .reverse) private var conferences: [Conference]
    @State private var selection: UUID?
    @State private var searchText = ""

    private var selected: Conference? { conferences.first { $0.id == selection } }

    var body: some View {
        HStack(spacing: 0) {
            list.frame(width: 300)
            Divider()
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.windowBG)
        .searchable(text: $searchText, prompt: "Search")
        .onAppear { if selection == nil { selection = conferences.first?.id } }
        .onChange(of: filtered.map(\.id)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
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
                    Label("No conference recordings yet.", systemImage: "person.2.wave.2")
                } description: {
                    Text("Press your Conference hotkey (set in Settings → General) to record a meeting — your mic + the system audio. The first time, macOS asks for Audio Recording permission.")
                } actions: {
                    Button("Open Privacy Settings") { Self.openPrivacySettings() }
                        .buttonStyle(.bordered)
                }
            } else if filtered.isEmpty {
                ContentUnavailableView("No search results", systemImage: "magnifyingglass",
                                       description: Text("Try another search."))
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let conf = selected {
            ConferenceDetail(conference: conf) { delete(conf) }.id(conf.id)
        } else {
            Text("Select a conference")
                .font(.title3).foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func delete(_ conf: Conference) {
        echoCleaningStore.remove(conf.id)
        if let url = conf.audioURL { try? FileManager.default.removeItem(at: url) }
        if let url = conf.echoCleanedAudioURL { try? FileManager.default.removeItem(at: url) }
        let nextID = filtered.first { $0.id != conf.id }?.id
        modelContext.delete(conf)
        try? modelContext.save()
        selection = nextID
    }

    private static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct ConferenceRow: View {
    let conference: Conference

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(conference.title.isEmpty ? "Conference" : conference.title)
                .font(.body.weight(.semibold)).foregroundStyle(Theme.primaryText).lineLimit(1)
            Text(conference.transcript.isEmpty ? "Transcribing…" : conference.transcript)
                .font(.callout).foregroundStyle(Theme.secondaryText).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }
}

private struct ConferenceDetail: View {
    private enum AudioVersion: String, CaseIterable, Identifiable {
        case original, cleaned
        var id: Self { self }
        var title: String { self == .original ? "Original" : "Echo cleaned" }
    }

    @Bindable var conference: Conference
    let onDelete: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(EchoCleaningStore.self) private var echoCleaningStore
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
                                TextField("Conference", text: $draftTitle)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.title2.weight(.semibold))
                                    .foregroundStyle(Theme.primaryText)
                                    .focused($titleFocused)
                                    .onSubmit(commitTitle)
                                Button(action: commitTitle) {
                                    Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.borderless).help("Done")
                            } else {
                                Text(conference.title.isEmpty ? "Conference" : conference.title)
                                    .font(.title2.weight(.semibold)).foregroundStyle(Theme.primaryText)
                                Button { draftTitle = conference.title; isEditingTitle = true } label: {
                                    Image(systemName: "pencil").font(.body).foregroundStyle(Theme.secondaryText)
                                }
                                .buttonStyle(.borderless).help("Rename")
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
                        Button(action: copyTranscript) { Image(systemName: "doc.on.doc").font(.body) }
                            .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
                            .help("Copy transcript")
                        Button(action: saveTranscript) { Image(systemName: "square.and.arrow.down").font(.body) }
                            .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
                            .help("Save transcript as Markdown or plain text")
                    }
                    Button(action: onDelete) { Image(systemName: "trash").font(.body) }
                        .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
                        .help("Delete")
                }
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
                                    ProgressView().controlSize(.small)
                                    Text("Cleaning echo…")
                                } else {
                                    Label(cleanedAudioExists ? "Clean audio again" : "Clean Audio Echo",
                                          systemImage: "waveform")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isCleaningEcho)

                            Text("Audio only · transcript stays unchanged · original is kept")
                                .font(.subheadline)
                                .foregroundStyle(Theme.secondaryText)
                        }

                        if let echoCleaningError {
                            Text(echoCleaningError)
                                .font(.subheadline)
                                .foregroundStyle(Theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if conference.transcript.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Transcribing…").font(.body).foregroundStyle(Theme.secondaryText)
                    }
                } else {
                    speakersSection
                    TranscriptSummaryView(transcript: conference.transcript, summary: $conference.summary) {
                        try? modelContext.save()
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
                        Button("Done", action: commitSpeakerNames)
                            .font(.callout.weight(.medium)).foregroundStyle(Theme.accent)
                            .buttonStyle(.borderless)
                    }
                    ForEach(labels, id: \.self) { label in
                        HStack(spacing: 10) {
                            Text(label).font(.body).foregroundStyle(Theme.secondaryText)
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
                    Label("Rename speakers", systemImage: "person.crop.circle")
                        .font(.callout.weight(.medium)).foregroundStyle(Theme.accent)
                }
                .buttonStyle(.borderless)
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
        try? modelContext.save()
        withAnimation(.easeOut(duration: 0.15)) { isRenamingSpeakers = false }
    }

    private func commitTitle() {
        guard isEditingTitle else { return }
        conference.title = draftTitle
        isEditingTitle = false
        try? modelContext.save()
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
        return minutes > 0 ? "\(minutes) min \(seconds) s" : "\(seconds) s"
    }

    /// Copies what the .txt export writes: the record's current title, its metadata, and the
    /// transcript with the speaker names as renamed.
    private func copyTranscript() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(plainTextExport, forType: .string)
    }

    /// Saves the transcript to disk. The save panel offers Markdown and plain text; the extension of
    /// the chosen file decides how it's rendered. Speakers are written with their custom names, so the
    /// file matches what's on screen.
    private func saveTranscript() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText]
        panel.title = "Save Transcript"
        panel.prompt = "Save"
        panel.nameFieldLabel = "Save as:"
        panel.canCreateDirectories = true
        // Pre-filled with the record's current title — editable, so the file can be named anything.
        panel.nameFieldStringValue = Self.exportFileName(conference.title) + ".md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = url.pathExtension.lowercased() == "txt" ? plainTextExport : markdownExport
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private var markdownExport: String {
        let names = SpeakerNames.decode(conference.speakerNames)
        var out = ["# \(conference.title.isEmpty ? "Conference" : conference.title)", "", metaLine]
        if !conference.summary.isEmpty { out += ["", "## Summary", "", conference.summary] }
        out += ["", "## Transcript", ""]
        for line in conference.transcript.split(separator: "\n").map(String.init) {
            if let turn = SpeakerNames.speakerLine(line) {
                out.append("**\(names[turn.speaker] ?? turn.speaker):** \(turn.text)")
            } else {
                out.append(line)
            }
            out.append("")   // blank line between turns so Markdown keeps them apart
        }
        return out.joined(separator: "\n")
    }

    private var plainTextExport: String {
        let names = SpeakerNames.decode(conference.speakerNames)
        var out = [conference.title.isEmpty ? "Conference" : conference.title, metaLine]
        if !conference.summary.isEmpty { out += ["", "Summary", "-------", conference.summary] }
        out += ["", "Transcript", "----------"]
        for line in conference.transcript.split(separator: "\n").map(String.init) {
            if let turn = SpeakerNames.speakerLine(line) {
                out.append("\(names[turn.speaker] ?? turn.speaker): \(turn.text)")
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    private var metaLine: String {
        let date = conference.createdAt.formatted(date: .abbreviated, time: .shortened)
        return conference.durationMs > 0 ? "\(date) · \(durationText)" : date
    }

    /// Finder-safe base name: the title minus the separators macOS mangles in file names.
    private static func exportFileName(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Conference" : trimmed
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
                    (Text((names[turn.speaker] ?? turn.speaker) + "  ")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(speakerColor(turn.speaker))   // colour by original label (stable)
                     + Text(turn.text)
                        .font(.title3)
                        .foregroundStyle(Theme.primaryText))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(line)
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
    private let tick = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 12) {
            Button(action: toggle) {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.largeTitle).foregroundStyle(Theme.accent)
            }
            .buttonStyle(.borderless)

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
                if !Task.isCancelled { entries[id]?.errorMessage = error.localizedDescription }
            }
        }
    }

    func remove(_ id: UUID) {
        entries[id]?.task?.cancel()
        entries.removeValue(forKey: id)
    }
}
