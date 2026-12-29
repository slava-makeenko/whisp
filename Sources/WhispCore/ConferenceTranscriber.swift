import Foundation
import WhispAudio
import WhispASR

/// How a meeting recording is split into speakers. Persisted under `conferenceMode`.
public enum ConferenceMode: String, CaseIterable, Identifiable, Sendable {
    case mono, duo, speakers
    public var id: String { rawValue }
}

public enum ConferenceTranscriptionError: Error, Sendable {
    case unreadableRecording
    /// Every piece of speech failed to decode.
    case recognitionFailed
}

/// Transcribes a meeting recording (stereo: L = mic = "Я", R = system = remote side) into a
/// chronological, speaker-labelled transcript. Reports the text so far after every window; throws
/// instead of ending quietly, so "nothing was said" and "it didn't work" never look the same.
public struct ConferenceTranscriber: Sendable {
    public struct Update: Sendable, Equatable {
        public let progress: Double   // 0…1
        public let text: String
    }

    public struct Result: Sendable, Equatable {
        public let text: String
        /// Pieces of speech the engine couldn't decode even on a second attempt.
        public let skippedFragments: Int
        /// `speakers` was asked for, but participants couldn't be told apart.
        public let speakersNotSeparated: Bool
    }

    public typealias Diarize = @Sendable ([Float]) async throws -> [DiarizedSegment]

    private struct Turn { let start: Double; let label: String; let text: String }
    private static let windowSeconds = 15.0

    private let router: TranscriptionRouter
    private let options: TranscriptionOptions
    private let diarize: Diarize
    private let correct: @Sendable (String) async -> String

    /// `correct` post-processes each piece of text (the user's dictionary).
    public init(router: TranscriptionRouter, options: TranscriptionOptions,
                diarize: @escaping Diarize = { try await SpeakerDiarizer().diarize($0) },
                correct: @escaping @Sendable (String) async -> String = { $0 }) {
        self.router = router
        self.options = options
        self.diarize = diarize
        self.correct = correct
    }

    public func transcribe(_ url: URL, mode: ConferenceMode,
                           onUpdate: @Sendable (Update) async -> Void) async throws -> Result {
        let backend = try await router.prepareFirstReady(for: options)
        return switch mode {
        case .mono, .duo: try await transcribeWindowed(url, mode: mode, backend: backend, onUpdate: onUpdate)
        case .speakers:   try await transcribeSpeakers(url, backend: backend, onUpdate: onUpdate)
        }
    }

    private func reader(_ url: URL, _ layout: AudioWindowReader.Layout) throws -> AudioWindowReader {
        do { return try AudioWindowReader(url: url, layout: layout, windowSeconds: Self.windowSeconds) }
        catch { throw ConferenceTranscriptionError.unreadableRecording }
    }

    // MARK: - Mono / Duo (incremental, bounded memory — any meeting length)

    private func transcribeWindowed(_ url: URL, mode: ConferenceMode, backend: any TranscriptionService,
                                    onUpdate: @Sendable (Update) async -> Void) async throws -> Result {
        let reader = try reader(url, mode == .duo ? .stereo : .mono)
        var pieces = Pieces()
        var lines: [String] = []
        while let window = try reader.next() {
            for (channel, samples) in window.channels.enumerated() {
                try Task.checkCancellation()
                guard let text = await recognize(samples, backend: backend, pieces: &pieces) else { continue }
                lines.append(mode == .mono ? text : (channel == 0 ? "Я: " : "Собеседник: ") + text)
            }
            let end = window.start + Double(window.channels[0].count) / AudioWindowReader.sampleRate
            await onUpdate(Update(progress: min(1, end / reader.duration), text: lines.joined(separator: "\n")))
        }
        try pieces.throwIfNothingWorked()
        return Result(text: lines.joined(separator: "\n"), skippedFragments: pieces.failed, speakersNotSeparated: false)
    }

    // MARK: - Speakers (full-array diarization)

    private func transcribeSpeakers(_ url: URL, backend: any TranscriptionService,
                                    onUpdate: @Sendable (Update) async -> Void) async throws -> Result {
        var pieces = Pieces()
        var turns: [Turn] = []
        func text() -> String {
            turns.sorted { $0.start < $1.start }.map { "\($0.label): \($0.text)" }.joined(separator: "\n")
        }

        // Mic ("Я") window by window, so it interleaves by time with the remote side. The system side
        // is collected on the way: telling voices apart needs all of it at once.
        let reader = try reader(url, .stereo)
        var system: [Float] = []
        var remoteWindows: [(start: Double, range: Range<Int>)] = []
        while let window = try reader.next() {
            try Task.checkCancellation()
            if let said = await recognize(window.channels[0], backend: backend, pieces: &pieces) {
                turns.append(Turn(start: window.start, label: "Я", text: said))
            }
            if window.channels.count > 1 {
                remoteWindows.append((window.start, system.count..<(system.count + window.channels[1].count)))
                system.append(contentsOf: window.channels[1])
            }
            await onUpdate(Update(progress: min(0.5, window.start / reader.duration / 2), text: text()))
        }

        var separated = true
        if Self.rms(system[...]) > 1e-5 {
            var segments: [DiarizedSegment] = []
            do { segments = try await diarize(system) } catch { try Task.checkCancellation() }
            separated = !segments.isEmpty
            // Without diarization the remote side still gets transcribed, under a single label.
            let spans = separated
                ? SpeechCoverage.complete(segments, loudness: SpeechCoverage.loudness(system)).map { segment in
                    (start: segment.start, speaker: segment.speakerId,
                     range: max(0, Int(segment.start * 16_000))..<max(0, min(Int(segment.end * 16_000), system.count)))
                }
                : remoteWindows.map { (start: $0.start, speaker: "", range: $0.range) }
            var labels: [String: String] = separated ? [:] : ["": "Собеседник"]
            for (index, span) in spans.enumerated() {
                try Task.checkCancellation()
                if !span.range.isEmpty,
                   let said = await recognize(Array(system[span.range]), backend: backend, pieces: &pieces) {
                    let label = labels[span.speaker] ?? "Собеседник \(labels.count + 1)"
                    labels[span.speaker] = label
                    turns.append(Turn(start: span.start, label: label, text: said))
                }
                await onUpdate(Update(progress: 0.5 + 0.5 * Double(index + 1) / Double(spans.count), text: text()))
            }
        }
        try pieces.throwIfNothingWorked()
        return Result(text: text(), skippedFragments: pieces.failed, speakersNotSeparated: !separated)
    }

    // MARK: - Recognition

    private struct Pieces {
        var succeeded = 0
        var failed = 0
        func throwIfNothingWorked() throws {
            if succeeded == 0, failed > 0 { throw ConferenceTranscriptionError.recognitionFailed }
        }
    }

    /// Text of one piece, or nil when it holds no speech or can't be decoded. One bad piece must not
    /// cost the rest of an hour-long meeting, so failures are counted and reported, not thrown.
    private func recognize(_ samples: [Float], backend: any TranscriptionService, pieces: inout Pieces) async -> String? {
        guard Self.rms(samples[...]) > SpeechCoverage.threshold else { return nil }
        for _ in 0..<2 {
            guard let text = try? await backend.recognize(samples, options: options) else { continue }
            pieces.succeeded += 1
            return text.isEmpty ? nil : await correct(text)
        }
        pieces.failed += 1
        return nil
    }

    private static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for v in samples { sum += v * v }
        return (sum / Float(samples.count)).squareRoot()
    }
}
