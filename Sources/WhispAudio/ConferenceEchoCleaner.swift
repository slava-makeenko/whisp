import Foundation
import AVFoundation
import AudioToolbox
import WhispAEC3

public enum ConferenceEchoCleaningError: LocalizedError, Sendable {
    case stereoRecordingRequired
    case identicalChannels
    case cannotCreateAudioFormat
    case cannotCreateProcessor
    case audioOperation(String, OSStatus)
    case processingFailed

    public var errorDescription: String? {
        switch self {
        case .stereoRecordingRequired:
            "Echo cleaning needs a Conference recording with separate mic and system channels."
        case .identicalChannels:
            "This recording has identical mic and system channels, so AEC3 has no separate echo reference. Recordings made with the updated Conference capture are supported."
        case .cannotCreateAudioFormat:
            "Could not create the audio format used for echo cleaning."
        case .cannotCreateProcessor:
            "Could not start the WebRTC AEC3 processor."
        case .audioOperation(let operation, let status):
            "Audio operation \(operation) failed (\(status))."
        case .processingFailed:
            "WebRTC AEC3 could not process an audio frame."
        }
    }
}

public struct ConferenceEchoCleaningResult: Sendable {
    public let durationSeconds: Double
    public let estimatedDelayMs: Int
}

/// Offline WebRTC AEC3 pass for Conference recordings.
///
/// Input is the Conference stereo layout (L = microphone/capture, R = system/render). The output
/// keeps that layout, replacing only the microphone channel with AEC3's cleaned signal. The system
/// channel stays untouched, so the result can still be used by the existing Duo transcriber.
public enum ConferenceEchoCleaner {
    private static let sampleRate = 48_000
    private static let initialDelayMs = 100

    public static func clean(inputURL: URL, outputURL: URL) throws -> ConferenceEchoCleaningResult {
        let probe = try AVAudioFile(forReading: inputURL)
        guard probe.processingFormat.channelCount >= 2 else {
            throw ConferenceEchoCleaningError.stereoRecordingRequired
        }
        let sourceDuration = Double(probe.length) / probe.processingFormat.sampleRate

        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: Double(sampleRate),
                                               channels: 2,
                                               interleaved: false) else {
            throw ConferenceEchoCleaningError.cannotCreateAudioFormat
        }
        guard let processor = whisp_aec3_create(Int32(sampleRate), Int32(initialDelayMs)) else {
            throw ConferenceEchoCleaningError.cannotCreateProcessor
        }
        defer { whisp_aec3_destroy(processor) }

        let frameSamples = Int(whisp_aec3_frame_samples(processor))
        guard frameSamples > 0,
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat,
                                                 frameCapacity: AVAudioFrameCount(frameSamples)) else {
            throw ConferenceEchoCleaningError.cannotCreateAudioFormat
        }

        var sourceFile: ExtAudioFileRef?
        try check(ExtAudioFileOpenURL(inputURL as CFURL, &sourceFile), operation: "open")
        guard let sourceFile else {
            throw ConferenceEchoCleaningError.audioOperation("open", kAudio_FileNotFoundError)
        }
        defer { ExtAudioFileDispose(sourceFile) }

        var clientFormat = targetFormat.streamDescription.pointee
        try withUnsafePointer(to: &clientFormat) { pointer in
            try check(ExtAudioFileSetProperty(sourceFile,
                                              kExtAudioFileProperty_ClientDataFormat,
                                              UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                                              pointer),
                      operation: "convert")
        }
        try verifyChannelsAreDistinct(sourceFile: sourceFile, buffer: inputBuffer)

        let fileManager = FileManager.default
        let temporaryURL = outputURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)-aec3.m4a")
        defer { try? fileManager.removeItem(at: temporaryURL) }

        var estimatedDelayMs = -1
        do {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 2,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                AVEncoderBitRateKey: 192_000,
            ]
            let outputFile = try AVAudioFile(forWriting: temporaryURL,
                                             settings: settings,
                                             commonFormat: .pcmFormatFloat32,
                                             interleaved: false)
            var cleanedMic = [Float](repeating: 0, count: frameSamples)

            while true {
                if Task<Never, Never>.isCancelled { throw CancellationError() }

                inputBuffer.frameLength = inputBuffer.frameCapacity
                var framesToRead = UInt32(frameSamples)
                try check(ExtAudioFileRead(sourceFile, &framesToRead,
                                           inputBuffer.mutableAudioBufferList),
                          operation: "read")
                guard framesToRead > 0 else { break }
                guard let channels = inputBuffer.floatChannelData else {
                    throw ConferenceEchoCleaningError.cannotCreateAudioFormat
                }

                let validFrames = Int(framesToRead)
                if validFrames < frameSamples {
                    channels[0].advanced(by: validFrames)
                        .initialize(repeating: 0, count: frameSamples - validFrames)
                    channels[1].advanced(by: validFrames)
                        .initialize(repeating: 0, count: frameSamples - validFrames)
                }

                let processed = cleanedMic.withUnsafeMutableBufferPointer { output in
                    whisp_aec3_process(processor, channels[1], channels[0], output.baseAddress,
                                       numericCast(frameSamples))
                }
                guard processed else { throw ConferenceEchoCleaningError.processingFailed }

                cleanedMic.withUnsafeBufferPointer { cleaned in
                    if let base = cleaned.baseAddress {
                        channels[0].update(from: base, count: validFrames)
                    }
                }
                inputBuffer.frameLength = framesToRead
                try outputFile.write(from: inputBuffer)
            }
            estimatedDelayMs = Int(whisp_aec3_delay_ms(processor))
        }

        if fileManager.fileExists(atPath: outputURL.path) {
            try fileManager.removeItem(at: outputURL)
        }
        try fileManager.moveItem(at: temporaryURL, to: outputURL)
        return ConferenceEchoCleaningResult(durationSeconds: sourceDuration,
                                             estimatedDelayMs: estimatedDelayMs)
    }

    private static func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw ConferenceEchoCleaningError.audioOperation(operation, status)
        }
    }

    /// Rejects the old broken capture layout where Core Audio duplicated one source into both
    /// channels. The threshold is deliberately strict (~100 dB similarity), so ordinary acoustic
    /// echo never trips it. At most the first minute is decoded and the file is then rewound.
    private static func verifyChannelsAreDistinct(sourceFile: ExtAudioFileRef,
                                                  buffer: AVAudioPCMBuffer) throws {
        let maximumFrames = sampleRate * 60
        var analyzedFrames = 0
        var signalPower = 0.0
        var differencePower = 0.0

        while analyzedFrames < maximumFrames {
            buffer.frameLength = buffer.frameCapacity
            var framesToRead = min(UInt32(buffer.frameCapacity),
                                   UInt32(maximumFrames - analyzedFrames))
            try check(ExtAudioFileRead(sourceFile, &framesToRead, buffer.mutableAudioBufferList),
                      operation: "analyze")
            guard framesToRead > 0 else { break }
            guard let channels = buffer.floatChannelData else {
                throw ConferenceEchoCleaningError.cannotCreateAudioFormat
            }

            for index in 0..<Int(framesToRead) {
                let mic = Double(channels[0][index])
                let system = Double(channels[1][index])
                signalPower += mic * mic + system * system
                let difference = mic - system
                differencePower += difference * difference
            }
            analyzedFrames += Int(framesToRead)
        }

        try check(ExtAudioFileSeek(sourceFile, 0), operation: "rewind")
        let averagePower = analyzedFrames > 0 ? signalPower / Double(analyzedFrames) : 0
        if averagePower > 1e-10, differencePower / signalPower < 1e-10 {
            throw ConferenceEchoCleaningError.identicalChannels
        }
    }
}
