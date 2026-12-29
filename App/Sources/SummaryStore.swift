import Foundation
import Observation
import WhispLLM

/// Summaries being generated. Owned by the app, so leaving the page neither stops nor hides them.
@MainActor
@Observable
final class SummaryStore {
    struct Entry {
        var task: Task<Void, Never>?
        var progress = ""
        var error: String?
        var needsKey = false
    }

    private var entries: [UUID: Entry] = [:]

    subscript(id: UUID) -> Entry { entries[id] ?? Entry() }

    /// `save` must look its record up again: it may be gone by the time the summary is ready.
    func generate(for id: UUID, transcript: String, save: @escaping @MainActor (String) throws -> Void) {
        guard entries[id]?.task == nil else { return }
        entries[id] = Entry(task: Task { [weak self] in
            var failure: String?
            var needsKey = false
            do {
                let summary = try await TranscriptSummarizer.summarize(transcript) { self?.entries[id]?.progress = $0 }
                try Task.checkCancellation()
                do { try save(summary) } catch { failure = L10n.text("Couldn't save the summary. Check free disk space.") }
            } catch is CancellationError {
                return
            } catch SummarizerError.noKey {
                needsKey = true
                failure = L10n.text("Connect a cloud key in Settings → AI to generate summaries.")
            } catch {
                let provider = TranscriptSummarizer.provider.displayName
                failure = L10n.text("\(TextPipeline.reason(error, provider: provider)). Check Settings → AI or try again later.")
            }
            if !Task.isCancelled { self?.entries[id] = Entry(error: failure, needsKey: needsKey) }
        })
    }

    func remove(_ id: UUID) {
        entries[id]?.task?.cancel()
        entries[id] = nil
    }
}
