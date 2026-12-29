import Foundation
import AppKit
import Observation
import SwiftData
import UniformTypeIdentifiers
import WhispCore

/// Observable bridge over the actor-based `TranscriptionQueue` for SwiftUI. When a job finishes, its
/// file is copied into storage and saved as a `FileTranscription` (Files history), then dropped from
/// the in-progress card.
@MainActor
@Observable
final class FileQueueModel {
    private(set) var jobs: [TranscriptionJob] = []
    /// job.id → the saved `FileTranscription.id`, so a finished row links to its record in Files.
    private(set) var savedRecordIDs: [UUID: UUID] = [:]
    /// Finished jobs whose transcript couldn't be written to disk; it exists only in memory.
    private(set) var unsavedIDs = Set<UUID>()
    /// The record the Files section should show next; set before that section exists.
    var requestedRecordID: UUID?
    @ObservationIgnored var modelContainer: ModelContainer?
    @ObservationIgnored private let queue: TranscriptionQueue
    @ObservationIgnored private var persistedIDs = Set<UUID>()
    @ObservationIgnored private var consumer: Task<Void, Never>?

    init(queue: TranscriptionQueue) { self.queue = queue }

    /// The job being worked on, for the notch.
    var running: TranscriptionJob? { jobs.first { if case .running = $0.state { true } else { false } } }

    /// Starts the one long-lived consumer of `queue.updates`. Idempotent, and deliberately not a
    /// view `.task`: `updates` is single-consumer, so cancelling its consumer (the main window
    /// closing) finishes the stream for good — jobs would then never update or be saved.
    func start() {
        guard consumer == nil else { return }
        consumer = Task { [weak self, queue] in
            for await jobs in queue.updates {
                guard let self else { return }
                for job in jobs {
                    // Persist once on completion, but keep the row so it can link to the saved record.
                    // A file without speech leaves nothing to save; its row says so.
                    if case .done(let text) = job.state, !text.isEmpty, self.persistedIDs.insert(job.id).inserted {
                        self.persist(job, text: text)
                    }
                }
                self.jobs = jobs
            }
        }
    }

    // MARK: - Adding files

    /// Shows the file picker. Returns whether anything was added.
    @discardableResult
    func pickFiles() -> Bool {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audiovisualContent]
        panel.prompt = L10n.text("Transcribe")
        return panel.runModal() == .OK && enqueue(panel.urls)
    }

    /// Loads everything dropped at once, so the format is asked a single time.
    func enqueue(_ providers: [NSItemProvider]) {
        Task {
            var urls: [URL] = []
            for provider in providers {
                let url = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
                }
                if let url { urls.append(url) }
            }
            let dropped = urls
            Self.outsideMainQueue { [self] in enqueue(dropped) }
        }
    }

    /// A panel or alert opened from a task holds the main queue until it closes: dictation, meetings
    /// and progress would all freeze behind it. From the run loop they keep going.
    static func outsideMainQueue(_ action: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated(action) }
    }

    @discardableResult
    func enqueue(_ urls: [URL]) -> Bool {
        let supported = urls.filter {
            (try? $0.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.conforms(to: .audiovisualContent) == true
        }
        if supported.count < urls.count {
            let names = urls.filter { !supported.contains($0) }.map(\.lastPathComponent).joined(separator: ", ")
            Feedback.shared.toast(L10n.text("Not audio or video: \(names)"), .warning)
        }
        guard !supported.isEmpty else { return false }

        let alert = NSAlert()
        alert.messageText = supported.count == 1 ? supported[0].lastPathComponent : L10n.text("Files: \(supported.count)")
        alert.informativeText = L10n.text("Choose the transcript format. Telling speakers apart runs on this Mac and takes longer; the first time, its models are downloaded.")
        alert.addButton(withTitle: L10n.text("Plain Text"))
        alert.addButton(withTitle: L10n.text("By Speaker"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        let mode: TranscriptionJob.Mode
        switch alert.runModal() {
        case .alertFirstButtonReturn:  mode = .plain
        case .alertSecondButtonReturn: mode = .speakers
        default: return false
        }
        add(supported.map { TranscriptionJob(url: $0, mode: mode) })
        return true
    }

    /// Transcribes a saved record's stored copy again, by speaker.
    func reprocessBySpeaker(_ url: URL, name: String) {
        add([TranscriptionJob(url: url, name: name, mode: .speakers)])
    }

    private func add(_ jobs: [TranscriptionJob]) {
        Task { await queue.enqueue(jobs) }
    }

    func retry(_ id: UUID) {
        Task { await queue.retry(id) }
    }

    func remove(_ id: UUID) {
        Task { await queue.remove(id) }
    }

    // MARK: - Saving

    /// Tries again to write a transcript that didn't fit on the disk.
    func saveAgain(_ job: TranscriptionJob) {
        if case .done(let text) = job.state { persist(job, text: text) }
    }

    /// Saves the transcript at once, then copies the source file off-main: a big video takes a while,
    /// and quitting meanwhile must not cost the finished text.
    private func persist(_ job: TranscriptionJob, text: String) {
        guard let container = modelContainer else { return }
        let name = job.name
        let record = FileTranscription(title: (name as NSString).deletingPathExtension, transcript: text,
                                       originalName: name, storedFileName: "")
        if job.mode == .speakers {
            do { try record.replaceTurns(job.turns) }
            catch { Log.asr.error("speaker turns rejected, keeping plain text: \(String(describing: error), privacy: .public)") }
        }
        container.mainContext.insert(record)
        do {
            try container.mainContext.save()
        } catch {
            Log.asr.error("saving a file transcript failed: \(String(describing: error), privacy: .public)")
            container.mainContext.delete(record)
            unsavedIDs.insert(job.id)
            return
        }
        unsavedIDs.remove(job.id)
        savedRecordIDs[job.id] = record.id
        let id = record.id
        Task {
            let original = job.url
            let stored = await Task.detached { () -> String? in
                guard let dir = try? AppConstants.fileTranscriptionsDirectory() else { return nil }
                let dest = dir.appendingPathComponent("\(UUID().uuidString)-\(name)")
                return (try? FileManager.default.copyItem(at: original, to: dest)) == nil ? nil : dest.lastPathComponent
            }.value

            guard let stored else {
                Feedback.shared.toast(L10n.text("The transcript is saved, but \(name) couldn't be copied into whisp."), .warning)
                return
            }
            let saved = try? container.mainContext.fetch(FetchDescriptor<FileTranscription>(predicate: #Predicate { $0.id == id })).first
            guard let saved else {   // deleted meanwhile
                if let dir = try? AppConstants.fileTranscriptionsDirectory() {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(stored))
                }
                return
            }
            saved.storedFileName = stored
            container.mainContext.saveOrWarn()
        }
    }
}
