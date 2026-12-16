import Foundation

/// One window to reopen at the next launch; `frame` is an NSWindow frame descriptor string.
public struct SavedWindow: Codable, Equatable {
    public var folder: URL
    public var frame: String

    public init(folder: URL, frame: String) {
        self.folder = folder
        self.frame = frame
    }
}

public struct ViewSettings: Codable, Equatable {
    public var showHidden: Bool

    public init(showHidden: Bool = false) {
        self.showHidden = showHidden
    }
}
