import Testing
import Foundation
@testable import WhispLLM

@Suite struct LLMTests {
    private let provider = LLMProvider(
        id: "openai", displayName: "OpenAI",
        baseURL: URL(string: "https://api.openai.com/v1")!, model: "gpt-4o-mini")

    @Test func buildsOpenAICompatibleRequest() throws {
        let request = URLSessionLLMEnhancer.makeRequest(
            text: "hello", prompt: "Fix grammar.", provider: provider, apiKey: "secret-key")

        #expect(request.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-key")

        let body = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? [String: Any]
        #expect(body?["model"] as? String == "gpt-4o-mini")
        let messages = body?["messages"] as? [[String: String]]
        #expect(messages?.first?["role"] == "system")
        #expect(messages?.last?["content"] == "hello")
    }

    @Test func parsesChatCompletion() throws {
        let json = #"{"choices":[{"message":{"content":"Hello."}}]}"#.data(using: .utf8)!
        #expect(try URLSessionLLMEnhancer.parse(json) == "Hello.")
    }

    /// A cut-off or empty answer must never replace what the user said.
    @Test func rejectsTruncatedAndEmptyAnswers() {
        #expect(throws: LLMError.truncated) {
            try URLSessionLLMEnhancer.parse(Data(#"{"choices":[{"message":{"content":"Half of"},"finish_reason":"length"}]}"#.utf8))
        }
        for body in [#"{"choices":[]}"#, #"{"choices":[{"message":{"content":" "}}]}"#, #"{"choices":[{"message":{"content":null}}]}"#] {
            #expect(throws: LLMError.emptyResponse) { try URLSessionLLMEnhancer.parse(Data(body.utf8)) }
        }
    }

    @Test func dropsLeadingReasoning() throws {
        let json = #"{"choices":[{"message":{"content":"<think>\nHmm.\n</think>\n\nHello."},"finish_reason":"stop"}]}"#
        #expect(try URLSessionLLMEnhancer.parse(Data(json.utf8)) == "Hello.")
    }

    @Test func chunkerKeepsEveryWordWithinTheLimit() {
        let sentence = "Мы обсудили сроки и договорились о следующей встрече. "
        let texts = [String(repeating: sentence, count: 400),                       // one long line
                     String(repeating: "слово ", count: 4000),                      // no punctuation at all
                     (0..<500).map { "Я: реплика номер \($0)" }.joined(separator: "\n")]
        for text in texts {
            let chunks = TextChunker.chunks(of: text, limit: 2000)
            #expect(chunks.count > 1)
            #expect(chunks.allSatisfy { $0.count <= 2000 })
            #expect(chunks.joined(separator: " ").split(whereSeparator: \.isWhitespace) == text.split(whereSeparator: \.isWhitespace))
        }
        #expect(TextChunker.chunks(of: "short\ntext", limit: 2000) == ["short\ntext"])
    }

    @Test func localCleanerStripsFillersAndTidies() {
        let cleaned = LocalTextCleaner.clean("um, this is uh a test эм да")
        #expect(cleaned.first == "T")           // capitalized
        #expect(!cleaned.contains(" uh "))      // English filler gone
        #expect(!cleaned.contains("эм"))        // Russian filler gone
        #expect(cleaned.contains("test"))       // real words kept
        #expect(!cleaned.contains("  "))        // no double spaces
    }
}
