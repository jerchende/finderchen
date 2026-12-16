import Foundation

public enum FolderNames {
    /// Localized name as Finder shows it (for example for system folders and `.localized` folders).
    public static func displayName(of folder: URL) -> String {
        FileManager.default.displayName(atPath: folder.path)
    }
}
