import Foundation
import Observation
import WhispCore
import WhispLLM
import WhispPlatform

/// Whether the cloud provider answers. A stored key proves nothing: it can be revoked or run dry, so
/// Home and Settings show the result of the last real request.
@MainActor
@Observable
final class EnhancementHealth {
    static let shared = EnhancementHealth()
    private(set) var failure: String?

    func succeeded() { failure = nil }
    func failed(_ reason: String) { failure = reason }
}

/// The one path from recognized text to final text, shared by dictation, files and Command Mode.
struct TextPipeline: Sendable {
    let dictionary: DictionaryStore

    /// Keep each request well within any model's output limit: a cleaned text is as long as its source.
    private static let chunkLimit = 6_000

    /// The user's dictionary only.
    func correct(_ text: String) async -> String {
        DictionaryProcessor.apply((try? await dictionary.enabledReplacements()) ?? [], to: text)
    }

    /// Text for the app with `bundleID`. The user is waiting at the cursor, so the cloud gets one short try.
    func dictation(_ text: String, targetBundleID: String?) async -> String {
        let corrected = await correct(text)
        guard let job = Job.current(targetBundleID: targetBundleID) else { return corrected }
        guard let cloud = job.cloud else { return LocalTextCleaner.clean(corrected) }
        do {
            let result = try await URLSessionLLMEnhancer(apiKey: cloud.key, timeout: 15)
                .enhance(corrected, prompt: cloud.prompt, provider: cloud.provider)
            await EnhancementHealth.shared.succeeded()
            return result
        } catch {
            let reason = Self.reason(error, provider: cloud.provider.displayName)
            Log.asr.error("cloud formatting failed: \(String(describing: error), privacy: .public)")
            await EnhancementHealth.shared.failed(reason)
            await Feedback.shared.announce(L10n.text("\(reason). Inserted without formatting."))
            return LocalTextCleaner.clean(corrected)
        }
    }

    /// Text of a whole file, piece by piece. A piece the cloud can't process keeps its own words.
    func file(_ text: String) async -> String {
        let corrected = await correct(text)
        guard let job = Job.current(targetBundleID: nil) else { return corrected }
        guard var cloud = job.cloud else { return LocalTextCleaner.clean(corrected) }
        if job.style == .auto { cloud.prompt = EnhancementStyle.cleanUp.prompt ?? cloud.prompt }
        let enhancer = URLSessionLLMEnhancer(apiKey: cloud.key)
        var pieces: [String] = []
        var failure: String?
        for chunk in TextChunker.chunks(of: corrected, limit: Self.chunkLimit) {
            if Task.isCancelled { return corrected }
            if failure == nil {
                do {
                    pieces.append(try await enhancer.enhanceWithRetry(chunk, prompt: cloud.prompt, provider: cloud.provider, attempts: 3))
                    continue
                } catch {
                    Log.asr.error("cloud formatting of a file failed: \(String(describing: error), privacy: .public)")
                    failure = Self.reason(error, provider: cloud.provider.displayName)
                }
            }
            pieces.append(LocalTextCleaner.clean(chunk))
        }
        if let failure {
            await EnhancementHealth.shared.failed(failure)
            await Feedback.shared.toast(L10n.text("\(failure). Part of the transcript was only cleaned up on this Mac."), .warning)
        } else {
            await EnhancementHealth.shared.succeeded()
        }
        return pieces.joined(separator: " ")
    }

    /// Command Mode: applies a spoken instruction to the selected text. Nil when it can't; says why.
    func edit(_ selection: String, instruction: String) async -> String? {
        guard let cloud = Cloud.configured(prompt: """
            You are a precise text editor. Apply the user's instruction to the text below and output ONLY \
            the resulting text — no quotes, no commentary. Instruction: \(instruction)
            """) else {
            await Feedback.shared.announce(L10n.text("Command Mode needs a cloud key: Settings → AI."))
            return nil
        }
        do {
            let result = try await URLSessionLLMEnhancer(apiKey: cloud.key, timeout: 30)
                .enhance(selection, prompt: cloud.prompt, provider: cloud.provider)
            await EnhancementHealth.shared.succeeded()
            return result
        } catch {
            let reason = Self.reason(error, provider: cloud.provider.displayName)
            Log.asr.error("command failed: \(String(describing: error), privacy: .public)")
            await EnhancementHealth.shared.failed(reason)
            await Feedback.shared.announce(L10n.text("\(reason). The selected text wasn't changed."))
            return nil
        }
    }

    /// A provider failure in words, without a final period so it can start a longer sentence.
    static func reason(_ error: Error, provider: String) -> String {
        switch error {
        case LLMError.badResponse(401), LLMError.badResponse(403): L10n.text("\(provider) rejected the API key")
        case LLMError.badResponse(404):  L10n.text("\(provider) doesn't offer the chosen model")
        case LLMError.badResponse(429):  L10n.text("\(provider) rate limit reached")
        case LLMError.badResponse(let code): L10n.text("\(provider) answered with an error (HTTP \(code))")
        case LLMError.emptyResponse:     L10n.text("\(provider) returned an empty answer")
        case LLMError.truncated:         L10n.text("\(provider) cut the answer short")
        case URLError.notConnectedToInternet, URLError.networkConnectionLost: L10n.text("No internet connection")
        case URLError.timedOut:          L10n.text("\(provider) didn't answer in time")
        default:                         L10n.text("Couldn't reach \(provider)")
        }
    }

    /// Whether a cloud model may be used right now: a key is stored and the user didn't choose Local.
    static var cloudAvailable: Bool { Cloud.configured(prompt: " ") != nil }

    // MARK: - What the settings ask for

    private struct Cloud {
        let key: String
        let provider: LLMProvider
        var prompt: String

        /// Nil when no key is set or the user chose Local.
        static func configured(prompt: String) -> Cloud? {
            let defaults = UserDefaults.standard
            let provider = EnhancementProvider(rawValue: defaults.string(forKey: "enhancementProvider") ?? "") ?? .openAI
            guard !prompt.isEmpty, !defaults.bool(forKey: "forceLocalEnhancement"),
                  let key = (try? KeychainSecretStore().get(provider.secretKey)) ?? nil, !key.isEmpty else { return nil }
            return Cloud(key: key, provider: provider.llmProvider(model: defaults.string(forKey: "enhancementModel") ?? ""),
                         prompt: prompt)
        }
    }

    private struct Job {
        /// As chosen by the user; `.auto` is resolved into the prompt.
        let style: EnhancementStyle
        let cloud: Cloud?

        /// Nil when formatting is off. A specific mode wins outright; "Auto" follows the target app:
        /// its Power Mode rule first, then its category.
        static func current(targetBundleID: String?) -> Job? {
            let defaults = UserDefaults.standard
            let chosen = EnhancementStyle(rawValue: defaults.string(forKey: "enhancementStyle") ?? "") ?? .auto
            var resolved = chosen
            if chosen == .auto {
                let rules = AppEnhancementRule.decode(defaults.string(forKey: "enhancementAppRules") ?? "[]")
                resolved = rules.first { $0.bundleID == targetBundleID }.flatMap { EnhancementStyle(rawValue: $0.style) } ?? .auto
                if resolved == .auto { resolved = .autoStyle(forBundleID: targetBundleID) }
            }
            guard resolved != .raw else { return nil }
            let prompt = resolved == .custom ? defaults.string(forKey: "enhancementPrompt") ?? "" : resolved.prompt ?? ""
            return Job(style: chosen, cloud: Cloud.configured(prompt: prompt))
        }
    }
}
