import Foundation
import AppKit
import Observation
import SwiftData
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
    @ObservationIgnored var modelContainer: ModelContainer?
    @ObservationIgnored private let queue: TranscriptionQueue
    @ObservationIgnored private var persistedIDs = Set<UUID>()
    @ObservationIgnored private var consumer: Task<Void, Never>?

    init(queue: TranscriptionQueue) { self.queue = queue }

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
                    if case .done(let text) = job.state, self.persistedIDs.insert(job.id).inserted {
                        self.persist(job, text: text)
                    }
                }
                self.jobs = jobs
            }
        }
    }

    func recordID(for jobID: UUID) -> UUID? { savedRecordIDs[jobID] }

    func enqueue(_ urls: [URL], mode: TranscriptionJob.Mode? = nil) {
        for url in urls {
            let selected: TranscriptionJob.Mode
            if let mode { selected = mode }
            else {
                let alert = NSAlert()
                alert.messageText = url.lastPathComponent
                alert.informativeText = "Выберите формат расшифровки. Разделение по спикерам работает локально и занимает больше времени. При первом запуске потребуется скачать модели."
                alert.addButton(withTitle: "Обычный текст")
                alert.addButton(withTitle: "По спикерам")
                alert.addButton(withTitle: "Отмена")
                switch alert.runModal() {
                case .alertFirstButtonReturn: selected = .plain
                case .alertSecondButtonReturn: selected = .speakers
                default: continue
                }
            }
            Task { await queue.enqueue([url], mode: selected) }
        }
    }

    func retry(_ id: UUID) {
        Task { await queue.retry(id) }
    }

    func remove(_ id: UUID) {
        Task { await queue.remove(id) }
    }

    /// Copies the source file off-main, then saves the FileTranscription on the main context and
    /// remembers its id so the finished card row can link to it.
    private func persist(_ job: TranscriptionJob, text: String) {
        guard let container = modelContainer else { return }
        let original = job.url
        let jobID = job.id
        Task.detached {
            var stored = ""
            if let dir = try? AppConstants.fileTranscriptionsDirectory() {
                let dest = dir.appendingPathComponent("\(UUID().uuidString)-\(original.lastPathComponent)")
                if (try? FileManager.default.copyItem(at: original, to: dest)) != nil {
                    stored = dest.lastPathComponent
                }
            }
            let storedName = stored
            await MainActor.run {
                let record = FileTranscription(
                    title: original.deletingPathExtension().lastPathComponent,
                    transcript: text,
                    originalName: original.lastPathComponent,
                    storedFileName: storedName)
                if job.mode == .speakers {
                    do { try record.replaceTurns(job.turns) }
                    catch { return }
                }
                container.mainContext.insert(record)
                try? container.mainContext.save()
                self.savedRecordIDs[jobID] = record.id
            }
        }
    }
}
