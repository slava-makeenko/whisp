import Foundation
import Testing
import WhispAudio
@testable import WhispASR

@Suite struct TinyASRBackendTests {

    /// Answers "backup" and remembers whether it was loaded.
    private actor Backup: TranscriptionService {
        nonisolated let id = TranscriptionBackendID.fluidAudioParakeet
        private(set) var prepared = false
        func availability(for options: TranscriptionOptions) async -> BackendAvailability { .ready }
        func prepare(_ options: TranscriptionOptions) async throws { prepared = true }
        nonisolated func stream(_ audio: AudioStream, options: TranscriptionOptions) -> AsyncThrowingStream<TranscriptionEvent, Error> {
            AsyncThrowingStream { $0.yield(.final(.init(text: "backup", segments: [], backend: id))); $0.finish() }
        }
        func transcribeFile(_ url: URL, options: TranscriptionOptions) async throws -> TranscriptionResult {
            .init(text: "backup file", segments: [], backend: id)
        }
    }

    private func options(_ languages: String...) -> TranscriptionOptions {
        TranscriptionOptions(languages: languages.map(Locale.init(identifier:)))
    }

    private func result(of engine: TinyASRBackend, _ samples: [Float], _ options: TranscriptionOptions) async throws -> TranscriptionResult? {
        let (audio, input) = AudioStream.makeStream()
        input.yield(AudioChunk(samples: samples, sampleRate: 16_000))
        input.finish()
        for try await case .final(let result) in engine.stream(audio, options: options) { return result }
        return nil
    }

    @Test(arguments: [(["ru-RU"], true), (["de-DE"], false), (["de-DE", "en-US"], true), ([], true)])
    func servesOnlyItsLanguages(languages: [String], ready: Bool) async {
        let engine = TinyASRBackend(backup: Backup(), backupIsDownloaded: { false })
        let options = TranscriptionOptions(languages: languages.map(Locale.init(identifier:)))
        #expect(await engine.availability(for: options) == (ready ? .ready : .missingModel))
    }

    /// Parakeet is a large download: Russian and English alone must not start it.
    @Test func loadsTheBackupOnlyWhenItIsNeededOrAlreadyThere() async throws {
        for (languages, downloaded, expected) in [(options("ru-RU", "en-US"), false, false), (options("ru-RU"), true, true),
                                                  (options("ru-RU", "de-DE"), false, true), (options(), false, true)] {
            let backup = Backup()
            try await TinyASRBackend(backup: backup, backupIsDownloaded: { downloaded }).prepare(languages)
            #expect(await backup.prepared == expected)
        }
    }

    @Test func asksTheBackupWhenItHearsNothing() async throws {
        let silence = [Float](repeating: 0, count: 16_000)
        let withBackup = TinyASRBackend(backup: Backup(), backupIsDownloaded: { true })
        let answer = try #require(try await result(of: withBackup, silence, options("ru-RU")))
        #expect(answer.text == "backup" && answer.backend == .fluidAudioParakeet)

        let alone = TinyASRBackend(backup: Backup(), backupIsDownloaded: { false })
        let nothing = try #require(try await result(of: alone, silence, options("ru-RU", "en-US")))
        #expect(nothing.text.isEmpty && nothing.backend == .tinyASR)
    }

    @Test func clockTimesNeedASecondOpinion() {
        #expect(TinyASRBackend.isDoubtful("Встреча в 2:30."))
        #expect(TinyASRBackend.isDoubtful(""))
        #expect(!TinyASRBackend.isDoubtful("Встреча в половине шестого, счёт 240 тысяч."))
    }
}
