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

    @Test @available(macOS 14.2, *)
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

    @Test func reducesSyntheticSpeakerEchoAfterConvergence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisp-aec3-effect-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let inputURL = directory.appendingPathComponent("echo.wav")
        let outputURL = directory.appendingPathComponent("cleaned.m4a")
        let originalMic = try Self.writeEchoFixture(to: inputURL, seconds: 8)

        _ = try ConferenceEchoCleaner.clean(inputURL: inputURL, outputURL: outputURL)

        let output = try AVAudioFile(forReading: outputURL)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: output.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(output.length)))
        try output.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        let cleanedMic = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let comparisonStart = 4 * 48_000
        let comparableCount = min(originalMic.count, cleanedMic.count)
        let originalRMS = Self.rms(originalMic[comparisonStart..<comparableCount])
        let cleanedRMS = Self.rms(cleanedMic[comparisonStart..<comparableCount])

        #expect(cleanedRMS < originalRMS * 0.95)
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
        var writer: ConferenceRecordingWriter? = try ConferenceRecordingWriter(
            url: url, sampleRate: 48_000, channels: 2)
        writer?.append([left, right], frames: frameCount)
        writer?.finish()
        writer = nil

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

    private static func writeEchoFixture(to url: URL, seconds: Int) throws -> [Float] {
        let sampleRate = 48_000
        let frameCount = sampleRate * seconds
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: Double(sampleRate),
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

        var render = [Float](repeating: 0, count: frameCount)
        var mic = [Float](repeating: 0, count: frameCount)
        var state: UInt32 = 0x1234_5678
        for i in 0..<frameCount {
            state = 1_664_525 &* state &+ 1_013_904_223
            render[i] = (Float(state) / Float(UInt32.max) * 2 - 1) * 0.18
            let delayed = i >= 4_800 ? render[i - 4_800] * 0.45 : 0
            let reflection = i >= 5_280 ? render[i - 5_280] * 0.12 : 0
            mic[i] = delayed + reflection
            channels[0][i] = mic[i]
            channels[1][i] = render[i]
        }
        try file.write(from: buffer)
        return mic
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
