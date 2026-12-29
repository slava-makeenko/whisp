import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import WhispAudio

@Suite struct ConferenceEchoCleanerTests {
    @Test func createsStereoCopyAndPreservesDuration() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisp-aec3-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let inputURL = directory.appendingPathComponent("input.m4a")
        let outputURL = directory.appendingPathComponent("cleaned.m4a")
        try Self.writeStereoFixture(to: inputURL, seconds: 2)

        let result = try ConferenceEchoCleaner.clean(inputURL: inputURL, outputURL: outputURL)

        #expect(FileManager.default.fileExists(atPath: outputURL.path))
        let output = try AVAudioFile(forReading: outputURL)
        #expect(output.processingFormat.channelCount == 2)
        #expect(abs(result.durationSeconds - 2) < 0.02)
        let outputDuration = Double(output.length) / output.processingFormat.sampleRate
        #expect(abs(outputDuration - 2) < 0.03)
    }

    @Test func rejectsRecordingWithoutSeparateSystemChannel() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisp-aec3-mono-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let inputURL = directory.appendingPathComponent("mono.wav")
        let outputURL = directory.appendingPathComponent("cleaned.m4a")
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: 48_000,
                                                channels: 1,
                                                interleaved: false))
        let file = try AVAudioFile(forWriting: inputURL,
                                   settings: Self.wavSettings(channels: 1),
                                   commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        try file.write(from: buffer)

        #expect(throws: ConferenceEchoCleaningError.self) {
            try ConferenceEchoCleaner.clean(inputURL: inputURL, outputURL: outputURL)
        }
        #expect(!FileManager.default.fileExists(atPath: outputURL.path))
    }

    @Test func rejectsRecordingWithDuplicatedChannels() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisp-aec3-duplicate-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let inputURL = directory.appendingPathComponent("duplicate.wav")
        let outputURL = directory.appendingPathComponent("cleaned.m4a")
        try Self.writeIdenticalStereoFixture(to: inputURL)

        #expect(throws: ConferenceEchoCleaningError.self) {
            try ConferenceEchoCleaner.clean(inputURL: inputURL, outputURL: outputURL)
        }
        #expect(!FileManager.default.fileExists(atPath: outputURL.path))
    }

    @Test
    func aggregateDeviceDoesNotStackOutputStreams() {
        let description = ConferenceCapturer.makeAggregateDescription(
            aggregateUID: "test.aggregate", tapUID: "test.tap", micUID: "test.mic")

        #expect(description[kAudioAggregateDeviceIsStackedKey] as? Bool == false)
        let subdevices = description[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]]
        let micUID = subdevices?.first?[kAudioSubDeviceUIDKey] as? String
        #expect(micUID == "test.mic")
        let taps = description[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        let tapUID = taps?.first?[kAudioSubTapUIDKey] as? String
        #expect(tapUID == "test.tap")
    }

    /// The echo has to go and the user's own voice has to stay. Compared with the same recording
    /// merely re-encoded, so the AAC encoder's own losses can't pass for echo cancellation.
    @Test func removesSpeakerEchoButKeepsTheUsersVoice() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisp-aec3-effect-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let inputURL = directory.appendingPathComponent("echo.wav")
        let outputURL = directory.appendingPathComponent("cleaned.m4a")
        let reencodedURL = directory.appendingPathComponent("reencoded.m4a")
        try Self.writeEchoFixture(to: inputURL, reencodedCopy: reencodedURL, seconds: 14)
        _ = try ConferenceEchoCleaner.clean(inputURL: inputURL, outputURL: outputURL)

        let before = try Self.micChannel(of: reencodedURL), after = try Self.micChannel(of: outputURL)
        let echoOnly = 6 * 48_000..<9 * 48_000, voiceOnly = 11 * 48_000..<13 * 48_000
        #expect(Self.rms(after[echoOnly]) < Self.rms(before[echoOnly]) * 0.1)      // at least 20 dB
        #expect(Self.rms(after[voiceOnly]) > Self.rms(before[voiceOnly]) * 0.7)    // within 3 dB
    }

    @Test func conferenceWriterKeepsChannelsSeparate() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisp-stereo-writer-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("stereo.m4a")
        let frameCount = 48_000
        let left = (0..<frameCount).map {
            Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) * 0.2
        }
        let right = (0..<frameCount).map {
            Float(sin(2 * Double.pi * 880 * Double($0) / 48_000)) * 0.2
        }
        // The transcriber opens the file right after `finish()`, while the writer is still alive.
        let writer = try ConferenceRecordingWriter(url: url, sampleRate: 48_000, channels: 2)
        writer.append([left, right], frames: frameCount)
        writer.finish()
        #expect(!writer.didFail)

        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channels = try #require(buffer.floatChannelData)
        let frames = Int(buffer.frameLength)
        var difference: Float = 0
        for i in 0..<frames { difference += abs(channels[0][i] - channels[1][i]) }

        #expect(difference / Float(frames) > 0.05)
    }

    private static func writeStereoFixture(to url: URL, seconds: Int) throws {
        let sampleRate = 48_000
        let frameCount = sampleRate * seconds
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: Double(sampleRate),
                                                channels: 2,
                                                interleaved: false))
        let settings: [String: Any] = url.pathExtension == "m4a"
            ? [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            : wavSettings(channels: 2)
        let file = try AVAudioFile(forWriting: url,
                                   settings: settings,
                                   commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format,
                                                   frameCapacity: AVAudioFrameCount(frameCount)))
        let channels = try #require(buffer.floatChannelData)
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let delay = sampleRate / 10
        for i in 0..<frameCount {
            let render = Float(sin(2 * Double.pi * 440 * Double(i) / Double(sampleRate))) * 0.2
            channels[1][i] = render
            let echoedIndex = i - delay
            let echo = echoedIndex >= 0
                ? Float(sin(2 * Double.pi * 440 * Double(echoedIndex) / Double(sampleRate))) * 0.1
                : 0
            let near = Float(sin(2 * Double.pi * 220 * Double(i) / Double(sampleRate))) * 0.03
            channels[0][i] = echo + near
        }
        try file.write(from: buffer)
    }

    /// 0–10 s: band-limited noise from the speakers, echoed into the mic. From 10 s on the speakers are
    /// silent and only the user's voice (a 220 Hz tone with harmonics) is in the mic.
    private static func writeEchoFixture(to url: URL, reencodedCopy: URL, seconds: Int) throws {
        let frameCount = 48_000 * seconds
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        let channels = try #require(buffer.floatChannelData)
        buffer.frameLength = AVAudioFrameCount(frameCount)

        var state: UInt32 = 0x1234_5678
        var low: Float = 0
        for i in 0..<frameCount {
            state = 1_664_525 &* state &+ 1_013_904_223
            low += 0.25 * ((Float(state) / Float(UInt32.max) * 2 - 1) - low)
            channels[1][i] = i < 10 * 48_000 ? low * 0.6 : 0
        }
        for i in 0..<frameCount {
            let echo = (i >= 4_800 ? channels[1][i - 4_800] * 0.45 : 0) + (i >= 5_280 ? channels[1][i - 5_280] * 0.12 : 0)
            let t = 2 * Double.pi * 220 * Double(i) / 48_000
            let voice = i >= 10 * 48_000 ? Float(sin(t) + 0.5 * sin(2 * t) + 0.3 * sin(3 * t)) * 0.1 : 0
            channels[0][i] = echo + voice
        }
        for (target, settings) in [(url, wavSettings(channels: 2)),
                                   (reencodedCopy, [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                                                    AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000])] {
            let file = try AVAudioFile(forWriting: target, settings: settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
            file.close()
        }
    }

    private static func micChannel(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private static func writeIdenticalStereoFixture(to url: URL) throws {
        let frameCount = 48_000
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: 48_000,
                                                channels: 2,
                                                interleaved: false))
        let file = try AVAudioFile(forWriting: url,
                                   settings: wavSettings(channels: 2),
                                   commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format,
                                                   frameCapacity: AVAudioFrameCount(frameCount)))
        let channels = try #require(buffer.floatChannelData)
        buffer.frameLength = AVAudioFrameCount(frameCount)
        for index in 0..<frameCount {
            let sample = Float(sin(2 * Double.pi * 440 * Double(index) / 48_000)) * 0.2
            channels[0][index] = sample
            channels[1][index] = sample
        }
        try file.write(from: buffer)
    }

    private static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
    }

    private static func wavSettings(channels: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }
}
