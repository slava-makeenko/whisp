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
    @Environment(FileQueueModel.self) private var queue
    @Environment(SummaryStore.self) private var summaryStore
    @Environment(AppRuntime.self) private var runtime
    @State private var pendingDeletion: FileTranscription?
    @State private var focus: SearchRequest?
    @State private var dropTargeted = false
    @Query(sort: \FileTranscription.createdAt, order: .reverse) private var files: [FileTranscription]
    @State private var selection: UUID?
    @State private var searchText = ""

    private var selected: FileTranscription? { files.first { $0.id == selection } }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    Button { queue.pickFiles() } label: {
                        Label("Add file", systemImage: "plus").frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.whisp(.prominent))
                    if !queue.jobs.isEmpty {
                        ViewThatFits(in: .vertical) {
                            FileJobsList()
                            ScrollView { FileJobsList() }
                        }
                        .frame(maxHeight: 280)
                        .fixedSize(horizontal: false, vertical: queue.jobs.count < 4)
                    }
                }
                .padding(12)
                list
            }
            .frame(width: 300)
            Divider()
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.windowBG)
        .searchable(text: $searchText, prompt: "Search")
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.accent, lineWidth: 2).padding(6).allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { queue.enqueue($0); return true }
        .onAppear { if !showRequested(), selection == nil { selection = files.first?.id } }
        .onChange(of: queue.requestedRecordID) { showRequested() }
        .onChange(of: runtime.searchRequest) { showRequested() }
        .onChange(of: selection) { _, id in if focus?.hit.recordID != id { focus = nil } }
        .onChange(of: filtered.map(\.id)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
        .confirmationDialog("Delete this transcription?", isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
                            presenting: pendingDeletion) { file in
            Button("Delete", role: .destructive) { delete(file) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The transcript and whisp's copy of the file will be deleted. Your original file stays where it is.")
        }
    }

    /// Selects the record another section asked for ("Open" on a finished job, a ⌘K search result).
    @discardableResult private func showRequested() -> Bool {
        if let request = runtime.takeSearchRequest(for: .file) {
            searchText = request.query
            selection = request.hit.recordID
            focus = request
            return true
        }
        guard let id = queue.requestedRecordID else { return false }
        queue.requestedRecordID = nil
        searchText = ""
        selection = id
        return true
    }

    private var filtered: [FileTranscription] {
        searchText.isEmpty ? files : files.filter {
            [$0.title, $0.transcript, $0.originalName, $0.summary, ((try? $0.speakerNames()) ?? [:]).values.joined(separator: "\n")]
                .match(searchText)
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
                            .selectableRow(selected: selection == file.id)
                    }
                } header: {
                    if Calendar.current.isDateInToday(section.day) { Text("Today") }
                    else if Calendar.current.isDateInYesterday(section.day) { Text("Yesterday") }
                    else { Text(section.day, format: .dateTime.day().month(.wide).year()) }
                }
            }
        }
        .scrolls(to: selection)
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(Theme.windowBG)
        .overlay {
            if files.isEmpty {
                ContentUnavailableView {
                    Label("No file transcriptions yet.", systemImage: "doc.text")
                } description: {
                    Text("Drop audio or video here, or press Add file.")
                }
            } else if filtered.isEmpty {
                ContentUnavailableView("No search results", systemImage: "magnifyingglass",
                                       description: Text("Try another search."))
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let file = selected {
            FileDetail(file: file, query: searchText, focus: focus) { pendingDeletion = file }.id(file.id)
        } else {
            Text("Select a transcription")
                .font(.title3).foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func delete(_ file: FileTranscription) {
        summaryStore.remove(file.id)
        if let url = file.fileURL { try? FileManager.default.removeItem(at: url) }
        let nextID = filtered.first { $0.id != file.id }?.id
        modelContext.delete(file)
        modelContext.saveOrWarn()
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
    let query: String
    /// The search result that led here.
    let focus: SearchRequest?
    let onDelete: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(FileQueueModel.self) private var fileQueue
    @State private var player: AVPlayer?
    @State private var turns: [FileTranscriptTurn] = []
    /// Decoded once: looking a name up in the record parses the whole transcript.
    @State private var speakerNames: [String: String] = [:]
    @State private var editingSpeaker: String?
    @State private var speakerName = ""
    @State private var errorMessage: String?
    @State private var confirmingRemoval = false
    @State private var isEditingTitle = false
    @State private var draftTitle = ""
    @FocusState private var titleFocused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            page.task(id: focus) {
                guard let hit = focus?.hit, let line = hit.line else { return }
                if let start = hit.start { seek(to: start) }
                proxy.scrollTo(line, anchor: .center)
                // A page that has just opened gets its lines a moment later.
                try? await Task.sleep(for: .milliseconds(100))
                proxy.scrollTo(line, anchor: .center)
            }
        }
    }

    private func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                attachedFile
                if let player { FileAudioPlayer(player: player).frame(height: 160) }
                if file.fileURL == nil {
                    Text("The attached file was removed, so it can't be played or processed again.")
                        .font(.callout).foregroundStyle(Theme.secondaryText)
                }
                if file.transcript.isEmpty {
                    Text("No transcript.").font(.body).foregroundStyle(Theme.secondaryText)
                } else {
                    TranscriptSummaryView(id: file.id, transcript: (try? file.dialogueText(label: Self.label)) ?? file.transcript,
                                          summary: file.summary, save: saveSummary)
                    if turns.isEmpty {
                        Text(file.transcript.highlighting(query)).textSelection(.enabled)
                            .font(.title3).foregroundStyle(Theme.primaryText)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(Array(turns.enumerated()), id: \.offset) { _, turn in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Button(FileTranscription.timestamp(turn.start)) {
                                            seek(to: turn.start)
                                            player?.play()
                                        }.buttonStyle(.whisp(.link)).monospacedDigit().disabled(player == nil).help("Play from here")
                                        Button(speakerNames[turn.speakerID] ?? turn.speakerID) {
                                            editingSpeaker = turn.speakerID
                                            speakerName = speakerNames[turn.speakerID] ?? ""
                                        }.buttonStyle(.whisp(.link)).help("Rename speaker")
                                    }
                                    Text(turn.text.highlighting(query)).textSelection(.enabled).font(.title3)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                            }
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
            do { turns = try file.transcriptTurns(); speakerNames = try file.speakerDisplayNames(label: Self.label) } catch { errorMessage = error.localizedDescription }
            if let url = file.fileURL, FileManager.default.fileExists(atPath: url.path) { player = AVPlayer(url: url) }
        }
        .onDisappear { player?.pause(); player = nil }
        .alert("Speaker name", isPresented: Binding(get: { editingSpeaker != nil }, set: { if !$0 { editingSpeaker = nil } })) {
            TextField("Name", text: $speakerName)
            Button("Save") {
                guard let id = editingSpeaker else { return }
                do { try file.renameSpeaker(id, to: speakerName); try modelContext.save(); speakerNames = try file.speakerDisplayNames(label: Self.label) }
                catch { errorMessage = error.localizedDescription }
                editingSpeaker = nil
            }
            Button("Cancel", role: .cancel) { editingSpeaker = nil }
        }
        .alert("That didn't work", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private static func label(_ number: Int) -> String { L10n.text("Speaker \(number)") }

    /// Runs when the summary is ready, possibly long after this page is gone.
    private var saveSummary: @MainActor (String) throws -> Void {
        let id = file.id, context = modelContext
        return { summary in
            let record = try context.fetch(FetchDescriptor<FileTranscription>(predicate: #Predicate { $0.id == id })).first
            record?.summary = summary
            try context.save()
        }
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
                        Button("Done", action: commitTitle).buttonStyle(.whisp(.link))
                    } else {
                        Text(file.title.isEmpty ? file.originalName : file.title)
                            .font(.title2.weight(.semibold)).foregroundStyle(Theme.primaryText)
                        Button("Rename", systemImage: "pencil") { draftTitle = file.title; isEditingTitle = true }
                            .help("Rename")
                    }
                }
                Text(file.createdAt, format: .dateTime.day().month().year().hour().minute())
                    .font(.callout.monospacedDigit()).foregroundStyle(Theme.secondaryText)
            }
            Spacer()
            if !file.transcript.isEmpty {
                Button("Copy transcript", systemImage: "doc.on.doc", action: copyTranscript)
                    .help("Copy transcript")
                Button("Save transcript", systemImage: "square.and.arrow.down", action: exportTranscript)
                    .help("Save transcript as plain text")
            }
            Button("Delete transcription", systemImage: "trash", role: .destructive, action: onDelete)
                .help("Delete transcription")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.whisp(.quiet))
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
                Button("Split by speaker") { fileQueue.reprocessBySpeaker(url, name: file.originalName) }
                    .buttonStyle(.whisp())
                    .disabled(fileQueue.jobs.contains { $0.url == url && !$0.isFinished })
                    .help("Makes a separate transcript and keeps this one")
                Button("Open") { NSWorkspace.shared.open(url) }.buttonStyle(.whisp(.link))
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(.whisp(.link))
                Button("Remove attached file", systemImage: "xmark") { confirmingRemoval = true }
                    .labelStyle(.iconOnly).buttonStyle(.whisp(.quiet)).help("Remove attached file")
            }
            .font(.callout)
            .confirmationDialog("Remove the attached file?", isPresented: $confirmingRemoval) {
                Button("Remove", role: .destructive) { removeFile(url) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("whisp's copy will be deleted; the transcript stays.")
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
        modelContext.saveOrWarn()
    }

    private func copyTranscript() {
        do {
            Feedback.shared.copy(try file.dialogueText(label: Self.label), confirmation: L10n.text("Transcript copied"))
        } catch { errorMessage = error.localizedDescription }
    }

    private func exportTranscript() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "\(file.title.isEmpty ? L10n.text("Transcript") : file.title).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Feedback.shared.perform(success: L10n.text("Transcript saved"), failure: L10n.text("Couldn't save the transcript.")) {
            try file.dialogueText(label: Self.label).write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func removeFile(_ url: URL) {
        player?.pause()
        player = nil
        try? FileManager.default.removeItem(at: url)
        file.storedFileName = ""
        modelContext.saveOrWarn()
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
