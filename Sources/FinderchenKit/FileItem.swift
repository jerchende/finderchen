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
}
