import AVFoundation
import Foundation
import SwiftData
import Testing
import WhispAudio
import WhispASR
@testable import WhispCore

@Suite struct ConferenceTranscriberTests {
    /// Names the voice by its pitch: the test recordings use one tone per person.
    private struct ToneTranscriber: TranscriptionService {
        let id = TranscriptionBackendID.whisper
        var failing: Set<String> = []
        func availability(for options: TranscriptionOptions) async -> BackendAvailability { .ready }
        func prepare(_ options: TranscriptionOptions) async throws {}
        func stream(_ audio: AudioStream, options: TranscriptionOptions)
            -> AsyncThrowingStream<TranscriptionEvent, Error> {
            AsyncThrowingStream { continuation in
                Task {
                    var samples: [Float] = []
                    for try await chunk in audio { samples += chunk.samples }
                    var crossings = 0, voiced = 0, wasNegative = false
                    for sample in samples where abs(sample) > 0.001 {   // sign changes between audible samples
                        voiced += 1
                        if (sample < 0) != wasNegative { crossings += 1; wasNegative.toggle() }
                    }
                    let hz = Double(crossings) / 2 / (Double(max(voiced, 1)) / 16_000)
                    let name = hz < 300 ? "low" : hz < 700 ? "middle" : "high"
                    if failing.contains(name) { continuation.finish(throwing: TranscriptionError.modelMissing); return }
                    continuation.yield(.final(TranscriptionResult(text: name, segments: [], backend: id)))
                    continuation.finish()
                }
            }
        }
        func transcribeFile(_ url: URL, options: TranscriptionOptions) async throws -> TranscriptionResult {
            throw TranscriptionError.modelMissing
        }
    }

    /// 20 s: the user (200 Hz) speaks 0–8 s; the other side has 500 Hz at 9–13 s and 1 kHz at 14–19 s.
    private func meeting(systemSilent: Bool = false, micSilent: Bool = false) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID()).m4a")
        let writer = try ConferenceRecordingWriter(url: url, sampleRate: 48_000, channels: 2)
        func tone(_ hz: Double, _ span: Range<Double>, _ i: Int) -> Float {
            let t = Double(i) / 48_000
            return span.contains(t) ? Float(sin(2 * .pi * hz * t)) * 0.2 : 0
        }
        let frames = 48_000 * 20
        let mic = (0..<frames).map { micSilent ? 0 : tone(200, 0..<8, $0) }
        let system = (0..<frames).map { systemSilent ? 0 : tone(500, 9..<13, $0) + tone(1000, 14..<19, $0) }
        writer.append([mic, system], frames: frames)
        writer.finish()
        return url
    }

    private func run(_ url: URL, _ mode: ConferenceMode, failing: Set<String> = [],
                     diarize: @escaping ConferenceTranscriber.Diarize = { _ in [] })
        async throws -> (result: ConferenceTranscriber.Result, progress: [Double]) {
        actor Log { var values: [Double] = []; func add(_ v: Double) { values.append(v) } }
        let log = Log()
        let transcriber = ConferenceTranscriber(router: TranscriptionRouter(backends: [ToneTranscriber(failing: failing)]),
                                                options: .init(), diarize: diarize,
                                                correct: { $0.replacingOccurrences(of: "low", with: "Low") })
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await transcriber.transcribe(url, mode: mode) { await log.add($0.progress) }
        return (result, await log.values)
    }

    @Test func duoLabelsBothSidesAndReportsProgress() async throws {
        let (result, progress) = try await run(meeting(), .duo)
        #expect(result.text.contains("Я: Low"))
        #expect(result.text.contains("Собеседник: "))
        #expect(!result.text.contains("Я: high"))
        #expect(progress == progress.sorted())
        #expect(progress.last == 1)
    }

    @Test func monoHasNoLabels() async throws {
        let (result, _) = try await run(meeting(systemSilent: true), .mono)
        #expect(result.text == "Low")
    }

    @Test func speakersAreNumberedByFirstAppearance() async throws {
        let (result, progress) = try await run(meeting(), .speakers) { _ in
            [.init(speakerId: "b", start: 9, end: 13), .init(speakerId: "a", start: 14, end: 19)]
        }
        #expect(result.text == "Я: Low\nСобеседник 1: middle\nСобеседник 2: high")
        #expect(!result.speakersNotSeparated)
        #expect(progress.last == 1)
    }

    /// The diarizer skips short replies and trims long ones; their words must still be there.
    @Test func speechTheDiarizerMissedIsKept() async throws {
        let (result, _) = try await run(meeting(), .speakers) { _ in [.init(speakerId: "b", start: 9.4, end: 11)] }
        // 14–19 s was missed completely; it's close enough to 9–13 s to continue the same turn.
        #expect(result.text.hasPrefix("Я: Low\nСобеседник 1: "))
        let (second, _) = try await run(meeting(), .speakers) { _ in [.init(speakerId: "a", start: 14.5, end: 18)] }
        #expect(second.text.hasPrefix("Я: Low\nСобеседник 1: "))
        #expect(!second.speakersNotSeparated)
    }

    /// Diarization models that can't be downloaded must not cost the other side's words.
    @Test func failedDiarizationStillTranscribesTheOtherSide() async throws {
        let (result, _) = try await run(meeting(), .speakers) { _ in throw URLError(.notConnectedToInternet) }
        #expect(result.speakersNotSeparated)
        #expect(result.text.contains("Собеседник: "))
    }

    /// Without times from the engine a line begins where its sound does, not where the window does.
    @Test func linesKnowWhenTheyBegin() async throws {
        let (result, _) = try await run(meeting(), .speakers) { _ in
            [.init(speakerId: "b", start: 9, end: 13), .init(speakerId: "a", start: 14, end: 19)]
        }
        #expect(result.starts.count == 3)
        #expect(zip(result.starts, [0, 9, 14]).allSatisfy { abs($0 - $1) < 0.2 })
    }

    @Test func repliesAreInterleavedAsTheyWereSaid() {
        func phrase(_ start: Double, _ end: Double, _ label: String?, _ text: String) -> ConferenceTranscriber.Phrase {
            .init(start: start, end: end, label: label, text: text)
        }
        let talk = ConferenceTranscriber.dialogue([
            phrase(0, 4, "Я", "Раз."), phrase(4.5, 7, "Я", "Два."), phrase(11, 13, "Я", "Три."),
            phrase(5, 5.5, "Собеседник", "Угу."), phrase(13.5, 15, "Собеседник", "Да."), phrase(20, 21, "Собеседник", "И ещё."),
        ])
        #expect(talk.text == "Я: Раз. Два.\nСобеседник: Угу.\nЯ: Три.\nСобеседник: Да.\nСобеседник: И ещё.")
        #expect(talk.starts == [0, 5, 11, 13.5, 20])
        // A monologue is still cut into lines short enough to find a moment in.
        let monologue = ConferenceTranscriber.dialogue((0..<10).map { phrase(Double($0) * 5, Double($0) * 5 + 4.8, nil, "\($0)") })
        #expect(monologue.text == "0 1 2 3\n4 5 6 7\n8 9")
        #expect(monologue.starts == [0, 20, 40])
    }

    @Test func undecodableFragmentsAreCounted() async throws {
        let (result, _) = try await run(meeting(), .speakers, failing: ["middle"]) { _ in
            [.init(speakerId: "b", start: 9, end: 13), .init(speakerId: "a", start: 14, end: 19)]
        }
        #expect(result.skippedFragments == 1)
        #expect(result.text == "Я: Low\nСобеседник 1: high")
    }

    @Test func totalFailureAndSilenceAreDifferentThings() async throws {
        await #expect(throws: ConferenceTranscriptionError.recognitionFailed) {
            _ = try await run(meeting(systemSilent: true), .duo, failing: ["low"])
        }
        #expect(try await run(meeting(systemSilent: true, micSilent: true), .duo).result.text.isEmpty)
        let broken = FileManager.default.temporaryDirectory.appendingPathComponent("broken-\(UUID()).m4a")
        try Data(repeating: 1, count: 5_000).write(to: broken)
        await #expect(throws: ConferenceTranscriptionError.unreadableRecording) { _ = try await run(broken, .duo) }
    }

    @Test func meetingsSavedBeforeStatusesOpenAsFinished() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("legacy.store")
        do {
            let context = ModelContext(try ModelContainer(for: LegacyMeetings.Conference.self,
                                                          configurations: ModelConfiguration(url: url)))
            let old = LegacyMeetings.Conference()
            old.title = "Zoom"; old.transcript = "Я: привет"; old.speakerNames = "{}"; old.durationMs = 5
            context.insert(old)
            try context.save()
        }
        let context = ModelContext(try ModelContainer(for: Conference.self, configurations: ModelConfiguration(url: url)))
        let meeting = try #require(context.fetch(FetchDescriptor<Conference>()).first)
        #expect(meeting.transcript == "Я: привет")
        #expect(meeting.title == "Zoom")
        #expect(meeting.durationMs == 5)
        #expect(meeting.status == .finished)
        #expect(meeting.lines == [.init(speaker: "Я", text: "привет", start: nil)])
        meeting.setTranscript("Я: привет", starts: [1.5])
        try context.save()
        #expect(meeting.lines.first?.start == 1.5)
        // Times that don't fit the text are never shown.
        meeting.setTranscript("Я: раз\nдва", starts: [1])
        #expect(meeting.lines.map(\.start) == [nil, nil])
    }
}

/// Frozen schema from before meeting statuses.
private enum LegacyMeetings {
    @Model final class Conference {
        var id: UUID = UUID()
        var createdAt: Date = Date.now
        var title: String = ""
        var transcript: String = ""
        var audioFileName: String = ""
        var echoCleanedAudioFileName: String = ""
        var durationMs: Int = 0
        var sourceAppBundleID: String?
        var wordCount: Int = 0
        var summary: String = ""
        var speakerNames: String = ""
        init() {}
    }
}
