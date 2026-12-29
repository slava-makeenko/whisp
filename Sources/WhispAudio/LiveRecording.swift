import AVFoundation

/// Meetings are recorded as a plain stream of AAC frames. An `.m4a` gets its index only when it is
/// closed, so a crash or a power cut an hour into a call would leave a file nothing can open; a
/// stream stays playable up to its last frame. Finished recordings are repackaged as `.m4a`.
public enum LiveRecording {
    public static let fileExtension = "aac"

    public enum Failure: Error { case incomplete }

    /// Copies a finished or abandoned stream into an `.m4a` beside it, without re-encoding. The stream
    /// stays: delete it only once the new file is on record.
    public static func package(_ live: URL) async throws -> URL {
        let output = live.deletingPathExtension().appendingPathExtension("m4a")
        let staging = live.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: staging) }
        let asset = AVURLAsset(url: live, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        try await export.export(to: staging, as: .m4a)
        guard let recorded = duration(of: live), let packaged = duration(of: staging), packaged > recorded - 1 else {
            throw Failure.incomplete
        }
        try? FileManager.default.removeItem(at: output)   // a leftover of an attempt that wasn't recorded
        try FileManager.default.moveItem(at: staging, to: output)
        return output
    }

    /// Seconds of audio in the file, or nil when it can't be read.
    public static func duration(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    public struct Abandoned: Sendable, Equatable {
        public let url: URL
        public let startedAt: Date
        public let duration: Double
    }

    /// Streams in `directory` that belong to no saved meeting: the app died while recording them.
    public static func abandoned(in directory: URL, known: Set<String>) -> [Abandoned] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.compactMap { url in
            guard url.pathExtension == fileExtension, !known.contains(url.lastPathComponent),
                  let duration = duration(of: url), duration >= 1 else { return nil }
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            return Abandoned(url: url, startedAt: created ?? .now, duration: duration)
        }
        .sorted { $0.startedAt < $1.startedAt }
    }
}
