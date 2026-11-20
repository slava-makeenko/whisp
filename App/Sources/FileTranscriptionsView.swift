import SwiftUI
import SwiftData
import AppKit
import AVKit
import UniformTypeIdentifiers
import WhispCore

/// The "Files" sidebar tab: transcriptions of dropped audio/video files. Master list on the left,
/// detail (rename, transcript, attached file) on the right.
struct FileTranscriptionsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \FileTranscription.createdAt, order: .reverse) private var files: [FileTranscription]
    @State private var selection: UUID?
    @State private var searchText = ""

    private var selected: FileTranscription? { files.first { $0.id == selection } }

    var body: some View {
        HStack(spacing: 0) {
            list.frame(width: 300)
            Divider()
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.windowBG)
        .searchable(text: $searchText, prompt: "Search")
        .onAppear { if selection == nil { selection = files.first?.id } }
        .onChange(of: filtered.map(\.id)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .whispOpenFiles)) { note in
            if let id = note.object as? UUID { searchText = ""; selection = id }
        }
    }

    private var filtered: [FileTranscription] {
        searchText.isEmpty ? files : files.filter {
            $0.title.range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
                || $0.transcript.range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
                || $0.originalName.range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
        }
    }

    private var sections: [(day: Date, items: [FileTranscription])] {
        Dictionary(grouping: filtered) { Calendar.current.startOfDay(for: $0.createdAt) }
            .map { (day: $0.key, items: $0.value) }
            .sorted { $0.day > $1.day }
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(sections, id: \.day) { section in
                Section {
                    ForEach(section.items) { file in
                        FileRow(file: file)
                            .tag(file.id)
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
            if files.isEmpty {
                ContentUnavailableView {
                    Label("No file transcriptions yet.", systemImage: "doc.text")
                } description: {
                    Text("Drop audio or video on Home to transcribe it.")
                }
            } else if filtered.isEmpty {
                ContentUnavailableView("No search results", systemImage: "magnifyingglass",
                                       description: Text("Try another search."))
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let file = selected {
            FileDetail(file: file) { delete(file) }.id(file.id)
        } else {
            Text("Select a transcription")
                .font(.title3).foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func delete(_ file: FileTranscription) {
        if let url = file.fileURL { try? FileManager.default.removeItem(at: url) }
        let nextID = filtered.first { $0.id != file.id }?.id
        modelContext.delete(file)
        try? modelContext.save()
        selection = nextID
    }
}

private struct FileRow: View {
    let file: FileTranscription

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(file.title.isEmpty ? file.originalName : file.title)
                .font(.body.weight(.semibold)).foregroundStyle(Theme.primaryText).lineLimit(1)
            Text(file.transcript)
                .font(.callout).foregroundStyle(Theme.secondaryText).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }
}

private struct FileDetail: View {
    @Bindable var file: FileTranscription
    let onDelete: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(FileQueueModel.self) private var fileQueue
    @State private var reprocessingQueued = false
    @State private var player: AVPlayer?
    @State private var turns: [FileTranscriptTurn] = []
    @State private var editingSpeaker: String?
    @State private var speakerName = ""
    @State private var errorMessage: String?
    @State private var isEditingTitle = false
    @State private var draftTitle = ""
    @FocusState private var titleFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                attachedFile
                if reprocessingQueued {
                    Text("Добавлено в очередь. Прогресс — на Home; результат появится отдельной записью в Files.")
                        .font(.callout).foregroundStyle(Theme.secondaryText)
                }
                if let player { FileAudioPlayer(player: player).frame(height: 160) }
                if file.fileURL == nil {
                    Text("Оригинал удалён: воспроизведение и повторная обработка недоступны.")
                        .font(.callout).foregroundStyle(Theme.secondaryText)
                }
                if file.transcript.isEmpty {
                    Text("No transcript.").font(.body).foregroundStyle(Theme.secondaryText)
                } else {
                    TranscriptSummaryView(transcript: file.transcript, summary: $file.summary) {
                        try? modelContext.save()
                    }
                    if turns.isEmpty {
                        Text(file.transcript).textSelection(.enabled)
                            .font(.title3).foregroundStyle(Theme.primaryText)
                    } else {
                        ForEach(Array(turns.enumerated()), id: \.offset) { _, turn in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Button(FileTranscription.timestamp(turn.start)) {
                                        player?.seek(to: CMTime(seconds: turn.start, preferredTimescale: 600),
                                                     toleranceBefore: .zero, toleranceAfter: .zero)
                                        player?.play()
                                    }.disabled(player == nil)
                                    Button((try? file.speakerDisplayName(turn.speakerID)) ?? turn.speakerID) {
                                        editingSpeaker = turn.speakerID
                                        speakerName = (try? file.speakerDisplayName(turn.speakerID)) ?? ""
                                    }.buttonStyle(.borderless).help("Переименовать спикера")
                                }
                                Text(turn.text).textSelection(.enabled).font(.title3)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                        }
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.windowBG)
        .onAppear {
            do { turns = try file.transcriptTurns() } catch { errorMessage = error.localizedDescription }
            if let url = file.fileURL, FileManager.default.fileExists(atPath: url.path) { player = AVPlayer(url: url) }
        }
        .onDisappear { player?.pause(); player = nil }
        .alert("Имя спикера", isPresented: Binding(get: { editingSpeaker != nil }, set: { if !$0 { editingSpeaker = nil } })) {
            TextField("Имя", text: $speakerName)
            Button("Сохранить") {
                guard let id = editingSpeaker else { return }
                do { try file.renameSpeaker(id, to: speakerName); try modelContext.save() }
                catch { errorMessage = error.localizedDescription }
                editingSpeaker = nil
            }
            Button("Отмена", role: .cancel) { editingSpeaker = nil }
        }
        .alert("Не удалось выполнить действие", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    if isEditingTitle {
                        TextField("Title", text: $draftTitle)
                            .textFieldStyle(.roundedBorder)
                            .font(.title2.weight(.semibold)).foregroundStyle(Theme.primaryText)
                            .focused($titleFocused)
                            .onSubmit(commitTitle)
                        Button(action: commitTitle) {
                            Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(Theme.accent)
                        }
                        .buttonStyle(.borderless).help("Done")
                    } else {
                        Text(file.title.isEmpty ? file.originalName : file.title)
                            .font(.title2.weight(.semibold)).foregroundStyle(Theme.primaryText)
                        Button { draftTitle = file.title; isEditingTitle = true } label: {
                            Image(systemName: "pencil").font(.body).foregroundStyle(Theme.secondaryText)
                        }
                        .buttonStyle(.borderless).help("Rename")
                    }
                }
                Text(file.createdAt, format: .dateTime.day().month().year().hour().minute())
                    .font(.callout.monospacedDigit()).foregroundStyle(Theme.secondaryText)
            }
            Spacer()
            if !file.transcript.isEmpty {
                Button("Экспорт") { exportTranscript() }.buttonStyle(.borderless)
                Button(action: copyTranscript) { Image(systemName: "doc.on.doc").font(.body) }
                    .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
                    .help("Copy transcript")
            }
            Button(action: onDelete) { Image(systemName: "trash").font(.body) }
                .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
                .help("Delete transcription")
        }
        .onChange(of: isEditingTitle) { _, editing in titleFocused = editing }
        .onChange(of: titleFocused) { _, focused in if !focused && isEditingTitle { commitTitle() } }
        .onDisappear { if isEditingTitle { commitTitle() } }
    }

    @ViewBuilder private var attachedFile: some View {
        if let url = file.fileURL, FileManager.default.fileExists(atPath: url.path) {
            HStack(spacing: 10) {
                Image(systemName: "paperclip").font(.body).foregroundStyle(Theme.secondaryText)
                Text(file.originalName).font(.body).foregroundStyle(Theme.primaryText).lineLimit(1)
                Spacer()
                Button("Разделить по спикерам") {
                    fileQueue.enqueue([url], mode: .speakers)
                    reprocessingQueued = true

                }.disabled(reprocessingQueued).help("Создать отдельную расшифровку, сохранив текущую запись и оригинал")
                Button("Open") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.borderless).font(.callout.weight(.medium)).foregroundStyle(Theme.accent)
                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .buttonStyle(.borderless).font(.callout.weight(.medium)).foregroundStyle(Theme.secondaryText)
                Button { removeFile(url) } label: { Image(systemName: "xmark.circle").font(.body) }
                    .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText).help("Remove attached file")
            }
        } else if !file.storedFileName.isEmpty {
            // Stored name set but file missing on disk.
            Text("Attached file unavailable.").font(.callout).foregroundStyle(Theme.mutedText)
        }
    }

    private func commitTitle() {
        guard isEditingTitle else { return }
        file.title = draftTitle
        isEditingTitle = false
        try? modelContext.save()
    }

    private func copyTranscript() {
        do {
            let text = try file.dialogueText()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } catch { errorMessage = error.localizedDescription }
    }

    private func exportTranscript() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "\(file.title.isEmpty ? "Transcript" : file.title).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try file.dialogueText().write(to: url, atomically: true, encoding: .utf8) }
        catch { errorMessage = error.localizedDescription }
    }

    private func removeFile(_ url: URL) {
        player?.pause()
        player = nil
        try? FileManager.default.removeItem(at: url)
        file.storedFileName = ""
        try? modelContext.save()
    }
}

/// Use native AVKit rather than the SwiftUI player overlay, whose metadata crashes on macOS 26.6.2.
private struct FileAudioPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
