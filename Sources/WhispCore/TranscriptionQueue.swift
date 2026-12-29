import Foundation
import AVFoundation
import WhispAudio
import WhispASR

public struct TranscriptionJob: Identifiable, Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case queued
        case running(Double)   // 0…1 progress; meaningful while the stage is `.transcribing`
        case done(String)
        case failed(String)    // a fixed English string the UI translates
    }
    /// What a running job is doing right now.
    public enum Stage: Sendable, Equatable {
        case preparingModel, extractingAudio, findingSpeakers, transcribing, formatting
    }
    public enum Mode: Sendable { case plain, speakers }
    public let mode: Mode
    public var turns: [FileTranscriptTurn] = []
    public var stage: Stage = .preparingModel
    /// Pieces of speech that couldn't be decoded; the rest of the transcript is complete.
    public var skippedFragments = 0
    public let id: UUID
    public let url: URL
    /// The user's file name. Differs from `url` when a stored copy is transcribed again.
    public let name: String
    public var state: State

    public init(id: UUID = UUID(), url: URL, name: String? = nil, state: State = .queued, mode: Mode = .plain) {
        self.mode = mode
        self.id = id
        self.url = url
        self.name = name ?? url.lastPathComponent
        self.state = state
    }

    public var isFinished: Bool {
        switch state {
        case .queued, .running: false
        case .done, .failed:    true
        }
    }
}

/// Serial file-transcription queue. Prepares a backend, then runs each file in time windows so it
/// reports real progress. Video containers have their audio track extracted first (`MediaPreparer`).
/// Job updates are published via the `updates` stream.
public actor TranscriptionQueue {
    private let diarizer: any FileSpeakerDiarizing
    private let router: TranscriptionRouter
    private let options: @Sendable () -> TranscriptionOptions
    private var jobs: [TranscriptionJob] = []
    private var processing = false
    private var current: (id: UUID, task: Task<Void, Error>)?

    /// Applied to each plain transcript (same pipeline as dictation).
    private let textPostProcessor: (@Sendable (String) async -> String)?
    /// Applied to each speaker turn, which must keep its wording: the user's dictionary only.
    private let turnPostProcessor: (@Sendable (String) async -> String)?

    public nonisolated let updates: AsyncStream<[TranscriptionJob]>
    private let continuation: AsyncStream<[TranscriptionJob]>.Continuation

    /// `options` is read for every file, so a language or engine changed in Settings applies at once.
    public init(router: TranscriptionRouter,
                options: @escaping @Sendable () -> TranscriptionOptions = { .init() },
                diarizer: any FileSpeakerDiarizing = FileSpeakerDiarizer(),
                textPostProcessor: (@Sendable (String) async -> String)? = nil,
                turnPostProcessor: (@Sendable (String) async -> String)? = nil) {
        self.diarizer = diarizer
        self.router = router
        self.options = options
        self.textPostProcessor = textPostProcessor
        self.turnPostProcessor = turnPostProcessor
        (updates, continuation) = AsyncStream.makeStream(of: [TranscriptionJob].self)
    }

    public func currentJobs() -> [TranscriptionJob] { jobs }

    public func enqueue(_ urls: [URL], mode: TranscriptionJob.Mode = .plain) async {
        await enqueue(urls.map { TranscriptionJob(url: $0, mode: mode) })
    }

    public func enqueue(_ new: [TranscriptionJob]) async {
        jobs += new
        emit()
        await processPending()
    }

    /// Re-queues a failed job and resumes draining.
    public func retry(_ id: UUID) async {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              case .failed = jobs[index].state else { return }
        jobs[index].state = .queued
        emit()
        await processPending()
    }

    /// Drops a job from the queue, stopping it if it is the one running.
    public func remove(_ id: UUID) {
        if current?.id == id { current?.task.cancel() }
        jobs.removeAll { $0.id == id }
        emit()
    }

    private func processPending() async {
        guard !processing else { return }   // a running drain will pick up newly-queued jobs
        processing = true
        defer { processing = false }

        while let job = jobs.first(where: { $0.state == .queued }) {
            let task = Task { try await self.process(job) }
            current = (job.id, task)
            do {
                try await task.value
            } catch {
                Log.asr.error("file transcription failed: \(String(describing: error), privacy: .public)")
                update(job.id) { $0.state = .failed(Self.friendlyError(error, url: job.url)) }
            }
            current = nil
        }
    }

    private func process(_ job: TranscriptionJob) async throws {
        update(job.id) { $0.state = .running(0); $0.stage = .preparingModel; $0.skippedFragments = 0 }
        let options = options()
        let service = try await router.prepareFirstReady(for: options)

        update(job.id) { $0.stage = .extractingAudio }
        let extracted = try await MediaPreparer.extractedAudioURL(for: job.url)
        defer { if let extracted { try? FileManager.default.removeItem(at: extracted) } }
        try Task.checkCancellation()

        let input = extracted ?? job.url
        switch job.mode {
        case .speakers:
            let turns = try await transcribeSpeakers(input, service: service, options: options, jobID: job.id)
            update(job.id) { $0.turns = turns; $0.state = .done(turns.map(\.text).joined(separator: "\n")) }
        case .plain:
            let raw = try await transcribeWindowed(input, service: service, options: options, jobID: job.id)
            try Task.checkCancellation()
            update(job.id) { $0.stage = .formatting }
            let text = raw.isEmpty ? raw : await textPostProcessor?(raw) ?? raw
            try Task.checkCancellation()
            update(job.id) { $0.state = .done(text) }
        }
    }

    private func transcribeSpeakers(_ url: URL, service: any TranscriptionService, options: TranscriptionOptions,
                                    jobID: UUID) async throws -> [FileTranscriptTurn] {
        update(jobID) { $0.stage = .findingSpeakers }
        // A mono copy, because the diarizer hears only the left channel of a stereo file.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("whisp-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: copy) }
        let loudness = try await Self.writeMono(url, to: copy)
        let file = try AVAudioFile(forReading: copy)
        let duration = Double(file.length) / AudioWindowReader.sampleRate
        var segments = try await diarizer.diarizeFile(copy)
        update(jobID) { $0.stage = .transcribing }
        try Task.checkCancellation()
        guard segments.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0
            && $0.end > $0.start && $0.end <= duration + 0.1 }) else { throw FileSpeakerDiarizer.Failure.invalidSegment }
        if segments.isEmpty {
            // No voice was singled out; if there is sound, let the speech model decide what it is.
            guard loudness.contains(where: { $0 > SpeechCoverage.threshold }) else { return [] }
            segments = [.init(speakerId: "S1", start: 0, end: duration)]
        }
        segments = SpeechCoverage.complete(segments, loudness: loudness)
        var turns: [FileTranscriptTurn] = []
        var pieces = (succeeded: 0, failed: 0)
        for (index, segment) in segments.enumerated() {
            var position = AVAudioFramePosition(segment.start * AudioWindowReader.sampleRate)
            let end = min(file.length, AVAudioFramePosition(segment.end * AudioWindowReader.sampleRate))
            var texts: [String] = []
            while position < end {
                try Task.checkCancellation()
                let limit = 30 * Int(AudioWindowReader.sampleRate)
                var samples = try Self.read(file, from: position, count: min(Int(end - position), limit))
                if position + AVAudioFramePosition(samples.count) < end {   // more to come: don't cut a word in half
                    samples = Array(samples[..<AudioWindowReader.quietestCut(in: [samples], limit: samples.count, search: limit / 5)])
                }
                position += AVAudioFramePosition(samples.count)
                if let text = try await recognize(samples, service: service, options: options, pieces: &pieces) {
                    texts.append(await turnPostProcessor?(text) ?? text)
                }
            }
            if !texts.isEmpty {
                turns.append(.init(speakerID: segment.speakerId, start: segment.start,
                                   end: segment.end, text: texts.joined(separator: " ")))
            }
            update(jobID) { $0.state = .running(Double(index + 1) / Double(segments.count)); $0.skippedFragments = pieces.failed }
        }
        if pieces.succeeded == 0, pieces.failed > 0 { throw ConferenceTranscriptionError.recognitionFailed }
        return turns
    }

    /// Transcribes `url` in ~30 s windows, updating the job's progress after each. Falls back to a
    /// one-shot decode if the file can't be opened as audio frames.
    private func transcribeWindowed(_ url: URL, service: any TranscriptionService, options: TranscriptionOptions,
                                    jobID: UUID) async throws -> String {
        update(jobID) { $0.stage = .transcribing }
        guard let reader = try? AudioWindowReader(url: url, layout: .mono, windowSeconds: 30) else {
            return try await service.transcribeFile(url, options: options).text
        }
        var texts: [String] = []
        var pieces = (succeeded: 0, failed: 0)
        while let window = try reader.next() {
            try Task.checkCancellation()
            if let text = try await recognize(window.channels[0], service: service, options: options, pieces: &pieces) {
                texts.append(text)
            }
            let end = window.start + Double(window.channels[0].count) / AudioWindowReader.sampleRate
            update(jobID) { $0.state = .running(min(1, end / reader.duration)); $0.skippedFragments = pieces.failed }
        }
        if pieces.succeeded == 0, pieces.failed > 0 { throw ConferenceTranscriptionError.recognitionFailed }
        return texts.joined(separator: " ")
    }

    /// One bad window must not throw away an hour of finished work: it is retried, then skipped and
    /// counted. Only when nothing at all could be decoded does the job fail.
    private func recognize(_ samples: [Float], service: any TranscriptionService, options: TranscriptionOptions,
                           pieces: inout (succeeded: Int, failed: Int)) async throws -> String? {
        for attempt in 0..<2 {
            do {
                let text = try await service.recognize(samples, options: options)
                pieces.succeeded += 1
                return text.isEmpty ? nil : text
            } catch {
                try Task.checkCancellation()
                if attempt == 1 {
                    pieces.failed += 1
                    if pieces.succeeded == 0, pieces.failed >= 3 { throw error }
                }
            }
        }
        return nil
    }

    private func update(_ id: UUID, _ change: (inout TranscriptionJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
        emit()
    }

    private func emit() { continuation.yield(jobs) }

    /// A short reason the user can act on; the raw error goes to the log.
    static func friendlyError(_ error: Error, url: URL) -> String {
        if !FileManager.default.fileExists(atPath: url.path) {
            return "The file is no longer where it was. Add it again."
        }
        switch error {
        case MediaPreparationError.noAudioTrack:
            return "This video has no sound, so there is nothing to transcribe."
        case is MediaPreparationError, is CocoaError:
            return "This file can't be read. It may be damaged or in an unsupported format."
        case is TranscriptionError:
            return DictationController.friendlyError(error)
        default:
            let domain = (error as NSError).domain
            if domain == NSURLErrorDomain { return DictationController.friendlyError(error) }
            if domain == NSOSStatusErrorDomain || domain == "com.apple.coreaudio.avfaudio" {
                return "This file can't be read. It may be damaged or in an unsupported format."
            }
            return "Transcription failed. Press Retry to try again."
        }
    }

    /// Exactly `count` frames: a single read may stop a few short, and the leftover hundredths of a
    /// second, recognized on their own, come back as words nobody said.
    private nonisolated static func read(_ file: AVAudioFile, from position: AVAudioFramePosition, count: Int) throws -> [Float] {
        file.framePosition = position
        var samples: [Float] = []
        while samples.count < count {
            let missing = AVAudioFrameCount(count - samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: missing) else {
                throw CocoaError(.fileReadUnknown)
            }
            try file.read(into: buffer, frameCount: missing)
            guard buffer.frameLength > 0, let data = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
            samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
        }
        return samples
    }

    /// Saves `url` as 16 kHz mono and returns its loudness for `SpeechCoverage`.
    private nonisolated static func writeMono(_ url: URL, to copy: URL) async throws -> [Float] {
        let reader = try AudioWindowReader(url: url, layout: .mono, windowSeconds: 30)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: AudioWindowReader.sampleRate, channels: 1) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let file = try AVAudioFile(forWriting: copy, settings: format.settings)
        var loudness: [Float] = [], rest: [Float] = []
        while let window = try reader.next() {
            try Task.checkCancellation()
            let samples = window.channels[0]
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let data = buffer.floatChannelData else { throw CocoaError(.fileWriteUnknown) }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            data[0].update(from: samples, count: samples.count)
            try file.write(from: buffer)
            rest += samples
            let whole = rest.count / SpeechCoverage.frame * SpeechCoverage.frame
            loudness += SpeechCoverage.loudness(Array(rest[..<whole]))
            rest.removeFirst(whole)
        }
        return loudness + SpeechCoverage.loudness(rest)
    }
}
