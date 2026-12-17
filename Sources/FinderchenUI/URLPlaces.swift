import FinderchenKit
import Foundation

extension URL {
    /// "/Volumes/X" for a folder on another volume, "/" for the rest; no file access.
    var volumeKey: String { mountedVolume ?? "/" }

    /// "/Volumes/X" for a folder on a mounted volume, nil for everything else.
    var mountedVolume: String? {
        let parts = standardizedFileURL.pathComponents
        if parts.count >= 3, parts[1] == "Volumes" { return "/Volumes/" + parts[2] }
        return nil
    }
}
