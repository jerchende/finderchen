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
