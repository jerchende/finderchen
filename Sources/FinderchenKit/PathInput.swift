import Foundation

/// Turns text typed into the path bar into a folder or file.
public enum PathInput {
    public enum Target: Equatable {
        case folder(URL)
        case file(URL)
        case notFound
    }

    /// Reads the file system: call it off the main thread, a network path may hang.
    ///
    /// Understands `~`, `~/x`, absolute and relative paths, `file://` addresses, one pair of
    /// surrounding quotes and backslash-escaped characters as Terminal writes them. The text is
    /// tried literally first. `~user` is not supported. Symlinks are not resolved.
    public static func resolve(_ text: String, relativeTo: URL, home: URL) -> Target {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2, let first = text.first, first == "\"" || first == "'", text.last == first {
            text = String(text.dropFirst().dropLast())
        }
        guard !text.isEmpty else { return .notFound }
        if text.hasPrefix("~") && text != "~" && !text.hasPrefix("~/") { return .notFound }

        var candidates = [text]
        let unescaped = unescape(text)
        if unescaped != text { candidates.append(unescaped) }
        for candidate in candidates {
            if let target = lookup(candidate, relativeTo: relativeTo, home: home) { return target }
        }
        return .notFound
    }

    private static func unescape(_ text: String) -> String {
        var result = ""
        var escaped = false
        for character in text {
            if escaped || character != "\\" {
                result.append(character)
                escaped = false
            } else {
                escaped = true
            }
        }
        if escaped { result.append("\\") }
        return result
    }

    private static func lookup(_ text: String, relativeTo: URL, home: URL) -> Target? {
        let path: String
        if text.lowercased().hasPrefix("file://") {
            guard let url = URL(string: text), url.isFileURL else { return nil }
            path = url.path
        } else if text == "~" {
            path = home.path
        } else if text.hasPrefix("~/") {
            path = home.path + "/" + text.dropFirst(2)
        } else if text.hasPrefix("/") {
            path = text
        } else {
            path = relativeTo.path + "/" + text
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: isFolder.boolValue).standardizedFileURL
        return isFolder.boolValue ? .folder(url) : .file(url)
    }
}
