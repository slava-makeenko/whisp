import AVFoundation
import Testing
import Foundation
import WhispAudio
import WhispASR
@testable import WhispCore

@Suite struct FileQueueTests {

    private struct StubFileTranscriber: TranscriptionService {
        let id = TranscriptionBackendID.whisper
        let text: String
        func availability(for options: TranscriptionOptions) async -> BackendAvailability { .ready }
        func prepare(_ options: TranscriptionOptions) async throws {}
        func stream(_ audio: AudioStream, options: TranscriptionOptions)
            -> AsyncThrowingStream<TranscriptionEvent, Error> {
            AsyncThrowingStream { $0.yield(.final(TranscriptionResult(text: text, segments: [], backend: id))); $0.finish() }
        }
        func transcribeFile(_ url: URL, options: TranscriptionOptions) async throws -> TranscriptionResult {
            TranscriptionResult(text: text, segments: [], backend: id)
        }
    }

    private struct StubDiarizer: FileSpeakerDiarizing {
        let fails: Bool
        func diarizeFile(_ url: URL) async throws -> [DiarizedSegment] {
            if fails { throw CocoaError(.fileReadCorruptFile) }
            return [.init(speakerId: "voice-a", start: 0, end: 0.5),
                    .init(speakerId: "voice-b", start: 0.5, end: 1)]
        }
    }

    @Test(arguments: [1, 2]) func speakerModePersistsTurnsWithoutPostProcessing(channels: Int) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: AVAudioChannelCount(channels)))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
            buffer.frameLength = 16000
            for channel in 0..<channels {
                for frame in 0..<16000 { buffer.floatChannelData![channel][frame] = 0 }
            }
            try file.write(from: buffer)
        }
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [StubFileTranscriber(text: "hello")]),
                                       diarizer: StubDiarizer(fails: false), textPostProcessor: { _ in "changed" })
        await queue.enqueue([url], mode: .speakers)
        let job = try #require(await queue.currentJobs().first)
        #expect(job.state == .done("hello\nhello"))
        #expect(job.turns.map(\.speakerID) == ["voice-a", "voice-b"])
        #expect(job.turns.map(\.start) == [0, 0.5])
    }

    /// 48 kHz stereo with a tone during `left` seconds in one channel and `right` in the other.
    private func stereoFile(left: Range<Double>, right: Range<Double>, seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stereo-\(UUID()).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = Int(seconds * 48_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for (channel, span) in [left, right].enumerated() {
            for i in 0..<frames {
                let t = Double(i) / 48_000
                buffer.floatChannelData![channel][i] = span.contains(t) ? Float(sin(2 * .pi * 300 * t)) * 0.2 : 0
            }
        }
        try file.write(from: buffer)
        return url
    }

    /// Finds only the first voice, like a diarizer that drops short replies. Records what it was given.
    private actor FirstVoiceDiarizer: FileSpeakerDiarizing {
        var channels: AVAudioChannelCount = 0
        var audible = 0.0
        func diarizeFile(_ url: URL) async throws -> [DiarizedSegment] {
            let file = try AVAudioFile(forReading: url)
            channels = file.processingFormat.channelCount
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            audible = Double(samples.count { abs($0) > 0.001 }) / file.processingFormat.sampleRate
            return [.init(speakerId: "voice-a", start: 0, end: 1)]
        }
    }

    @Test func rightChannelAndMissedRepliesAreTranscribed() async throws {
        let url = try stereoFile(left: 0..<1, right: 4..<4.6, seconds: 6)
        defer { try? FileManager.default.removeItem(at: url) }
        let diarizer = FirstVoiceDiarizer()
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [StubFileTranscriber(text: "hello")]),
                                       diarizer: diarizer)
        await queue.enqueue([url], mode: .speakers)
        let job = try #require(await queue.currentJobs().first)
        #expect(await diarizer.channels == 1)
        #expect(await diarizer.audible > 1.5)   // both channels, not just the left one
        #expect(job.turns.count == 2)
        #expect(abs((job.turns.last?.start ?? 0) - 4) < 0.2)
    }

    /// Notes how long every piece sent to the engine is.
    private actor PieceLog { var seconds: [Double] = []; func add(_ s: Double) { seconds.append(s) } }
    private struct MeasuringTranscriber: TranscriptionService {
        let id = TranscriptionBackendID.whisper
        let log: PieceLog
        func availability(for options: TranscriptionOptions) async -> BackendAvailability { .ready }
        func prepare(_ options: TranscriptionOptions) async throws {}
        func stream(_ audio: AudioStream, options: TranscriptionOptions) -> AsyncThrowingStream<TranscriptionEvent, Error> {
            AsyncThrowingStream { continuation in
                Task {
                    var count = 0
                    for try await chunk in audio { count += chunk.samples.count }
                    await log.add(Double(count) / 16_000)
                    continuation.yield(.final(TranscriptionResult(text: "x", segments: [], backend: id)))
                    continuation.finish()
                }
            }
        }
        func transcribeFile(_ url: URL, options: TranscriptionOptions) async throws -> TranscriptionResult {
            throw TranscriptionError.modelMissing
        }
    }
    private struct FixedDiarizer: FileSpeakerDiarizing {
        let segments: [DiarizedSegment]
        func diarizeFile(_ url: URL) async throws -> [DiarizedSegment] { segments }
    }

    /// Scraps of a few hundredths of a second make the engine invent words.
    @Test func turnsReachTheEngineWithoutScraps() async throws {
        let url = try stereoFile(left: 0..<70, right: 0..<0, seconds: 70)
        defer { try? FileManager.default.removeItem(at: url) }
        let log = PieceLog()
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [MeasuringTranscriber(log: log)]),
                                       diarizer: FixedDiarizer(segments: [.init(speakerId: "a", start: 0, end: 2.0033),
                                                                          .init(speakerId: "b", start: 2.0033, end: 70)]))
        await queue.enqueue([url], mode: .speakers)
        let seconds = await log.seconds
        #expect(seconds.count == 4)   // 2 s, then 68 s in pieces of at most 30 s
        #expect(seconds.allSatisfy { $0 > 1 && $0 <= 30 })
        #expect(abs(seconds.reduce(0, +) - 70) < 0.05)
    }

    @Test func coverageKeepsEdgesAndShortReplies() {
        func loudness(_ spans: [Range<Double>], _ seconds: Double) -> [Float] {
            (0..<Int(seconds * 20)).map { i in spans.contains { $0.contains((Double(i) + 0.5) / 20) } ? 0.1 : 0 }
        }
        // «Отлично.» right before the second voice, a trimmed last word, and a lone reply far from both.
        let speech = [0.0..<5.0, 5.8..<6.4, 6.7..<12.0, 20.0..<20.5]
        let found: [DiarizedSegment] = [.init(speakerId: "a", start: 0.1, end: 4.9), .init(speakerId: "b", start: 6.8, end: 11.5)]
        let all = SpeechCoverage.complete(found, loudness: loudness(speech, 30))
        #expect(all.map(\.speakerId) == ["a", "b", "b"])
        #expect(all[0].end >= 5 && all[0].end < 5.8)
        #expect(all[1].start <= 5.8 && all[1].start > 5)
        #expect(all[1].end >= 12 && all[1].end < 12.5)
        #expect(all[2].start <= 20 && all[2].end >= 20.5 && all[2].end < 21)
        // Nothing missed: nothing changes. A click on its own isn't speech.
        #expect(SpeechCoverage.complete(found, loudness: loudness([0.1..<4.9, 6.8..<11.5, 20..<20.1], 30)) == found)
    }

    private actor WaitingDiarizer: FileSpeakerDiarizing {
        var started = false
        var cancelled = false
        func diarizeFile(_ url: URL) async throws -> [DiarizedSegment] {
            started = true
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled = true; throw error }
            return []
        }
    }

    @Test func removingRunningSpeakerJobCancelsProcessing() async throws {
        let diarizer = WaitingDiarizer()
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [StubFileTranscriber(text: "hello")]),
                                       diarizer: diarizer)
        let url = try stereoFile(left: 0..<1, right: 0..<1, seconds: 1)
        let run = Task { await queue.enqueue([url], mode: .speakers) }
        defer { run.cancel(); try? FileManager.default.removeItem(at: url) }
        for _ in 0..<200 {
            if await diarizer.started { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await diarizer.started)
        let job = try #require(await queue.currentJobs().first)
        await queue.remove(job.id)
        await run.value
        #expect(await diarizer.cancelled)
        #expect(await queue.currentJobs().isEmpty)
    }

    @Test func diarizerFailureIsVisible() async {
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [StubFileTranscriber(text: "hello")]),
                                       diarizer: StubDiarizer(fails: true))
        await queue.enqueue([URL(fileURLWithPath: "/tmp/missing.wav")], mode: .speakers)
        let jobs = await queue.currentJobs()
        guard case .failed = jobs.first?.state else { Issue.record("Expected failure"); return }
        #expect(jobs.first?.turns.isEmpty == true)
    }

    @Test func processesAllQueuedFiles() async throws {
        let queue = TranscriptionQueue(
            router: TranscriptionRouter(backends: [StubFileTranscriber(text: "transcript")]))
        await queue.enqueue([URL(fileURLWithPath: "/tmp/a.wav"), URL(fileURLWithPath: "/tmp/b.m4a")])
        let jobs = await queue.currentJobs()
        #expect(jobs.count == 2)
        #expect(jobs.allSatisfy { $0.state == .done("transcript") })
    }

    @Test func failsWhenNoBackendAvailable() async throws {
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: []))
        await queue.enqueue([URL(fileURLWithPath: "/tmp/a.wav")])
        let jobs = await queue.currentJobs()
        #expect(jobs.count == 1)
        guard case .failed = jobs.first?.state else {
            Issue.record("expected the job to fail")
            return
        }
    }

    private actor WindowCounter {
        var count = 0
        func hit() { count += 1 }
    }

    private struct SlowWindowTranscriber: TranscriptionService {
        let id = TranscriptionBackendID.whisper
        let counter: WindowCounter
        func availability(for options: TranscriptionOptions) async -> BackendAvailability { .ready }
        func prepare(_ options: TranscriptionOptions) async throws {}
        func stream(_ audio: AudioStream, options: TranscriptionOptions)
            -> AsyncThrowingStream<TranscriptionEvent, Error> {
            AsyncThrowingStream { cont in
                Task {
                    await counter.hit()
                    try? await Task.sleep(for: .milliseconds(100))
                    cont.yield(.final(TranscriptionResult(text: "w", segments: [], backend: id)))
                    cont.finish()
                }
            }
        }
        func transcribeFile(_ url: URL, options: TranscriptionOptions) async throws -> TranscriptionResult {
            TranscriptionResult(text: "w", segments: [], backend: id)
        }
    }

    @Test func removingRunningPlainJobStopsItAndNextJobStarts() async throws {
        func makeWav(seconds: Int) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).wav")
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(16000 * seconds)))
            buffer.frameLength = AVAudioFrameCount(16000 * seconds)
            try file.write(from: buffer)
            return url
        }
        let long = try makeWav(seconds: 300)   // 10 windows
        let short = try makeWav(seconds: 5)    // 1 window
        defer { try? FileManager.default.removeItem(at: long); try? FileManager.default.removeItem(at: short) }
        let counter = WindowCounter()
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [SlowWindowTranscriber(counter: counter)]))
        let run = Task { await queue.enqueue([long, short]) }
        defer { run.cancel() }
        for _ in 0..<200 {
            if await counter.count >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let first = try #require(await queue.currentJobs().first)
        await queue.remove(first.id)
        await run.value
        let jobs = await queue.currentJobs()
        #expect(jobs.count == 1)
        #expect(jobs.first?.url == short)
        #expect(jobs.first?.state == .done("w"))
        #expect(await counter.count <= 3)   // long job stopped after ~1 window, plus the short one
    }

    /// Fails on the given call numbers (0-based), otherwise answers "w".
    private actor Scripted: TranscriptionService {
        nonisolated let id: TranscriptionBackendID
        private let failing: Set<Int>
        private var calls = 0
        private(set) var languages: [String] = []
        init(id: TranscriptionBackendID = .whisper, failing: Set<Int> = []) { self.id = id; self.failing = failing }
        func availability(for options: TranscriptionOptions) async -> BackendAvailability { .ready }
        func prepare(_ options: TranscriptionOptions) async throws { languages.append(options.locale.identifier) }
        private func answer() throws -> String {
            defer { calls += 1 }
            if failing.contains(calls) { throw TranscriptionError.modelMissing }
            return "w"
        }
        nonisolated func stream(_ audio: AudioStream, options: TranscriptionOptions)
            -> AsyncThrowingStream<TranscriptionEvent, Error> {
            AsyncThrowingStream { continuation in
                Task {
                    do {
                        continuation.yield(.final(TranscriptionResult(text: try await self.answer(), segments: [], backend: self.id)))
                        continuation.finish()
                    } catch { continuation.finish(throwing: error) }
                }
            }
        }
        func transcribeFile(_ url: URL, options: TranscriptionOptions) async throws -> TranscriptionResult {
            throw TranscriptionError.modelMissing
        }
    }

    private func wav(seconds: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(16000 * seconds)))
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
        file.close()
        return url
    }

    @Test func oneBadWindowIsSkippedAndCounted() async throws {
        let url = try wav(seconds: 100)   // 4 windows
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [Scripted(failing: [1, 2])]))
        await queue.enqueue([url])
        let job = try #require(await queue.currentJobs().first)
        #expect(job.state == .done("w w w"))
        #expect(job.skippedFragments == 1)
    }

    @Test func nothingDecodedIsAFailureNotAnEmptyTranscript() async throws {
        let url = try wav(seconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [Scripted(failing: Set(0..<20))]))
        await queue.enqueue([url])
        guard case .failed = await queue.currentJobs().first?.state else { Issue.record("expected failure"); return }
    }

    /// One engine that can't load must not fail the files, and settings changed later must apply.
    @Test func fallsBackToAnotherEngineAndReadsOptionsPerFile() async throws {
        final class Language: @unchecked Sendable { var id = "ru" }
        let url = try wav(seconds: 5), language = Language(), backend = Scripted()
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = TranscriptionQueue(
            router: TranscriptionRouter(backends: [
                DictationControllerTests.FailToPrepareTranscriber(id: .fluidAudioParakeet), backend]),
            options: { TranscriptionOptions(languages: [Locale(identifier: language.id)]) })
        await queue.enqueue([url])
        language.id = "en"
        await queue.enqueue([url])
        #expect(await queue.currentJobs().map(\.state) == [.done("w"), .done("w")])
        #expect(await backend.languages == ["ru", "en"])
    }

    @Test func missingFileGetsAReadableReason() async {
        let queue = TranscriptionQueue(router: TranscriptionRouter(backends: [Scripted()]))
        await queue.enqueue([TranscriptionJob(url: URL(fileURLWithPath: "/tmp/\(UUID())/gone.wav"), name: "Interview.wav")])
        let job = await queue.currentJobs().first
        #expect(job?.name == "Interview.wav")
        #expect(job?.state == .failed("The file is no longer where it was. Add it again."))
    }
}
