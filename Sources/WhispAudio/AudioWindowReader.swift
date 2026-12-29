import AVFoundation

/// Reads an audio file as 16 kHz windows for recognition. Windows end at the quietest moment near
/// their limit rather than at a fixed second, so words aren't cut in half at every boundary, and one
/// resampler runs through the whole file, so no samples are lost between windows.
public final class AudioWindowReader {
    public enum Layout: Sendable {
        case mono        // every channel mixed into one
        case stereo      // first two channels kept apart (a mono file yields one)
    }
    public struct Window: Sendable {
        public let start: Double          // seconds from the beginning of the file
        public let channels: [[Float]]    // 16 kHz, equal lengths
    }

    public static let sampleRate = 16_000.0
    public let duration: Double

    private let file: AVAudioFile
    private let mixFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let windowFrames: Int
    private let searchFrames: Int
    private var pending: [[Float]]
    private var consumed = 0
    private var finished = false

    public init(url: URL, layout: Layout, windowSeconds: Double) throws {
        file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard file.length > 0, source.sampleRate > 0, source.channelCount > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let count: AVAudioChannelCount = layout == .stereo ? min(2, source.channelCount) : 1
        guard let mix = AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: count),
              let target = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: count) else {
            throw CocoaError(.fileReadUnknown)
        }
        mixFormat = mix
        targetFormat = target
        converter = source.sampleRate == Self.sampleRate ? nil : AVAudioConverter(from: mix, to: target)
        if source.sampleRate != Self.sampleRate, converter == nil { throw CocoaError(.fileReadUnknown) }
        duration = Double(file.length) / source.sampleRate
        windowFrames = Int(windowSeconds * Self.sampleRate)
        searchFrames = windowFrames / 5
        pending = Array(repeating: [], count: Int(count))
    }

    /// The next window, or nil at the end of the file.
    public func next() throws -> Window? {
        while !finished, pending[0].count < windowFrames { try readMore() }
        let available = pending[0].count
        guard available > 0 else { return nil }
        let end = available <= windowFrames && finished
            ? available
            : Self.quietestCut(in: pending, limit: min(windowFrames, available), search: searchFrames)
        let window = Window(start: Double(consumed) / Self.sampleRate, channels: pending.map { Array($0[..<end]) })
        for channel in pending.indices { pending[channel].removeFirst(end) }
        consumed += end
        return window
    }

    /// End of the window: the middle of the quietest 100 ms within `search` samples before `limit`.
    public static func quietestCut(in channels: [[Float]], limit: Int, search: Int) -> Int {
        let frame = 1_600
        guard search >= frame, limit > search else { return limit }
        var best = limit, bestEnergy = Float.infinity
        var start = limit - search
        while start + frame <= limit {
            var energy: Float = 0
            for channel in channels { for i in start..<(start + frame) { energy += channel[i] * channel[i] } }
            if energy <= bestEnergy { bestEnergy = energy; best = start + frame / 2 }
            start += frame / 2
        }
        return best
    }

    private func readMore() throws {
        let capacity = AVAudioFrameCount(file.processingFormat.sampleRate * 5)
        guard let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
            throw CocoaError(.fileReadUnknown)
        }
        if file.framePosition < file.length { try file.read(into: raw, frameCount: capacity) }
        let ended = raw.frameLength == 0
        if ended { finished = true }
        guard let mixed = ended ? nil : mix(raw) else {
            if ended, converter != nil { try convert(nil) }   // flush the resampler's tail
            return
        }
        if converter != nil { try convert(mixed) } else { append(mixed) }
    }

    private func mix(_ raw: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let source = raw.floatChannelData,
              let output = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: raw.frameLength),
              let destination = output.floatChannelData else { return nil }
        output.frameLength = raw.frameLength
        let frames = Int(raw.frameLength), channels = Int(raw.format.channelCount)
        if mixFormat.channelCount > 1 || channels == 1 {
            for c in 0..<Int(mixFormat.channelCount) { destination[c].update(from: source[c], count: frames) }
        } else {
            let scale = 1 / Float(channels)
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += source[c][i] }
                destination[0][i] = sum * scale
            }
        }
        return output
    }

    private func convert(_ input: AVAudioPCMBuffer?) throws {
        guard let converter else { return }
        let frames = Double(input?.frameLength ?? 0) * Self.sampleRate / mixFormat.sampleRate
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(frames) + 4_096) else {
            throw CocoaError(.fileReadUnknown)
        }
        var next = input
        let atEnd = input == nil
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard let buffer = next else { inputStatus.pointee = atEnd ? .endOfStream : .noDataNow; return nil }
            next = nil
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw error ?? CocoaError(.fileReadCorruptFile) }
        append(output)
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        for c in pending.indices {
            pending[c].append(contentsOf: UnsafeBufferPointer(start: data[c], count: Int(buffer.frameLength)))
        }
    }
}
