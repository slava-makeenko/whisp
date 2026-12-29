import Foundation
import SwiftData

/// How every search field in the app compares text.
public enum TextSearch {
    public static func range(of query: String, in text: String, from: String.Index? = nil) -> Range<String.Index>? {
        text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                   range: (from ?? text.startIndex)..<text.endIndex, locale: .current)
    }

    /// The words around the first match, or the beginning of the text when there is none.
    static func excerpt(_ text: String, around query: String, before: Int = 40, length: Int = 180) -> String {
        let match = range(of: query, in: text)?.lowerBound ?? text.startIndex
        var start = text.index(match, offsetBy: -before, limitedBy: text.startIndex) ?? text.startIndex
        if start > text.startIndex {   // don't begin in the middle of a word
            start = text[start..<match].firstIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? match
        }
        let end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
        let words = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + words + (end < text.endIndex ? "…" : "")
    }
}

/// One place where the searched words were found.
public struct SearchHit: Identifiable, Sendable, Equatable {
    public enum Source: Sendable, CaseIterable { case meeting, file, dictation }
    public let source: Source
    public let recordID: UUID
    /// Empty for dictations and untitled records.
    public let title: String
    public let appBundleID: String?
    public let createdAt: Date
    /// The user's name for the speaker, or the raw label of a meeting speaker.
    public let speaker: String?
    public let text: String
    /// Which reply it is and when it begins, for transcripts that are split into replies.
    public let line: Int?
    public let start: Double?
    /// Replies of the same record that match too but aren't listed.
    public var more = 0

    public var id: String { "\(recordID)-\(line ?? -1)" }
}

/// Searches dictations, file transcripts and meetings at once, away from the main thread.
@ModelActor
public actor ArchiveSearch {
    private struct Reply { let line: Int?; let speaker: String?; let name: String?; let start: Double?; let text: String }

    /// Newest records first within each source; up to `perRecord` replies of each.
    public func hits(for query: String, perRecord: Int = 3, perSource: Int = 50) throws -> [SearchHit] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }

        var meetings: [SearchHit] = []
        for meeting in try modelContext.fetch(FetchDescriptor<Conference>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])) {
            try Task.checkCancellation()
            guard meetings.count < perSource else { break }
            let names = SpeakerNames.decode(meeting.speakerNames)
            meetings += hits(query, .meeting, meeting.id, meeting.title, meeting.createdAt, summary: meeting.summary, perRecord,
                             meeting.lines.enumerated().map { index, line in
                Reply(line: index, speaker: line.speaker, name: line.speaker.flatMap { names[$0] }, start: line.start, text: line.text)
            })
        }

        var files: [SearchHit] = []
        for file in try modelContext.fetch(FetchDescriptor<FileTranscription>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])) {
            try Task.checkCancellation()
            guard files.count < perSource else { break }
            let names = (try? file.speakerNames()) ?? [:], turns = (try? file.transcriptTurns()) ?? []
            files += hits(query, .file, file.id, file.title.isEmpty ? file.originalName : file.title, file.createdAt,
                          summary: file.summary, perRecord,
                          turns.isEmpty
                            ? [Reply(line: nil, speaker: nil, name: nil, start: nil, text: file.transcript)]
                            : turns.enumerated().map { index, turn in
                                Reply(line: index, speaker: nil, name: names[turn.speakerID], start: turn.start, text: turn.text)
                            })
        }

        var dictations: [SearchHit] = []
        for item in try modelContext.fetch(FetchDescriptor<Transcription>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])) {
            try Task.checkCancellation()
            guard dictations.count < perSource else { break }
            guard TextSearch.range(of: query, in: item.text) != nil else { continue }
            dictations.append(SearchHit(source: .dictation, recordID: item.id, title: "", appBundleID: item.appBundleID,
                                        createdAt: item.createdAt, speaker: nil,
                                        text: TextSearch.excerpt(item.text, around: query), line: nil, start: nil))
        }
        return meetings + files + dictations
    }

    private func hits(_ query: String, _ source: SearchHit.Source, _ id: UUID, _ title: String, _ createdAt: Date,
                      summary: String, _ limit: Int, _ replies: [Reply]) -> [SearchHit] {
        func hit(_ reply: Reply?, _ text: String) -> SearchHit {
            SearchHit(source: source, recordID: id, title: title, appBundleID: nil, createdAt: createdAt,
                      speaker: reply?.name ?? reply?.speaker, text: TextSearch.excerpt(text, around: query), line: reply?.line, start: reply?.start)
        }
        // A speaker's own name finds what they said; the default labels would match every line.
        let found = replies.filter { reply in
            TextSearch.range(of: query, in: reply.text) != nil
                || reply.name.map { TextSearch.range(of: query, in: $0) != nil } ?? false
        }
        var result = found.prefix(limit).map { hit($0, $0.text) }
        if result.isEmpty {
            if TextSearch.range(of: query, in: summary) != nil { result = [hit(nil, summary)] }
            else if TextSearch.range(of: query, in: title) != nil { result = [hit(nil, replies.first?.text ?? "")] }
        } else {
            result[result.count - 1].more = found.count - result.count
        }
        return result
    }
}
