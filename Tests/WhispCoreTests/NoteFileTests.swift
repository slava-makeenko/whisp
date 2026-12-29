import Foundation
import Testing
@testable import WhispCore

@Suite final class NoteFileTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID())")
    private let other = FileManager.default.temporaryDirectory.appendingPathComponent("other-\(UUID())")

    init() throws {
        for url in [folder, other] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    }
    deinit { for url in [folder, other] { try? FileManager.default.removeItem(at: url) } }

    private func files(_ url: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() }
    private func text(_ name: String, in url: URL? = nil) throws -> String {
        try String(contentsOf: (url ?? folder).appendingPathComponent(name), encoding: .utf8)
    }

    @Test func untouchedNoteFollowsTheMeeting() throws {
        let first = try #require(try NoteFile.write("one", title: "2026-12-29 15.07 Zoom", replacing: nil, in: folder))
        #expect(first.name == "2026-12-29 15.07 Zoom.md")
        let second = try #require(try NoteFile.write("two", title: "2026-12-29 15.07 Zoom", replacing: first, in: folder))
        #expect(second.name == first.name)
        let renamed = try #require(try NoteFile.write("two", title: "2026-12-29 15.07 План", replacing: second, in: folder))
        #expect(try files(folder) == ["2026-12-29 15.07 План.md"])
        #expect(try text(renamed.name) == "two")
    }

    @Test func editedNoteIsNeverOverwrittenOrDeleted() throws {
        let note = try #require(try NoteFile.write("one", title: "a", replacing: nil, in: folder))
        try "one, and my own thoughts".write(to: folder.appendingPathComponent(note.name), atomically: true, encoding: .utf8)
        #expect(try NoteFile.write("two", title: "b", replacing: note, in: folder) == nil)
        #expect(try note.delete(in: folder) == false)
        #expect(try files(folder) == ["a.md"])
        #expect(try text("a.md") == "one, and my own thoughts")
        // It moves with the others and still counts as edited.
        let moved = try #require(try note.move(from: folder, to: other))
        #expect(try text(moved.name, in: other) == "one, and my own thoughts")
        #expect(try NoteFile.write("two", title: "a", replacing: moved, in: other) == nil)
    }

    @Test func otherFilesAreLeftAlone() throws {
        try "mine".write(to: folder.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        let note = try #require(try NoteFile.write("one", title: "a", replacing: nil, in: folder))
        #expect(note.name == "a 2.md")
        #expect(try text("a.md") == "mine")
        // The number stays with the note instead of growing on every update.
        #expect(try NoteFile.write("two", title: "a", replacing: note, in: folder)?.name == "a 2.md")
    }

    @Test func deletedNoteComesBackOnlyWithTheNextChange() throws {
        let note = try #require(try NoteFile.write("one", title: "a", replacing: nil, in: folder))
        #expect(try note.delete(in: folder))
        #expect(try note.delete(in: folder))   // already gone is fine
        #expect(try note.move(from: folder, to: other) == nil)
        #expect(try NoteFile.write("two", title: "a", replacing: note, in: folder)?.name == "a.md")
    }

    @Test func titlesBecomeSafeFileNames() {
        #expect(NoteFile.fileName("План: Q1/Q2 [черновик]") == "План- Q1-Q2 -черновик-")
        #expect(NoteFile.fileName("..hidden") == "hidden")
        #expect(NoteFile.fileName("") == "Note")
        #expect(NoteFile.fileName(String(repeating: "Ж", count: 300)).utf8.count <= 200)
    }

    @Test func unwritableFolderIsAnError() {
        #expect(throws: (any Error).self) {
            _ = try NoteFile.write("x", title: "a", replacing: nil, in: self.folder.appendingPathComponent("missing"))
        }
    }
}
