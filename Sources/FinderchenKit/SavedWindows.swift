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

    public init(showHidden: Bool = false) {
        self.showHidden = showHidden
    }
}
