import Foundation
import UniformTypeIdentifiers

public enum FileKinds {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String] = [:]

    public static func name(for item: FileItem) -> String {
        if item.kind == .folder { return "Ordner" }
        let ext = fileExtension(of: item.name)
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[ext] { return cached }
        let resolved = describe(ext)
        cache[ext] = resolved
        return resolved
    }

    private static func fileExtension(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...]).lowercased()
    }

    private static func describe(_ ext: String) -> String {
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic,
            let text = type.localizedDescription, !text.isEmpty
        else { return "Dokument" }
        return text
    }
}
