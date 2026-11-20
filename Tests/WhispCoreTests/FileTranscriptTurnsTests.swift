import Foundation
import SwiftData
import Testing
@testable import WhispCore

@Suite(.serialized) struct FileTranscriptTurnsTests {
    @Test func dialogueExportUsesNamesAndAbsoluteTimes() throws {
        let file = FileTranscription()
        try file.replaceTurns([
            .init(speakerID: "a", start: 0, end: 1, text: "Привет"),
            .init(speakerID: "b", start: 3661.5, end: 3663, text: "Hello"),
            .init(speakerID: "a", start: 3664, end: 3665, text: "Да")
        ])
        try file.renameSpeaker("a", to: "Анна")
        #expect(try file.dialogueText() == "[00:00:00] Анна: Привет\n\n[01:01:01] Спикер 2: Hello\n\n[01:01:04] Анна: Да")
        #expect(file.transcript == "Привет\nHello\nДа")
        #expect(FileTranscription.timestamp(.infinity) == "--:--")
        let legacy = FileTranscription(title: "", transcript: "Plain", originalName: "", storedFileName: "")
        #expect(try legacy.dialogueText() == "Plain")
    }

    @Test func legacyAndReplacement() throws {
        let file = FileTranscription(title: "Old", transcript: "old text", originalName: "a.wav", storedFileName: "a.wav")
        #expect(try file.transcriptTurns().isEmpty)
        #expect(try file.speakerNames().isEmpty)
        #expect(file.transcript == "old text")
        file.summary = "outdated"
        let first = FileTranscriptTurn(speakerID: "a", start: 0, end: 2, text: "Hello there")
        let second = FileTranscriptTurn(speakerID: "b", start: 1, end: 3, text: "Hi")
        try file.replaceTurns([second, first])
        try file.renameSpeaker("a", to: " Alice ")
        #expect(try file.transcriptTurns() == [first, second])
        #expect(try file.speakerNames() == ["a": "Alice"])
        #expect(file.transcript == "Hello there\nHi")
        #expect(file.wordCount == 3)
        #expect(file.summary.isEmpty)
        #expect(throws: (any Error).self) {
            try file.replaceTurns([.init(speakerID: "a", start: -1, end: 2, text: "bad")])
        }
        #expect(file.transcript == "Hello there\nHi")
        try file.renameSpeaker("a", to: " ")
        #expect(try file.speakerNames().isEmpty)
    }

    @Test func migratesLegacyStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("legacy.store")
        do {
            let container = try ModelContainer(for: LegacyFiles.FileTranscription.self,
                                               configurations: ModelConfiguration(url: url))
            let context = ModelContext(container)
            let old = LegacyFiles.FileTranscription()
            old.transcript = "Existing transcript"
            old.title = "Meeting"
            old.summary = "Existing summary"
            old.wordCount = 2
            context.insert(old)
            try context.save()
        }
        let container = try ModelContainer(for: FileTranscription.self,
                                           configurations: ModelConfiguration(url: url))
        let context = ModelContext(container)
        let migrated = try #require(context.fetch(FetchDescriptor<FileTranscription>()).first)
        #expect(migrated.transcript == "Existing transcript")
        #expect(migrated.summary == "Existing summary")
        #expect(migrated.title == "Meeting")
        #expect(migrated.wordCount == 2)
        #expect(try migrated.transcriptTurns().isEmpty)
        #expect(try migrated.speakerNames().isEmpty)
    }

    @Test func persistsAndDeletesInlineData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("files.store")
        let turn = FileTranscriptTurn(speakerID: "speaker-1", start: 1.25, end: 3.5, text: "Привет мир")
        do {
            let container = try ModelContainer(for: FileTranscription.self, configurations: ModelConfiguration(url: url))
            let context = ModelContext(container)
            let file = FileTranscription()
            try file.replaceTurns([turn])
            try file.renameSpeaker("speaker-1", to: "Анна")
            context.insert(file)
            try context.save()
        }
        let reopened = try ModelContainer(for: FileTranscription.self, configurations: ModelConfiguration(url: url))
        let context = ModelContext(reopened)
        let file = try #require(context.fetch(FetchDescriptor<FileTranscription>()).first)
        #expect(try file.transcriptTurns() == [turn])
        #expect(try file.speakerNames() == ["speaker-1": "Анна"])
        #expect(file.transcript == "Привет мир")
        context.delete(file)
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<FileTranscription>()) == 0)
    }
}

/// Frozen schema from before structured turns were added.
private enum LegacyFiles {
    @Model final class FileTranscription {
        var id: UUID = UUID()
        var createdAt: Date = Date.now
        var title: String = ""
        var transcript: String = ""
        var originalName: String = ""
        var storedFileName: String = ""
        var wordCount: Int = 0
        var summary: String = ""
        init() {}
    }
}
