import Foundation

/// Speaker labels in a meeting transcript ("Я: …" / "Собеседник 1: …") and the names the user gave them
/// (JSON map label→name on `Conference.speakerNames`).
public enum SpeakerNames {
    /// A "Speaker: text" line — any speaker label ("Я", "Собеседник 1", …), not a fixed set. The one
    /// parser shared by the transcript view, search and the file export, so all label lines identically.
    public static func speakerLine(_ line: some StringProtocol) -> (speaker: String, text: String)? {
        guard let range = line.range(of: ": "), range.lowerBound != line.startIndex else { return nil }
        let speaker = String(line[line.startIndex..<range.lowerBound])
        // Guard against false positives (a colon deep in a sentence): labels are short.
        guard speaker.count <= 20, !speaker.contains(".") else { return nil }
        return (speaker, String(line[range.upperBound...]))
    }

    /// Distinct "Speaker:" labels in order of first appearance ("Я", "Собеседник 1", …).
    public static func labels(in transcript: String) -> [String] {
        var seen = Set<String>(), ordered: [String] = []
        for line in transcript.split(separator: "\n") {
            guard let label = speakerLine(line)?.speaker else { continue }
            if seen.insert(label).inserted { ordered.append(label) }
        }
        return ordered
    }

    public static func decode(_ json: String) -> [String: String] {
        guard let data = json.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }

    public static func encode(_ map: [String: String]) -> String {
        guard let data = try? JSONEncoder().encode(map) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
