import Foundation
import AVFoundation

/// Serial-queue-backed AAC writer for Conference Mode. The capture IO block hands it mixed
/// float frames; the encode happens off the audio callback on a private serial queue so the IO cycle
/// never blocks on file I/O.
///
/// `@unchecked Sendable`: all mutable state is confined to `queue`.
public final class ConferenceRecordingWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.slavamakeenko.whisp.conference.writer", qos: .userInitiated)
    private let file: AVAudioFile
    public let url: URL
    private let format: AVAudioFormat
    private let inputRate: Double
    private var failed = false
    private var closed = false
    private var converter: AVAudioConverter?

    /// Creates an AAC file at `url` (the extension picks the container, see `LiveRecording`), encoding
    /// `channels`-channel float audio at `sampleRate`.
    public init(url: URL, sampleRate: Double, channels: AVAudioChannelCount) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: min(sampleRate, 48_000),   // plenty for speech; faster AAC can't be repackaged
            AVNumberOfChannelsKey: Int(channels),
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        // `processingFormat` (what `write(from:)` expects) is derived from these args: float32,
        // non-interleaved, at the settings sample rate — which is exactly what the mixer feeds.
        self.file = try AVAudioFile(forWriting: url, settings: settings,
                                    commonFormat: .pcmFormatFloat32, interleaved: false)
        self.format = file.processingFormat
        self.url = url
        self.inputRate = sampleRate
    }

    /// Appends `frames` frames. `channelData[c]` holds `frames` floats for channel `c`; a mono mix
    /// passes a single-element array. `sampleRate` may differ from the file's (the microphone was
    /// swapped mid-recording) — the samples are then resampled so the recording keeps its speed.
    public func append(_ channelData: [[Float]], frames: Int, sampleRate: Double? = nil) {
        guard frames > 0, !channelData.isEmpty else { return }
        queue.async { [self] in
            let rate = sampleRate ?? inputRate
            guard !failed, !closed,
                  let source = rate == format.sampleRate
                    ? format : AVAudioFormat(standardFormatWithSampleRate: rate, channels: format.channelCount),
                  let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(frames)),
                  let dst = buffer.floatChannelData else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            for c in 0..<Int(format.channelCount) {
                let src = channelData[min(c, channelData.count - 1)]
                src.withUnsafeBufferPointer { p in
                    guard let base = p.baseAddress else { return }
                    dst[c].update(from: base, count: min(frames, p.count))
                }
            }
            guard let output = source == format ? buffer : resampled(buffer) else { return }
            do { try file.write(from: output) } catch { failed = true }
        }
    }

    /// True once a write failed (disk full, volume gone): everything after that point is missing.
    public var didFail: Bool { queue.sync { failed } }

    /// Drains pending writes and finalizes the file, so it is readable as soon as this returns.
    public func finish() {
        queue.sync {
            guard !closed else { return }
            closed = true
            file.close()
        }
    }

    private func resampled(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: format)
        }
        let capacity = AVAudioFrameCount(Double(input.frameLength) * format.sampleRate / input.format.sampleRate) + 1024
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var pending: AVAudioPCMBuffer? = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard let buffer = pending else { inputStatus.pointee = .noDataNow; return nil }
            pending = nil
            inputStatus.pointee = .haveData
            return buffer
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }
}
