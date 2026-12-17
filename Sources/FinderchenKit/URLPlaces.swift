import Foundation

extension URL {
    /// Same folder by path; no file access.
    public func isSamePlace(as other: URL) -> Bool {
        standardizedFileURL.path == other.standardizedFileURL.path
    }

    /// True for the folder itself and everything below it; no file access.
    public func contains(_ other: URL) -> Bool {
        let base = standardizedFileURL.path
        let path = other.standardizedFileURL.path
        if base == "/" { return true }
        return path == base || path.hasPrefix(base + "/")
    }
}

/// The extension of a file name in lower case; empty for no extension, a trailing dot and names
/// that only start with a dot (".profile").
public func fileExtension(of name: String) -> String {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
    return String(name[name.index(after: dot)...]).lowercased()
}
