#if DEBUG
import AVFoundation
import os
import WhispAudio

/// Plays a stereo file (left = you, right = the other side) into the meeting recorder in real time,
/// so the whole path can be checked without devices or permissions: `-debugMeetingAudio <file>`.
@MainActor
final class DebugMeetingCapturer: ConferenceCapturing {
    nonisolated let levels: AsyncStream<ConferenceLevels>
    private let continuation: AsyncStream<ConferenceLevels>.Continuation
    private let source: URL
    private var writer: ConferenceRecordingWriter?
    private var feed: Task<Void, Never>?
    private var muted = false
    nonisolated(unsafe) private(set) var maxMicLevel: Float = 0
    nonisolated(unsafe) private(set) var maxSystemLevel: Float = 0
    nonisolated var writeFailed: Bool { false }

    init(source: URL) {
        self.source = source
        (levels, continuation) = AsyncStream.makeStream(of: ConferenceLevels.self)
    }

    nonisolated func start(writingTo url: URL) throws { try MainActor.assumeIsolated { try begin(url) } }
    nonisolated func restart() throws {}
    nonisolated func setMuted(_ muted: Bool) { MainActor.assumeIsolated { self.muted = muted } }
    nonisolated func stop() {
        MainActor.assumeIsolated {
            feed?.cancel()
            writer?.finish()
            writer = nil
        }
    }

    private func begin(_ url: URL) throws {
        let file = try AVAudioFile(forReading: source), rate = file.processingFormat.sampleRate
        let writer = try ConferenceRecordingWriter(url: url, sampleRate: rate, channels: 2)
        self.writer = writer
        muted = false; maxMicLevel = 0; maxSystemLevel = 0
        feed = Task { [weak self, continuation] in
            let frames = AVAudioFrameCount(rate / 10)
            while !Task.isCancelled, let self {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return }
                if file.framePosition < file.length { try? file.read(into: buffer, frameCount: frames) }
                let count = Int(buffer.frameLength)
                if count > 0, let data = buffer.floatChannelData {
                    var sides = (0..<2).map { Array(UnsafeBufferPointer(start: data[min($0, Int(buffer.format.channelCount) - 1)], count: count)) }
                    if self.muted { sides[0] = sides[0].map { _ in 0 } }
                    writer.append(sides, frames: count)
                    let loud = sides.map { ($0.reduce(0) { $0 + $1 * $1 } / Float(count)).squareRoot() }
                    self.maxMicLevel = max(self.maxMicLevel, loud[0]); self.maxSystemLevel = max(self.maxSystemLevel, loud[1])
                    continuation.yield(ConferenceLevels(mic: loud[0], system: loud[1]))
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}

/// Dictates a file in real time instead of the microphone: `-debugDictationAudio <file>`.
struct DebugDictationCapturer: AudioCapturer {
    let source: URL
    let levels = AsyncStream<Float> { _ in }
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    init(source: URL) { self.source = source }

    func start(_ config: CaptureConfig) async throws -> AudioStream {
        stopped.withLock { $0 = false }
        let reader = try AudioWindowReader(url: source, layout: .mono, windowSeconds: 600)
        let samples = try reader.next()?.channels[0] ?? []
        let (stream, continuation) = AudioStream.makeStream()
        Task.detached { [stopped] in
            for start in stride(from: 0, to: samples.count, by: 1_600) where !stopped.withLock({ $0 }) {
                continuation.yield(AudioChunk(samples: Array(samples[start..<min(start + 1_600, samples.count)]), sampleRate: 16_000))
                try? await Task.sleep(for: .milliseconds(100))
            }
            while !stopped.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(50)) }
            continuation.finish()
        }
        return stream
    }

    func stop() async { stopped.withLock { $0 = true } }
}
#endif
