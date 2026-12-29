import WhispASR

/// Diarizers drop replies shorter than a second and trim the edges of longer ones. This hands every
/// bit of speech they left out to the voice closest in time, so nothing said goes missing.
enum SpeechCoverage {
    static let frame = 800                 // samples: 50 ms at 16 kHz
    static let threshold: Float = 0.0015
    private static let step = Double(frame) / 16_000
    private static let bridge = 5          // frames of quiet inside one phrase
    private static let margin = 2          // frames kept around it: words start and end softly
    private static let shortest = 6        // frames; anything briefer on its own is a click
    private static let reach = 1.0         // seconds; farther than this it's a separate reply

    /// Loudness of 16 kHz audio, one value per `frame`.
    static func loudness(_ samples: [Float]) -> [Float] {
        stride(from: 0, to: samples.count, by: frame).map { start in
            let end = min(start + frame, samples.count)
            var sum: Float = 0
            for i in start..<end { sum += samples[i] * samples[i] }
            return (sum / Float(end - start)).squareRoot()
        }
    }

    static func complete(_ segments: [DiarizedSegment], loudness: [Float]) -> [DiarizedSegment] {
        guard !segments.isEmpty else { return [] }
        var result = segments
        let total = Double(loudness.count) * step
        for run in missedSpeech(segments, loudness) {
            let start = Double(run.lowerBound) * step, end = Double(run.upperBound) * step
            let before = result.indices.filter { result[$0].start < start }.max { result[$0].end < result[$1].end }
            let after = result.indices.filter { result[$0].start >= start }.min { result[$0].start < result[$1].start }
            let gapBefore = before.map { max(0, start - result[$0].end) } ?? .infinity
            let gapAfter = after.map { max(0, result[$0].start - end) } ?? .infinity
            guard min(gapBefore, gapAfter) <= step || run.count >= shortest,
                  let closest = gapBefore <= gapAfter ? before : after else { continue }
            let from = max(start - Double(margin) * step, before.map { result[$0].end } ?? 0)
            let to = min(end + Double(margin) * step, after.map { result[$0].start } ?? total)
            let voice = result[closest]
            if min(gapBefore, gapAfter) > reach {
                result.append(.init(speakerId: voice.speakerId, start: min(from, start), end: max(to, end)))
            } else {
                result[closest] = .init(speakerId: voice.speakerId, start: min(voice.start, from), end: max(voice.end, to))
            }
        }
        return result.sorted { $0.start < $1.start }
    }

    /// Stretches of audible frames that belong to no segment.
    private static func missedSpeech(_ segments: [DiarizedSegment], _ loudness: [Float]) -> [Range<Int>] {
        var covered = [Bool](repeating: false, count: loudness.count)
        for segment in segments {
            let first = min(max(0, Int(segment.start / step)), covered.count)
            let last = min(max(first, Int((segment.end / step).rounded(.up))), covered.count)
            for i in first..<last { covered[i] = true }
        }
        var runs: [Range<Int>] = []
        for i in loudness.indices where !covered[i] && loudness[i] > threshold {
            if let last = runs.last, i - last.upperBound <= bridge, !covered[last.upperBound..<i].contains(true) {
                runs[runs.count - 1] = last.lowerBound..<(i + 1)
            } else {
                runs.append(i..<(i + 1))
            }
        }
        return runs
    }
}
