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
/// chronological, speaker-labelled transcript, one line per reply. Reports the text so far after every
/// window; throws instead of ending quietly, so "nothing was said" and "it didn't work" never look the same.
public struct ConferenceTranscriber: Sendable {
    public struct Update: Sendable, Equatable {
        public let progress: Double   // 0…1
        public let text: String
        public let starts: [Double]   // seconds, one per line of `text`
    }

    public struct Result: Sendable, Equatable {
        public let text: String
        public let starts: [Double]   // seconds, one per line of `text`
        /// Pieces of speech the engine couldn't decode even on a second attempt.
        public let skippedFragments: Int
        /// `speakers` was asked for, but participants couldn't be told apart.
        public let speakersNotSeparated: Bool
    }

    public typealias Diarize = @Sendable ([Float]) async throws -> [DiarizedSegment]

    /// Something said without interruption. `label` is nil when speakers aren't told apart.
    struct Phrase { var start: Double; var end: Double; let label: String?; var text: String }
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
        var said: [Phrase] = []
        while let window = try reader.next() {
            for (channel, samples) in window.channels.enumerated() {
                try Task.checkCancellation()
                said += await recognize(samples, from: window.start, backend: backend, pieces: &pieces,
                                        label: mode == .mono ? nil : channel == 0 ? "Я" : "Собеседник")
            }
            let end = window.start + Double(window.channels[0].count) / AudioWindowReader.sampleRate
            let (text, starts) = Self.dialogue(said)
            await onUpdate(Update(progress: min(1, end / reader.duration), text: text, starts: starts))
        }
        try pieces.throwIfNothingWorked()
        let (text, starts) = Self.dialogue(said)
        return Result(text: text, starts: starts, skippedFragments: pieces.failed, speakersNotSeparated: false)
    }

    // MARK: - Speakers (full-array diarization)

    private func transcribeSpeakers(_ url: URL, backend: any TranscriptionService,
                                    onUpdate: @Sendable (Update) async -> Void) async throws -> Result {
        var pieces = Pieces()
        var said: [Phrase] = []
        func update(_ progress: Double) async {
            let (text, starts) = Self.dialogue(said)
            await onUpdate(Update(progress: progress, text: text, starts: starts))
        }

        // Mic ("Я") window by window, so it interleaves by time with the remote side. The system side
        // is collected on the way: telling voices apart needs all of it at once.
        let reader = try reader(url, .stereo)
        var system: [Float] = []
        var remoteWindows: [(start: Double, range: Range<Int>)] = []
        while let window = try reader.next() {
            try Task.checkCancellation()
            said += await recognize(window.channels[0], from: window.start, backend: backend, pieces: &pieces, label: "Я")
            if window.channels.count > 1 {
                remoteWindows.append((window.start, system.count..<(system.count + window.channels[1].count)))
                system.append(contentsOf: window.channels[1])
            }
            await update(min(0.5, window.start / reader.duration / 2))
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
                if !span.range.isEmpty {
                    let label = labels[span.speaker] ?? "Собеседник \(labels.count + 1)"
                    let phrases = await recognize(Array(system[span.range]), from: span.start, backend: backend,
                                                  pieces: &pieces, label: label)
                    if !phrases.isEmpty { labels[span.speaker] = label }
                    said += phrases
                }
                await update(0.5 + 0.5 * Double(index + 1) / Double(spans.count))
            }
        }
        try pieces.throwIfNothingWorked()
        let (text, starts) = Self.dialogue(said)
        return Result(text: text, starts: starts, skippedFragments: pieces.failed, speakersNotSeparated: !separated)
    }

    // MARK: - Lines

    /// Phrases in the order they were said. One speaker's phrases share a line until someone else speaks,
    /// a long pause, or a line gets too long to find a moment in.
    static func dialogue(_ phrases: [Phrase]) -> (text: String, starts: [Double]) {
        var lines: [Phrase] = []
        for phrase in phrases.sorted(by: { $0.start < $1.start }) {
            if let last = lines.last, last.label == phrase.label,
               phrase.start - last.end < 3, phrase.end - last.start <= 20 {
                lines[lines.count - 1].text += " " + phrase.text
                lines[lines.count - 1].end = max(last.end, phrase.end)
            } else {
                lines.append(phrase)
            }
        }
        return (lines.map { line in line.label.map { "\($0): \(line.text)" } ?? line.text }.joined(separator: "\n"),
                lines.map(\.start))
    }

    // MARK: - Recognition

    private struct Pieces {
        var succeeded = 0
        var failed = 0
        func throwIfNothingWorked() throws {
            if succeeded == 0, failed > 0 { throw ConferenceTranscriptionError.recognitionFailed }
        }
    }

    /// What was said in one piece that begins at `from`; empty when it holds no speech or can't be
    /// decoded. One bad piece must not cost the rest of an hour-long meeting, so failures are counted
    /// and reported, not thrown.
    private func recognize(_ samples: [Float], from: Double, backend: any TranscriptionService,
                           pieces: inout Pieces, label: String?) async -> [Phrase] {
        guard Self.rms(samples[...]) > SpeechCoverage.threshold else { return [] }
        for _ in 0..<2 {
            guard var (text, phrases) = try? await backend.recognizePhrases(samples, options: options) else { continue }
            pieces.succeeded += 1
            guard !text.isEmpty else { return [] }
            if phrases.isEmpty {   // the engine doesn't tell when: from the first sound to the last
                let loud = SpeechCoverage.loudness(samples).map { $0 > SpeechCoverage.threshold }
                let step = Double(SpeechCoverage.frame) / AudioWindowReader.sampleRate
                phrases = [.init(text: text, start: Double(loud.firstIndex(of: true) ?? 0) * step,
                                 end: Double((loud.lastIndex(of: true) ?? loud.count - 1) + 1) * step)]
            }
            var said: [Phrase] = []
            for phrase in phrases {
                let words = await correct(phrase.text).split(whereSeparator: \.isNewline).joined(separator: " ")
                if !words.isEmpty { said.append(Phrase(start: from + phrase.start, end: from + phrase.end, label: label, text: words)) }
            }
            return said
        }
        pieces.failed += 1
        return []
    }

    private static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for v in samples { sum += v * v }
        return (sum / Float(samples.count)).squareRoot()
    }
}
