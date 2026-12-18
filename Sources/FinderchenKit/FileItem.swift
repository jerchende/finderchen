import Foundation

public struct FileItem: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case folder, package, file
    }

    public var name: String
    public var displayName: String
    public var kind: Kind
    public var isSymlink: Bool
    public var isHidden: Bool
    /// Only set for `.file`.
    public var size: Int64?
    public var modified: Date
    public var fileID: UInt64

    public init(
        name: String, displayName: String, kind: Kind, isSymlink: Bool,
        isHidden: Bool, size: Int64?, modified: Date, fileID: UInt64
    ) {
        self.name = name
        self.displayName = displayName
        self.kind = kind
        self.isSymlink = isSymlink
        self.isHidden = isHidden
        self.size = size
        self.modified = modified
        self.fileID = fileID
    }

    /// The address of the item in `folder`, the one place that builds it. Only a real folder (or package) ends in a
    /// slash: a path with a trailing slash names what a link points to, so a link, whatever it points to, is
    /// addressed as the link itself. `isSymlink` comes from the listing's `lstat` view of the entry.
    public func url(in folder: URL) -> URL { url(in: folder, named: name) }

    /// The same under `name`, the name a rename gave the item a moment ago.
    public func url(in folder: URL, named name: String) -> URL {
        folder.appendingPathComponent(name, isDirectory: kind != .file && !isSymlink)
    }
}
