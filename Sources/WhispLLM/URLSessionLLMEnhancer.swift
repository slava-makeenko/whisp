import Foundation

public enum LLMError: Error, Sendable, Equatable {
    case badResponse(Int)
    case emptyResponse
    /// The model hit its output limit: the text is cut off and must not replace the original.
    case truncated
}

/// Default OpenAI-compatible enhancer (the LLMkit fork swaps in later — P1).
/// The API key is injected at construction by the composition (read from the Keychain),
/// never persisted in settings backups or logged.
public struct URLSessionLLMEnhancer: LLMEnhancer {
    private let apiKey: String
    private let session: URLSession
    private let timeout: TimeInterval

    /// `timeout` is how long the server may stay silent. Dictation passes a short one: the user is
    /// waiting for the text at the cursor.
    public init(apiKey: String, timeout: TimeInterval = 60, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.timeout = timeout
        self.session = session
    }

    public func enhance(_ text: String, prompt: String, provider: LLMProvider) async throws -> String {
        var request = Self.makeRequest(text: text, prompt: prompt, provider: provider, apiKey: apiKey)
        request.timeoutInterval = timeout
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LLMError.badResponse(-1) }
        guard (200..<300).contains(http.statusCode) else { throw LLMError.badResponse(http.statusCode) }
        return try Self.parse(data)
    }

    static func makeRequest(text: String, prompt: String, provider: LLMProvider, apiKey: String) -> URLRequest {
        var request = URLRequest(url: provider.baseURL.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": provider.model,
            "messages": [
                ["role": "system", "content": prompt],
                ["role": "user", "content": text],
            ],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// `enhance`, waiting out rate limits and server hiccups: long texts take many requests in a row,
    /// which trips per-minute limits. `onRetry` gets the delay before each new attempt.
    public func enhanceWithRetry(_ text: String, prompt: String, provider: LLMProvider, attempts: Int = 5,
                                 onRetry: (@Sendable (_ seconds: Int) async -> Void)? = nil) async throws -> String {
        var attempt = 0
        while true {
            do {
                return try await enhance(text, prompt: prompt, provider: provider)
            } catch LLMError.badResponse(let code) where (code == 429 || code >= 500) && attempt < attempts {
                attempt += 1
                let delay = min(90, 20 * attempt)   // rate-limit windows are per-minute
                await onRetry?(delay)
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    static func parse(_ data: Data) throws -> String {
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message
                let finish_reason: String?
            }
            let choices: [Choice]
        }
        guard let choice = try JSONDecoder().decode(Response.self, from: data).choices.first else {
            throw LLMError.emptyResponse
        }
        if choice.finish_reason == "length" { throw LLMError.truncated }
        // Reasoning models may put their thinking in front of the answer.
        let content = (choice.message.content ?? "")
            .replacingOccurrences(of: #"(?s)^\s*<think>.*?</think>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { throw LLMError.emptyResponse }
        return content
    }
}
