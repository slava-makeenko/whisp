import Foundation
import Testing
import WhispAudio
import WhispASR
@testable import WhispCore

@Suite struct CaptureLifecycleTests {
    actor GatedCapturer: AudioCapturer {
        nonisolated let levels = AsyncStream<Float> { $0.finish() }
        var entered = false
        var recording = false
        var starts = 0
        var gate: CheckedContinuation<Void, Never>?
        var output: AudioStream.Continuation?
        func start(_ config: CaptureConfig) async throws -> AudioStream {
            starts += 1
            entered = true
            await withCheckedContinuation { gate = $0 }
            recording = true
            let (stream, continuation) = AudioStream.makeStream()
            output = continuation
            return stream
        }
        func release() { gate?.resume(); gate = nil }
        func stop() async { recording = false; output?.finish() }
    }

    @Test @MainActor func cancellationDuringStartReleasesMicrophone() async throws {
        let capturer = GatedCapturer()
        let controller = DictationController(
            capturer: capturer,
            router: TranscriptionRouter(backends: [DictationControllerTests.StubTranscriber(text: "")]),
            injector: DictationControllerTests.SpyInjector(),
            media: DictationControllerTests.SpyMedia(), vad: EnergyVAD())
        let start = Task { try await controller.startDictation() }
        while !(await capturer.entered) { await Task.yield() }
        await controller.stopDictation()
        // A new hotkey must not race the still-pending hardware start.
        try await controller.startDictation()
        #expect(await capturer.starts == 1)
        await capturer.release()
        try await start.value
        #expect(controller.state == .idle)
        #expect(await capturer.recording == false)
    }

    struct ImmediateFailure: TranscriptionService {
        let id = TranscriptionBackendID.whisper
        func availability(for options: TranscriptionOptions) async -> BackendAvailability { .ready }
        func prepare(_ options: TranscriptionOptions) async throws {}
        func stream(_ audio: AudioStream, options: TranscriptionOptions)
            -> AsyncThrowingStream<TranscriptionEvent, Error> {
            AsyncThrowingStream { $0.finish(throwing: TranscriptionError.modelMissing) }
        }
        func transcribeFile(_ url: URL, options: TranscriptionOptions) async throws -> TranscriptionResult {
            throw TranscriptionError.modelMissing
        }
    }

    @Test @MainActor func backendFailureBeforeStopReleasesMicrophone() async throws {
        let capturer = GatedCapturer()
        let controller = DictationController(
            capturer: capturer, router: TranscriptionRouter(backends: [ImmediateFailure()]),
            injector: DictationControllerTests.SpyInjector(),
            media: DictationControllerTests.SpyMedia(), vad: EnergyVAD())
        let start = Task { try await controller.startDictation() }
        while !(await capturer.entered) { await Task.yield() }
        await capturer.release()
        try await start.value
        for _ in 0..<1000 {
            if case .error = controller.state { break }
            await Task.yield()
        }
        guard case .error = controller.state else { Issue.record("Expected backend failure"); return }
        #expect(await capturer.recording == false)
    }
}
