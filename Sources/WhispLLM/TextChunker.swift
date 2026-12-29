import Foundation

/// Splits a long transcript into pieces a model can handle, at line breaks first and at sentence ends
/// inside long lines (a file transcript is a single line).
public enum TextChunker {
    public static func chunks(of text: String, limit: Int) -> [String] {
        var result: [String] = []
        var current = ""
        func add(_ piece: String, separator: String) {
            if !current.isEmpty, current.count + separator.count + piece.count > limit {
                result.append(current)
                current = ""
            }
            current += current.isEmpty ? piece : separator + piece
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.count <= limit { add(line, separator: "\n"); continue }
            for (index, sentence) in sentences(in: line, limit: limit).enumerated() {
                add(sentence, separator: index == 0 ? "\n" : " ")
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func sentences(in line: String, limit: Int) -> [String] {
        var result: [String] = []
        line.enumerateSubstrings(in: line.startIndex..., options: .bySentences) { sentence, _, _, _ in
            guard let sentence = sentence?.trimmingCharacters(in: .whitespaces), !sentence.isEmpty else { return }
            guard sentence.count > limit else { result.append(sentence); return }
            // Speech without punctuation: fall back to words.
            var part = ""
            for word in sentence.split(separator: " ") {
                if !part.isEmpty, part.count + word.count + 1 > limit { result.append(part); part = "" }
                part += (part.isEmpty ? "" : " ") + word
            }
            if !part.isEmpty { result.append(part) }
        }
        return result
    }
}
