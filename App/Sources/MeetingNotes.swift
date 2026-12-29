import AppKit
import SwiftData
import WhispCore

/// Saves every transcribed meeting as a Markdown note, in whisp's own folder unless the user picks another.
@MainActor
@Observable
final class MeetingNotes {
    static let shared = MeetingNotes()
    static let enabledKey = "meetingNotesEnabled", folderKey = "meetingNotesFolder"

    /// Why notes aren't being saved right now, for Settings. Nil when everything works.
    private(set) var problem: String?

    var isEnabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }

    /// Nil when it doesn't exist: a chosen folder may be on a drive that isn't connected, and creating
    /// it anew would scatter the notes.
    var folder: URL? {
        guard let path = UserDefaults.standard.string(forKey: Self.folderKey), !path.isEmpty else {
            return try? AppConstants.meetingNotesDirectory()
        }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? URL(fileURLWithPath: path, isDirectory: true) : nil
    }

    /// Creates or refreshes the note. Call after anything shown in it has changed; the caller's context
    /// is saved here, because the note is found again through the meeting.
    func update(_ meeting: Conference) {
        guard isEnabled, !meeting.transcript.isEmpty, meeting.status == .finished else { return }
        guard let folder else { return fail(L10n.text("The folder for meeting notes can't be found. Choose it again in Settings → Data.")) }
        do {
            guard let note = try NoteFile.write(meeting.markdown, title: meeting.noteTitle, replacing: meeting.note, in: folder) else { return }
            problem = nil
            guard note != meeting.note else { return }
            meeting.note = note
            meeting.modelContext?.saveOrWarn()
        } catch {
            Log.general.error("saving a meeting note failed: \(String(describing: error), privacy: .public)")
            fail(L10n.text("Couldn't save the meeting note. Check the folder in Settings → Data."))
        }
    }

    /// Notes for meetings that don't have one yet: recorded before notes existed or while they were off.
    func addMissing(in context: ModelContext) {
        guard isEnabled, folder != nil,
              let meetings = try? context.fetch(FetchDescriptor<Conference>(predicate: #Predicate { $0.noteFileName == "" })) else { return }
        meetings.forEach(update)
    }

    /// Deletes the note along with its meeting, and says so when the file has to stay.
    func delete(_ meeting: Conference) {
        guard let note = meeting.note else { return }
        if let folder, let deleted = try? note.delete(in: folder) {
            guard !deleted else { return }
            Feedback.shared.toast(L10n.text("You edited the note of this meeting, so the file is kept."), .warning)
        } else {
            Feedback.shared.toast(L10n.text("Couldn't delete the note of this meeting. The file stays in the notes folder."), .warning)
        }
    }

    /// The note on disk, if there is one.
    func file(for meeting: Conference) -> URL? {
        guard let note = meeting.note, let url = folder?.appendingPathComponent(note.name),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Makes `newFolder` (nil: whisp's own) the place for notes and moves the existing ones there.
    func setFolder(_ newFolder: URL?, in context: ModelContext) {
        let old = folder
        guard let target = newFolder ?? (try? AppConstants.meetingNotesDirectory()),
              FileManager.default.isWritableFile(atPath: target.path) else {
            return Feedback.shared.toast(L10n.text("whisp can't write to this folder. Choose another one."), .warning)
        }
        guard target.standardizedFileURL != old?.standardizedFileURL else { return }
        UserDefaults.standard.set(newFolder?.path ?? "", forKey: Self.folderKey)
        problem = nil
        var stayed = 0
        for meeting in (try? context.fetch(FetchDescriptor<Conference>())) ?? [] {
            guard let note = meeting.note else { continue }
            guard let old else { meeting.note = nil; continue }   // the old folder is gone: write them anew
            do { if let moved = try note.move(from: old, to: target) { meeting.note = moved } } catch { stayed += 1 }
        }
        context.saveOrWarn()
        addMissing(in: context)
        if stayed > 0 { Feedback.shared.toast(L10n.text("Some notes couldn't be moved and stay in the old folder: \(stayed)."), .warning) }
        else { Feedback.shared.toast(L10n.text("Meeting notes are saved here now")) }
    }

    private func fail(_ reason: String) {
        if problem != reason { Feedback.shared.announce(reason) }
        problem = reason
    }
}

extension Conference {
    var note: NoteFile? {
        get { noteFileName.isEmpty ? nil : NoteFile(name: noteFileName, fingerprint: noteFingerprint) }
        set { noteFileName = newValue?.name ?? ""; noteFingerprint = newValue?.fingerprint ?? "" }
    }

    /// "2026-12-29 15.07 Zoom": sorts by date in Finder. Automatic titles already end with the date
    /// ("Zoom · Dec 29, 2026 at 3:07 PM"), which isn't repeated.
    var noteTitle: String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm"
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let separator = name.range(of: " · ", options: .backwards), name[separator.upperBound...].contains(where: \.isNumber) {
            name = String(name[..<separator.lowerBound])
        }
        return "\(format.string(from: createdAt)) \(name.isEmpty ? L10n.text("Meeting") : name)"
    }

    /// The meeting as a Markdown document: title, date and length, summary, transcript with the names on screen.
    var markdown: String {
        let names = SpeakerNames.decode(speakerNames)
        var out = ["# \(title.isEmpty ? L10n.text("Meeting") : title)", "", metaLine]
        if !summary.isEmpty { out += ["", "## \(L10n.text("Summary"))", "", summary] }
        out += ["", "## \(L10n.text("Transcript"))", ""]
        for line in transcript.split(separator: "\n").map(String.init) {
            if let turn = SpeakerNames.speakerLine(line) {
                out.append("**\(SpeakerNames.display(turn.speaker, names)):** \(turn.text)")
            } else {
                out.append(line)
            }
            out.append("")   // blank line between turns so Markdown keeps them apart
        }
        return out.joined(separator: "\n")
    }

    var metaLine: String {
        let date = createdAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale))
        return durationMs > 0 ? "\(date) · \(durationText)" : date
    }

    var durationText: String {
        let total = durationMs / 1000
        let minutes = total / 60, seconds = total % 60
        return minutes > 0 ? L10n.text("\(minutes) min \(seconds) s") : L10n.text("\(seconds) s")
    }
}
