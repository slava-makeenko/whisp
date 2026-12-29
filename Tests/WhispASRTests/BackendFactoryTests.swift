import Testing
import Foundation
@testable import WhispASR

@Suite struct BackendFactoryTests {

    /// tinyasr leads for the languages it knows; Parakeet takes the others.
    /// Only `availability()` is exercised — no model downloads.
    @Test(arguments: [("en_US", TranscriptionBackendID.tinyASR), ("ru_RU", .tinyASR), ("de_DE", .fluidAudioParakeet)])
    func defaultRouterChoosesByLanguage(language: String, expected: TranscriptionBackendID) async throws {
        let router = TranscriptionBackends.makeRouter()
        let chosen = try await router.select(for: TranscriptionOptions(languages: [Locale(identifier: language)]))
        #expect(chosen.id == expected)
    }

    /// A user override is honoured when that backend is ready.
    @Test func userOverrideSelectsWhisper() async throws {
        let router = TranscriptionBackends.makeRouter(policy: .init(userOverride: .whisper))
        let chosen = try await router.select(for: TranscriptionOptions(languages: [Locale(identifier: "en_US")]))
        #expect(chosen.id == .whisper)
    }
}
