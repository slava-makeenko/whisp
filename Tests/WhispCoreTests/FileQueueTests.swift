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
        let run = Task { await queue.enqueue([URL(fileURLWithPath: "/tmp/cancel.wav")], mode: .speakers) }
        defer { run.cancel() }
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
}
