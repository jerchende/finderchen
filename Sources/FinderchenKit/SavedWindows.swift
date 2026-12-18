import Foundation

/// One window to reopen at the next launch; `frame` is an NSWindow frame descriptor string.
public struct SavedWindow: Codable, Equatable {
    public var folder: URL
    public var frame: String
    /// Width of the sidebar in points; `nil` for the standard width.
    public var sidebarWidth: Double?

    public init(folder: URL, frame: String, sidebarWidth: Double? = nil) {
        self.folder = folder
        self.frame = frame
        self.sidebarWidth = sidebarWidth
    }
}

public struct ViewSettings: Codable, Equatable {
    public var showHidden: Bool
    /// The hint about Full Disk Access was answered (either button); it does not come again by itself.
    public var accessHintDismissed: Bool
    /// "Ordner für neue Fenster": where the window at start opens, and ⌘N without a window. `nil` means the
    /// default, the Downloads folder of the user. Set by hand until stage 4 brings its control.
    public var newWindowFolder: URL?

    public init(showHidden: Bool = false, accessHintDismissed: Bool = false, newWindowFolder: URL? = nil) {
        self.showHidden = showHidden
        self.accessHintDismissed = accessHintDismissed
        self.newWindowFolder = newWindowFolder
    }

    /// Files written by older versions lack the newer keys.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        showHidden = try values.decodeIfPresent(Bool.self, forKey: .showHidden) ?? false
        accessHintDismissed = try values.decodeIfPresent(Bool.self, forKey: .accessHintDismissed) ?? false
        newWindowFolder = try values.decodeIfPresent(URL.self, forKey: .newWindowFolder)
    }
}
