import Foundation
import SwiftData
import Testing
@testable import WhispCore

@Suite struct ArchiveSearchTests {
    private func archive(_ fill: (ModelContext) throws -> Void) throws -> ArchiveSearch {
        let container = try ModelContainer(for: Conference.self, FileTranscription.self, Transcription.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        try fill(context)
        try context.save()
        return ArchiveSearch(modelContainer: container)
    }

    private func meeting(_ title: String, _ text: String, starts: [Double] = [], at time: Double = 0) -> Conference {
        let meeting = Conference(title: title, audioFileName: "a.m4a", createdAt: Date(timeIntervalSince1970: time))
        meeting.setTranscript(text, starts: starts)
        return meeting
    }

    @Test func findsWordsEverywhereAndKnowsWhereTheyAre() async throws {
        let search = try archive { context in
            context.insert(meeting("Zoom", "Я: привет\nСобеседник: релиз в пятницу", starts: [0, 12.5]))
            let file = FileTranscription(title: "Интервью", transcript: "", originalName: "a.wav", storedFileName: "")
            try file.replaceTurns([.init(speakerID: "s1", start: 0, end: 1, text: "нет"), .init(speakerID: "s1", start: 3, end: 4, text: "Релиз готов")])
            context.insert(file)
            context.insert(Transcription(text: "Напиши про РЕЛИЗ", appBundleID: "ru.app"))
            context.insert(Transcription(text: "другое"))
        }
        let hits = try await search.hits(for: " релиз ")
        #expect(hits.map(\.source) == [.meeting, .file, .dictation])
        #expect(hits.map(\.line) == [1, 1, nil])
        #expect(hits.map(\.start) == [12.5, 3, nil])
        #expect(hits[0].speaker == "Собеседник")
        #expect(hits[2].appBundleID == "ru.app")
        #expect(try await search.hits(for: "елиз").count == 3)
        #expect(try await search.hits(for: "  ").isEmpty)
        #expect(try await search.hits(for: "ничего такого").isEmpty)
    }

    @Test func namesFindRepliesButDefaultLabelsDont() async throws {
        let search = try archive { context in
            let named = meeting("", "Я: раз\nСобеседник 1: два\nСобеседник 1: три")
            named.speakerNames = SpeakerNames.encode(["Собеседник 1": "Аня"])
            context.insert(named)
        }
        let hits = try await search.hits(for: "аня")
        #expect(hits.map(\.text) == ["два", "три"])
        #expect(hits.map(\.speaker) == ["Аня", "Аня"])
        #expect(try await search.hits(for: "собеседник").isEmpty)
    }

    @Test func titlesAndSummariesLeadToTheRecord() async throws {
        let search = try archive { context in
            let first = meeting("Планёрка", "Я: раз")
            first.summary = "Решили купить сервер"
            context.insert(first)
        }
        let byTitle = try await search.hits(for: "планерка")   // е finds ё
        #expect(byTitle.map(\.text) == ["раз"])
        #expect(byTitle.first?.line == nil)
        #expect(try await search.hits(for: "сервер").first?.text == "Решили купить сервер")
    }

    @Test func newestFirstAndLongListsAreCut() async throws {
        let search = try archive { context in
            for day in 0..<5 { context.insert(meeting("\(day)", (0..<6).map { "Я: слово \($0)" }.joined(separator: "\n"), at: Double(day))) }
        }
        let hits = try await search.hits(for: "слово", perRecord: 2, perSource: 4)
        #expect(hits.map(\.title) == ["4", "4", "3", "3"])
        #expect(hits.map(\.more) == [0, 4, 0, 4])
    }

    @Test func excerptsShowTheWordsAroundTheMatch() {
        let text = String(repeating: "начало ", count: 40) + "иголка " + String(repeating: "конец ", count: 40)
        let excerpt = TextSearch.excerpt(text, around: "иголка")
        #expect(excerpt.hasPrefix("…начало"))
        #expect(excerpt.contains("иголка конец"))
        #expect(excerpt.hasSuffix("…"))
        #expect(excerpt.count <= 182)
        #expect(TextSearch.excerpt("иголка", around: "иголка") == "иголка")
        #expect(TextSearch.excerpt(String(repeating: "а", count: 100) + "иголка", around: "иголка") == "…иголка")
    }
}
