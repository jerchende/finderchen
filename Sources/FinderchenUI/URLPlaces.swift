import Foundation

extension URL {
    /// Same folder by path; no file access.
    func isSamePlace(as other: URL) -> Bool {
        standardizedFileURL.path == other.standardizedFileURL.path
    }

    /// "/Volumes/X" for a folder on another volume, "/" for the rest; no file access.
    var volumeKey: String { mountedVolume ?? "/" }

    /// "/Volumes/X" for a folder on a mounted volume, nil for everything else.
    var mountedVolume: String? {
        let parts = standardizedFileURL.pathComponents
        if parts.count >= 3, parts[1] == "Volumes" { return "/Volumes/" + parts[2] }
        return nil
    }

    /// True for the folder itself and everything below it; no file access.
    func contains(_ other: URL) -> Bool {
        let base = standardizedFileURL.path
        let path = other.standardizedFileURL.path
        if base == "/" { return true }
        return path == base || path.hasPrefix(base + "/")
    }
}
