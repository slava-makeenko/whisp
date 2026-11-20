import Foundation
@preconcurrency import FluidAudio

public protocol FileSpeakerDiarizing: Sendable {
    func diarizeFile(_ url: URL) async throws -> [DiarizedSegment]
}

/// Offline file diarization. FluidAudio downmixes/resamples into a disk-backed mono source;
/// speaker identities are scoped to this file, not shared with conference channel labels.
public actor FileSpeakerDiarizer: FileSpeakerDiarizing {
    private var manager: OfflineDiarizerManager?
    private var processing = false

    public init() {}

    public enum Failure: Error { case busy, invalidSegment }

    public func diarizeFile(_ url: URL) async throws -> [DiarizedSegment] {
        try Task.checkCancellation()
        guard !processing else { throw Failure.busy }
        processing = true
        defer { processing = false }
        if manager == nil {
            let candidate = OfflineDiarizerManager()
            try await candidate.prepareModels()
            try Task.checkCancellation()
            manager = candidate
        }
        guard let manager else { return [] }
        let result: DiarizationResult
        do {
            result = try await manager.process(url)
        } catch OfflineDiarizationError.noSpeechDetected {
            try Task.checkCancellation()
            return []
        }
        // Core ML work may finish before cancellation is observed; never publish that result.
        try Task.checkCancellation()
        return try Self.orderedSegments(result.segments.map {
            DiarizedSegment(speakerId: $0.speakerId,
                            start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
        })
    }

    static func orderedSegments(_ segments: [DiarizedSegment]) throws -> [DiarizedSegment] {
        guard segments.allSatisfy({ !$0.speakerId.isEmpty && $0.start.isFinite && $0.end.isFinite
            && $0.start >= 0 && $0.end > $0.start }) else { throw Failure.invalidSegment }
        return segments.enumerated().sorted {
            $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start
        }.map(\.element)
    }
}
