import CryptoKit
import Foundation

/// A Markdown file whisp keeps up to date for the user. The fingerprint of what was last written tells
/// an untouched file from one the user has edited: an edited file is never overwritten or deleted.
public struct NoteFile: Sendable, Equatable {
    public let name: String
    public let fingerprint: String

    public init(name: String, fingerprint: String) {
        self.name = name
        self.fingerprint = fingerprint
    }

    /// Writes `text` as "`title`.md". Returns nil when the user has edited `previous`: it stays as it is.
    /// A new title renames the file; a name taken by some other file gets a number.
    public static func write(_ text: String, title: String, replacing previous: NoteFile?, in folder: URL) throws -> NoteFile? {
        let data = Data(text.utf8), fingerprint = fingerprint(of: data)
        var old: URL?
        if let previous {
            let url = folder.appendingPathComponent(previous.name)
            if FileManager.default.fileExists(atPath: url.path) {
                guard try previous.isUntouched(in: folder) else { return nil }
                old = url
            }
        }
        let url = freeURL(for: fileName(title), in: folder, ignoring: old)
        if url != old || fingerprint != previous?.fingerprint { try data.write(to: url, options: .atomic) }
        if let old, url != old { try FileManager.default.removeItem(at: old) }
        return NoteFile(name: url.lastPathComponent, fingerprint: fingerprint)
    }

    /// Deletes the file unless the user has edited it. Returns whether nothing is left on disk.
    public func delete(in folder: URL) throws -> Bool {
        let url = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        guard try isUntouched(in: folder) else { return false }
        try FileManager.default.removeItem(at: url)
        return true
    }

    /// Moves the file, edited or not, to another folder. Nil when it isn't in `folder` any more.
    public func move(from folder: URL, to destination: URL) throws -> NoteFile? {
        let url = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let target = Self.freeURL(for: url.deletingPathExtension().lastPathComponent, in: destination, ignoring: nil)
        try FileManager.default.moveItem(at: url, to: target)
        return NoteFile(name: target.lastPathComponent, fingerprint: fingerprint)
    }

    private func isUntouched(in folder: URL) throws -> Bool {
        Self.fingerprint(of: try Data(contentsOf: folder.appendingPathComponent(name))) == fingerprint
    }

    private static func fingerprint(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The title without characters that file systems, sync services or note apps reject.
    static func fileName(_ title: String) -> String {
        var name = title.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|#^[]").union(.controlCharacters).union(.newlines))
            .joined(separator: "-").trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        while name.utf8.count > 200 { name.removeLast() }   // file names are limited to 255 bytes
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Note" : name
    }

    private static func freeURL(for name: String, in folder: URL, ignoring own: URL?) -> URL {
        var url = folder.appendingPathComponent("\(name).md"), number = 2
        while url.lastPathComponent != own?.lastPathComponent, FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(number).md")
            number += 1
        }
        return url
    }
}
