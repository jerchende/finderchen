import Darwin
import Foundation
import FinderchenKit

/// Folders with invented, empty files, and the settings for the measured windows. Everything lives
/// in one directory made by scripts/measure.sh; nothing outside it is touched.
enum Fixtures {
    static let sizes = [700, 10_000, 100_000]
    static let tag = "finderchen-measure-"

    /// Two folders per size, so that every open in the series is a different folder with new rows.
    static func folder(_ base: URL, count: Int, second: Bool) -> URL {
        base.appendingPathComponent("folders/\(count)\(second ? "b" : "a")", isDirectory: true)
    }

    /// The folder the rename series renames in, apart from the others so that their names stay as they were.
    static func renameFolder(_ base: URL, count: Int) -> URL {
        base.appendingPathComponent("folders/\(count)rename", isDirectory: true)
    }

    /// The tree of the search rows: `fanout` folders in each of three levels, `files` empty files in each folder of the
    /// last one (10 x 10 x 10 folders with 100 files: 1.111 folders and 100.000 files). Made once: a tree that is there
    /// is used again. Making it is not measured. The name of the first file of the first folder the search reads is
    /// `firstHit`, that of the last file of the last folder it reads is `lastHit`; no other file has either name.
    static let firstHit = "Anfang"
    static let lastHit = "Ende"
    /// What every other file is called, so that this text finds all of them.
    static let commonName = "Beispiel"

    @discardableResult
    static func tree(_ base: URL, fanout: Int = 10, files: Int = 100) throws -> URL {
        let root = base.appendingPathComponent("folders/tree", isDirectory: true)
        if FileManager.default.fileExists(atPath: root.path) { return root }
        let partial = base.appendingPathComponent("folders/tree-partial", isDirectory: true)
        try? FileManager.default.removeItem(at: partial)
        var leaves: [URL] = []
        var level = [partial]
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        for _ in 0..<3 {
            var next: [URL] = []
            for parent in level {
                for index in 0..<fanout {
                    let child = parent.appendingPathComponent("Ordner \(index)", isDirectory: true)
                    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                    next.append(child)
                }
            }
            level = next
        }
        leaves = level
        // The search reads folders level by level, each folder's children in the order the disk lists them; the
        // order of the leaves it reads is found out by reading.
        let order = try searchOrder(of: partial, depth: 3)
        guard let first = order.first, let last = order.last, leaves.count == order.count else {
            throw CocoaError(.fileReadUnknown)
        }
        for leaf in leaves {
            for index in 0..<files {
                var stem = "\(commonName) \(String(format: "%02d", index))"
                if index == 0, leaf == first { stem = firstHit }
                if index == files - 1, leaf == last { stem = lastHit }
                try touch(leaf.appendingPathComponent("\(stem).txt"))
            }
        }
        try FileManager.default.moveItem(at: partial, to: root)
        return root
    }

    /// The folders `depth` levels below `root`, in the order a breadth first search reads them.
    static func searchOrder(of root: URL, depth: Int) throws -> [URL] {
        var level = [root]
        for _ in 0..<depth {
            var next: [URL] = []
            for folder in level {
                for item in try DirectoryReader.read(folder) where item.kind == .folder {
                    next.append(folder.appendingPathComponent(item.name, isDirectory: true))
                }
            }
            level = next
        }
        return level
    }

    /// The folder packing and unpacking are measured in: `folders` x `files` small files in one folder, and the
    /// archive and the unpacked folder that the rows make beside it (they remove them again).
    @discardableResult
    static func archiveSource(_ base: URL, folders: Int = 100, files: Int = 100) throws -> URL {
        let source = base.appendingPathComponent("archive/Beispielordner", isDirectory: true)
        if FileManager.default.fileExists(atPath: source.path) { return source }
        let line = Data("Beispieltext für eine kleine Datei, nur erfunden. 0123456789\n".utf8)
        for folderIndex in 0..<folders {
            let folder = source.appendingPathComponent("Ordner \(folderIndex)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for fileIndex in 0..<files {
                // About one kilobyte, a little different in each file.
                var content = Data("Datei \(folderIndex)-\(fileIndex)\n".utf8)
                while content.count < 1_000 { content.append(line) }
                try content.write(to: folder.appendingPathComponent("Datei \(fileIndex).txt"))
            }
        }
        return source
    }

    private static func touch(_ file: URL) throws {
        let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        Darwin.close(descriptor)
    }

    static func supportDirectory(_ base: URL, name: String) -> URL {
        base.appendingPathComponent(name, isDirectory: true)
    }

    /// Refuses anything that is not a directory of this tool below the temporary folder.
    static func validate(_ base: URL) -> String? {
        let path = base.standardizedFileURL.resolvingSymlinksInPath().path
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
        guard base.lastPathComponent.hasPrefix(tag), path.hasPrefix(temporary + "/") else {
            return "Verzeichnis liegt nicht im temporären Ordner oder heißt nicht \(tag)…"
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else {
            return "Verzeichnis existiert nicht"
        }
        return nil
    }

    static func prepare(_ base: URL) throws {
        let manager = FileManager.default
        for count in sizes {
            for second in [false, true] {
                try fill(folder(base, count: count, second: second), count: count)
            }
        }
        try fill(renameFolder(base, count: 10_000), count: 10_000)
        try tree(base)
        try archiveSource(base)
        // The window and its settings for each start of the app: the start folder is the folder for new windows,
        // size and position come from the saved window. The files of the window tool come from its own settings
        // folder, which `MeasuredBrowser` fills.
        let support = supportDirectory(base, name: "support-app")
        try manager.createDirectory(at: support, withIntermediateDirectories: true)
        JSONStore(file: support.appendingPathComponent("windows.json"), default: [SavedWindow]()).setAndFlush([
            SavedWindow(folder: folder(base, count: 700, second: false), frame: "100 100 960 600 0 0 1920 1080 ")
        ])
        // Three invented favorites, so that the sidebar does its real work at the start.
        var favorites: [URL] = []
        for name in ["Beispiel A", "Beispiel B", "Beispiel C"] {
            let folder = base.appendingPathComponent("favorites/\(name)", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            favorites.append(folder)
        }
        JSONStore(file: support.appendingPathComponent("favorites.json"), default: Favorites(folders: [])).setAndFlush(
            Favorites(folders: favorites))
        JSONStore(file: support.appendingPathComponent("view.json"), default: ViewSettings()).setAndFlush(
            ViewSettings(showHidden: false, accessHintDismissed: true, newWindowFolder: folder(base, count: 700, second: false)))
    }

    /// Mostly files of a few kinds, one folder in 50, a few names with umlauts.
    private static func fill(_ folder: URL, count: Int) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kinds = ["txt", "pdf", "png", "md", "swift", "zip", "csv"]
        for index in 0..<count {
            let number = String(format: "%05d", index)
            if index % 50 == 49 {
                try FileManager.default.createDirectory(
                    at: folder.appendingPathComponent("Beispielordner \(number)"), withIntermediateDirectories: false)
                continue
            }
            let stem = index % 40 == 7 ? "Prüfung" : "Beispiel"
            let path = folder.appendingPathComponent("\(stem) \(number).\(kinds[index % kinds.count])").path
            let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
            Darwin.close(descriptor)
        }
    }
}

extension JSONStore {
    func setAndFlush(_ newValue: Value) {
        value = newValue
        flush()
    }
}
