import Darwin
import Foundation

/// The user's own "._x" on a volume that keeps attributes in files (ExFAT, FAT32, some network volumes). There "._x"
/// belongs to the attributes of `x`: when `x` is created, gets its name or is deleted, the kernel replaces or removes
/// that file without looking, and no exclusive rename prevents it. So a "._x" that is no attributes makes `x` taken,
/// for every step that gives an item its name. Attributes left behind by an `x` that is gone may go.
/// Asks once per folder what its volume does; for one thread at a time.
final class Companions {
    private let keepsAttributesInFiles: (String) -> Bool
    private var answers: [String: Bool] = [:]

    /// `keepsAttributesInFiles` answers for the volume of a folder; tests replace it.
    init(keepsAttributesInFiles: @escaping (String) -> Bool = { FileChecks.keepsAttributesInFiles(folder: $0) }) {
        self.keepsAttributesInFiles = keepsAttributesInFiles
    }

    /// Whether the volume of `folder` keeps attributes in files.
    func areFiles(in folder: String) -> Bool {
        if let known = answers[folder] { return known }
        let answer = keepsAttributesInFiles(folder)
        answers[folder] = answer
        return answer
    }

    /// The path of a "._x" of the user's beside `path`, whether anything lies at `path` or not. `volume` is a folder on
    /// the same volume to ask about instead of the one around `path`, so that a whole tree costs one question.
    func foreign(of path: String, volume: String? = nil) -> String? {
        areFiles(in: volume ?? UndoCheck.folder(of: path)) ? Self.foreignFile(of: path) : nil
    }

    /// `items` without the "._" files that only hold the attributes of another of them: the system takes those along
    /// with their file. Transferred on their own they would be gone, or removed again, when their file follows.
    func withoutAttributes<T>(_ items: [T], in folder: String, name: (T) -> String) -> [T] {
        let attributes = FileChecks.attributeFiles(in: folder, among: items.map(name)) { areFiles(in: folder) }
        return attributes.isEmpty ? items : items.filter { !attributes.contains(name($0)) }
    }

    /// Directly before `path` is created or takes its name. Throws `.taken`, naming the "._x" that is in the way.
    /// Something that lies at `path` itself is left to the step, which refuses it, or knows it as the same item under
    /// a name that differs only in case.
    func requireNone(of path: String, volume: String? = nil) throws {
        guard let foreign = foreign(of: path, volume: volume), FileChecks.info(path) == nil else { return }
        throw FileFailure(url: URL(fileURLWithPath: foreign, isDirectory: false), reason: .taken)
    }

    /// The rule itself, for a volume that is known to keep attributes in files: "._x" exists and is not readable
    /// AppleDouble data.
    static func foreignFile(of path: String) -> String? {
        let folder = UndoCheck.folder(of: path)
        let name = String(decoding: path.utf8.dropFirst(folder == "/" ? 1 : folder.utf8.count + 1), as: UTF8.self)
        let companion = (folder == "/" ? "" : folder) + "/._" + name
        return FileChecks.info(companion) != nil && !TreeStamp.isAppleDouble(companion) ? companion : nil
    }
}
