import CTinyASR
import Foundation

/// The models that come with whisp: Telegram's tinyasr for Russian, English and Ukrainian, and tinylid,
/// which tells the language when several are possible. Built by `Vendor/TinyASR/build.sh`.
final class TinyASRModel: @unchecked Sendable {   // read-only once loaded; recognitions may share it
    struct Word: Decodable, Equatable {
        var text: String
        var start, end: Double
    }
    struct Failure: Error { let reason: String }

    static let languages: Set<String> = ["ru", "en", "uk"]
    /// Loaded once for dictation, files and meetings alike.
    static let shared = Result { try TinyASRModel() }

    /// Without silence around it, speech that starts at once is more often missed.
    private static let padding = 0.3   // seconds
    private let recognizer, identifier: OpaquePointer

    private init() throws {
        guard let folder = Bundle.module.url(forResource: "tinyasr", withExtension: nil) else {
            throw TranscriptionError.modelMissing
        }
        let vad = folder.appending(path: "silero_vad.onnx")
        var reason = [CChar](repeating: 0, count: 256)
        guard let recognizer = tinyasr_load_file(folder.appending(path: "en-ru-uk.tzf").path, vad.path, &reason, reason.count) else {
            throw Failure(reason: Self.string(reason))
        }
        guard let identifier = try Self.withBytes(of: folder.appending(path: "tinylid.bin"), tinylid_load) else {
            tinyasr_free(recognizer)
            throw Failure(reason: "tinylid.bin is damaged")
        }
        _ = try Self.withBytes(of: vad) { tinylid_set_vad(identifier, $0, $1) }
        // More threads than this are slower: they wait for each other.
        tinyasr_set_threads(recognizer, UInt32(min(4, ProcessInfo.processInfo.activeProcessorCount)))
        self.recognizer = recognizer
        self.identifier = identifier
    }

    deinit {
        tinyasr_free(recognizer)
        tinylid_free(identifier)
    }

    /// The language spoken in 16 kHz mono `samples`: one of `candidates`, or any if there are none. Nil without speech.
    func language(of samples: [Float], among candidates: [String]) -> String? {
        var code = [CChar](repeating: 0, count: 32)
        guard tinylid_detect(identifier, samples, samples.count, candidates.joined(separator: ","), &code, code.count, nil) == 1 else {
            return nil
        }
        return Self.string(code)
    }

    /// `vocabulary` makes the names and terms in it more likely.
    func recognize(_ samples: [Float], language: String, vocabulary: [String]) throws -> [Word] {
        var reason = [CChar](repeating: 0, count: 256)
        guard let file = tinyasr_file_new(recognizer, language, 0, &reason, reason.count) else {
            throw Failure(reason: Self.string(reason))
        }
        defer { tinyasr_file_free(file) }
        if !vocabulary.isEmpty { tinyasr_file_set_context(file, vocabulary.joined(separator: " "), nil, nil, 0) }
        let silence = [Float](repeating: 0, count: Int(Self.padding * 16_000))
        for part in [silence, samples, silence] { tinyasr_file_push(file, part, part.count) }
        tinyasr_file_finish(file)

        var words: [Word] = []
        while let piece = tinyasr_file_next(file) {
            words += try JSONDecoder().decode([Word].self, from: Data(bytes: piece, count: strlen(piece)))
        }
        return words.map { Word(text: $0.text, start: max(0, $0.start - Self.padding), end: max(0, $0.end - Self.padding)) }
    }

    private static func string(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private static func withBytes<T>(of file: URL, _ body: (UnsafePointer<UInt8>?, Int) -> T) throws -> T {
        try Data(contentsOf: file, options: .mappedIfSafe).withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }
}
