import Foundation
import SwiftData

/// A recorded online meeting (Conference Mode). The audio lives on disk as an `.m4a`; this row holds
/// its transcript + metadata. Local-only store (`conferences.store`); never synced.
@Model
public final class Conference {
    public var id: UUID = UUID()
    public var createdAt: Date = Date.now
    public var title: String = ""
    public var transcript: String = ""
    /// File name relative to `AppConstants.conferenceRecordingsDirectory()` — never an absolute URL,
    /// so the store survives the container moving.
    public var audioFileName: String = ""
    /// Optional AEC3-processed copy. The original recording is always retained for A/B comparison.
    public var echoCleanedAudioFileName: String = ""
    public var durationMs: Int = 0
    public var sourceAppBundleID: String?
    public var wordCount: Int = 0
    /// AI summary of the transcript (empty until generated). Default keeps lightweight migration.
    public var summary: String = ""
    /// JSON map of diarized label → custom display name (e.g. {"Собеседник 1":"Аня"}). Empty = none.
    public var speakerNames: String = ""
    /// `Status` raw value; empty for finished meetings and those saved before statuses existed.
    public var statusRaw: String = ""
    /// Why transcription failed — a fixed English string the UI translates.
    public var statusDetail: String = ""
    /// The Markdown note saved for this meeting and the fingerprint of its last written text (`NoteFile`).
    public var noteFileName: String = ""
    public var noteFingerprint: String = ""

    public init() {}

    public init(title: String, audioFileName: String, createdAt: Date = .now,
                durationMs: Int = 0, sourceAppBundleID: String? = nil, transcript: String = "") {
        self.title = title
        self.audioFileName = audioFileName
        self.createdAt = createdAt
        self.durationMs = durationMs
        self.sourceAppBundleID = sourceAppBundleID
        self.transcript = transcript
        self.wordCount = transcript.split(whereSeparator: \.isWhitespace).count
    }
}

extension Conference {
    public enum Status: String, Sendable {
        case finished = ""
        /// Saved, transcription not finished yet. Left over at launch → it is picked up again.
        case pending
        /// Picked up again after a restart. Left over at launch → `interrupted`, so a recording that
        /// crashes the app can't do it on every launch.
        case resumed
        case interrupted, failed, noSpeech, noAudio
    }

    public var status: Status {
        get { Status(rawValue: statusRaw) ?? .finished }
        set { statusRaw = newValue.rawValue }
    }

    /// Absolute URL of the recording, resolved at read time from the relative file name.
    public var audioURL: URL? {
        guard !audioFileName.isEmpty,
              let dir = try? AppConstants.conferenceRecordingsDirectory() else { return nil }
        return dir.appendingPathComponent(audioFileName)
    }

    /// Absolute URL of the derived echo-cleaned copy, when one has been generated.
    public var echoCleanedAudioURL: URL? {
        guard !echoCleanedAudioFileName.isEmpty,
              let dir = try? AppConstants.conferenceRecordingsDirectory() else { return nil }
        return dir.appendingPathComponent(echoCleanedAudioFileName)
    }
}
