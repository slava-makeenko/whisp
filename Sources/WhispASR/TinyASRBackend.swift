import Foundation
import WhispAudio

/// Telegram's tinyasr: small, ships with the app, uses the user's vocabulary. What it can't do goes to
/// `backup` (Parakeet): other languages, speech it doesn't hear, and spoken times, which it gets wrong.
public actor TinyASRBackend: TranscriptionService {
    public nonisolated let id = TranscriptionBackendID.tinyASR

    private let backup: any TranscriptionService
    private let backupIsDownloaded: @Sendable () -> Bool

    public init(backup: any TranscriptionService, backupIsDownloaded: @escaping @Sendable () -> Bool) {
        self.backup = backup
        self.backupIsDownloaded = backupIsDownloaded
    }

    public func availability(for options: TranscriptionOptions) async -> BackendAvailability {
        let codes = Self.codes(options)
        return codes.isEmpty || codes.contains(where: TinyASRModel.languages.contains) ? .ready : .missingModel
    }

    public func prepare(_ options: TranscriptionOptions) async throws {
        _ = try TinyASRModel.shared.get()
        // The backup is a large download: fetch it only when a chosen language needs it.
        let codes = Self.codes(options)
        if codes.isEmpty || !TinyASRModel.languages.isSuperset(of: codes) || backupIsDownloaded() {
            try? await backup.prepare(options)
        }
    }

    public nonisolated func stream(_ audio: AudioStream, options: TranscriptionOptions)
        -> AsyncThrowingStream<TranscriptionEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    var samples: [Float] = []
                    for try await chunk in audio { samples.append(contentsOf: chunk.samples) }
                    continuation.yield(.final(try await self.transcribe(samples, options: options)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// Only reached for a file whisp can't read in windows; the backup has its own reader.
    public func transcribeFile(_ url: URL, options: TranscriptionOptions) async throws -> TranscriptionResult {
        try await backup.prepare(options)
        return try await backup.transcribeFile(url, options: options)
    }

    private func transcribe(_ samples: [Float], options: TranscriptionOptions) async throws -> TranscriptionResult {
        guard !samples.isEmpty else { return TranscriptionResult(text: "", segments: [], backend: id) }
        let model = try TinyASRModel.shared.get()
        let codes = Self.codes(options)
        let language = codes.count == 1 ? codes[0] : model.language(of: samples, among: codes)
        if let language, !TinyASRModel.languages.contains(language) {
            return try await askBackup(samples, options: options)
        }
        let words = try language.map { try model.recognize(samples, language: $0, vocabulary: options.vocabulary) } ?? []
        let text = words.map(\.text).joined(separator: " ")
        if Self.isDoubtful(text), backupIsDownloaded(),
           let second = try? await askBackup(samples, options: options), !second.text.isEmpty {
            return second
        }
        let phrases = Phrases.split(text, tokens: words.map { ("▁" + $0.text, $0.start, $0.end) })
        return TranscriptionResult(text: text, segments: phrases, backend: id)
    }

    private func askBackup(_ samples: [Float], options: TranscriptionOptions) async throws -> TranscriptionResult {
        try await backup.prepare(options)
        let (text, phrases) = try await backup.recognizePhrases(samples, options: options)
        return TranscriptionResult(text: text, segments: phrases, backend: backup.id)
    }

    /// Nothing heard, or a clock time: tinyasr writes "в половине шестого" as "в 2:30".
    static func isDoubtful(_ text: String) -> Bool {
        text.isEmpty || text.contains(/\b\d{1,2}:\d{2}\b/)
    }

    private static func codes(_ options: TranscriptionOptions) -> [String] {
        options.languages.compactMap { $0.language.languageCode?.identifier }
    }
}
