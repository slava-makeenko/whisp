/// Cuts recognized text into phrases — at the end of a sentence or at a pause — with the time of each,
/// from the time of every token.
enum Phrases {
    typealias Token = (text: String, start: Double, end: Double)
    static let pause = 0.8   // seconds between words

    /// Empty when the tokens don't spell the text word for word: no times are better than wrong ones.
    static func split(_ text: String, tokens: [Token]) -> [TranscriptionSegment] {
        let words = text.split(whereSeparator: \.isWhitespace)
        var spans: [(start: Double, end: Double)] = []
        for token in tokens where !token.text.isEmpty {
            // SentencePiece marks the beginning of a word with "▁".
            if spans.isEmpty || token.text.hasPrefix("▁") || token.text.hasPrefix(" ") {
                spans.append((token.start, token.end))
            } else {
                spans[spans.count - 1].end = max(spans[spans.count - 1].end, token.end)
            }
        }
        guard !words.isEmpty, spans.count == words.count else { return [] }

        var phrases: [TranscriptionSegment] = []
        var first = 0
        for i in words.indices {
            let sentenceEnds = words[i].last.map { ".?!…".contains($0) } ?? false
            guard i == words.count - 1 || sentenceEnds || spans[i + 1].start - spans[i].end > pause else { continue }
            phrases.append(TranscriptionSegment(text: words[first...i].joined(separator: " "),
                                                start: spans[first].start, end: spans[i].end))
            first = i + 1
        }
        return phrases
    }
}
