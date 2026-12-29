import Foundation
import SwiftData

/// Recognized speech with a stable speaker identity and times relative to the imported file.
public struct FileTranscriptTurn: Codable, Sendable, Equatable {
    public let speakerID: String
    public let start: Double
    public let end: Double
    public let text: String

    public init(speakerID: String, start: Double, end: Double, text: String) {
        self.speakerID = speakerID
        self.start = start
        self.end = end
        self.text = text
    }
}

/// A completed file transcription (audio or video). The transcript lives here; the original file is
/// copied into `AppConstants.fileTranscriptionsDirectory()` so it can be opened or removed
/// independently. Local-only store (`fileTranscriptions.store`); never synced.
@Model
public final class FileTranscription {
    public var id: UUID = UUID()
    public var createdAt: Date = Date.now
    public var title: String = ""
    public var transcript: String = ""
    /// Original display name (e.g. "meeting.mp4"), kept even after the stored file is removed.
    public var originalName: String = ""
    /// File name relative to `AppConstants.fileTranscriptionsDirectory()`; empty once the user
    /// removes the attached file (the transcript stays).
    public var storedFileName: String = ""
    public var wordCount: Int = 0
    /// AI summary of the transcript (empty until generated). Default keeps lightweight migration.
    public var summary: String = ""
    /// Optional inline payloads allow existing stores to migrate without child entities.
    public private(set) var turnsData: Data?
    public private(set) var speakerNamesData: Data?

    public init() {}

    public init(title: String, transcript: String, originalName: String,
                storedFileName: String, createdAt: Date = .now) {
        self.title = title
        self.transcript = transcript
        self.originalName = originalName
        self.storedFileName = storedFileName
        self.createdAt = createdAt
        self.wordCount = transcript.split(whereSeparator: \.isWhitespace).count
    }
}

extension FileTranscription {
    public func transcriptTurns() throws -> [FileTranscriptTurn] {
        guard let turnsData else { return [] }
        return try JSONDecoder().decode([FileTranscriptTurn].self, from: turnsData)
    }

    public func speakerNames() throws -> [String: String] {
        guard let speakerNamesData else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: speakerNamesData)
    }

    /// Validate and encode before changing the existing transcript, so a failed replacement is atomic.
    public func replaceTurns(_ turns: [FileTranscriptTurn]) throws {
        guard turns.allSatisfy({ !$0.speakerID.isEmpty && $0.start.isFinite && $0.end.isFinite
            && $0.start >= 0 && $0.end >= $0.start }) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let ordered = turns.enumerated().sorted {
            $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start
        }.map(\.element)
        let encoded = try JSONEncoder().encode(ordered)
        let text = ordered.map(\.text).joined(separator: "\n")
        turnsData = encoded
        transcript = text
        wordCount = text.split(whereSeparator: \.isWhitespace).count
        summary = ""
    }

    /// Display names never modify speaker IDs or recognized text.
    public func renameSpeaker(_ speakerID: String, to name: String) throws {
        var names = try speakerNames()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names[speakerID] = trimmed.isEmpty ? nil : trimmed
        speakerNamesData = try JSONEncoder().encode(names)
    }

    /// Name shown for every speaker: the user's own, or `label` with the number by first appearance.
    public func speakerDisplayNames(label: (Int) -> String = { "Спикер \($0)" }) throws -> [String: String] {
        var names = try speakerNames()
        var seen = Set<String>()
        for turn in try transcriptTurns() where seen.insert(turn.speakerID).inserted {
            if names[turn.speakerID] == nil { names[turn.speakerID] = label(seen.count) }
        }
        return names
    }

    public static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "--:--" }
        let value = Int(seconds)
        return String(format: "%02d:%02d:%02d", value / 3600, (value % 3600) / 60, value % 60)
    }

    public func dialogueText(label: (Int) -> String = { "Спикер \($0)" }) throws -> String {
        let turns = try transcriptTurns()
        guard !turns.isEmpty else { return transcript }
        let names = try speakerDisplayNames(label: label)
        return turns.map {
            "[\(Self.timestamp($0.start))] \(names[$0.speakerID] ?? $0.speakerID): \($0.text)"
        }.joined(separator: "\n\n")
    }

    /// Absolute URL of the attached file, or `nil` if it was removed.
    public var fileURL: URL? {
        guard !storedFileName.isEmpty,
              let dir = try? AppConstants.fileTranscriptionsDirectory() else { return nil }
        return dir.appendingPathComponent(storedFileName)
    }
}
