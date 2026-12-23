import Foundation
import UniformTypeIdentifiers

public enum FileKinds {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String] = [:]

    public static func name(for item: FileItem) -> String {
        // Its name says nothing about what it leads to.
        if item.isSymlink || item.isAlias { return "Alias" }
        if item.kind == .folder { return "Ordner" }
        if isProgram(item) { return "Programm" }
        let ext = FinderchenKit.fileExtension(of: item.name)
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[ext] { return cached }
        let resolved = describe(ext)
        cache[ext] = resolved
        return resolved
    }

    /// A file that the system runs in a terminal, though it has no extension that says so. "README" is a text to the
    /// system, whatever its rights.
    public static func isProgram(_ item: FileItem) -> Bool {
        item.kind == .file && item.isExecutable && !item.isSymlink && !item.isAlias
            && FinderchenKit.fileExtension(of: item.name).isEmpty && item.name != "README"
    }

    private static func describe(_ ext: String) -> String {
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic,
            let text = type.localizedDescription, !text.isEmpty
        else { return "Dokument" }
        return text
    }
}
