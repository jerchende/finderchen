import Foundation

public struct FileItem: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case folder, package, file
    }

    public var name: String
    public var displayName: String
    public var kind: Kind
    public var isSymlink: Bool
    /// A Finder alias file. Not known on network volumes, where asking for it may cost a request per file.
    public var isAlias: Bool
    /// A regular file with an execute bit; without a known extension the system runs it in a terminal.
    public var isExecutable: Bool
    public var isHidden: Bool
    /// Only set for `.file`.
    public var size: Int64?
    public var modified: Date
    public var fileID: UInt64
    /// The folder of a search hit below the start folder: names as stored, joined with "/". Empty in a folder view
    /// and for hits directly in the start folder.
    public var location: String
    /// A folder on which another file system is mounted; a search never enters it.
    public var isMountPoint: Bool

    public init(
        name: String, displayName: String, kind: Kind, isSymlink: Bool,
        isHidden: Bool, size: Int64?, modified: Date, fileID: UInt64,
        location: String = "", isMountPoint: Bool = false, isAlias: Bool = false, isExecutable: Bool = false
    ) {
        self.location = location
        self.isMountPoint = isMountPoint
        self.isAlias = isAlias
        self.isExecutable = isExecutable
        self.name = name
        self.displayName = displayName
        self.kind = kind
        self.isSymlink = isSymlink
        self.isHidden = isHidden
        self.size = size
        self.modified = modified
        self.fileID = fileID
    }

    /// The path of the row below the folder it is listed for: the name, for a hit `location` and the name.
    public var key: String { key(named: name) }

    /// The key the row has under `name`, the name a rename gave it a moment ago (only the last part changes).
    public func key(named name: String) -> String { location.isEmpty ? name : location + "/" + name }

    /// The counterpart of `key`: the key of `url` below `root`, `nil` for `root` itself and for anything outside.
    /// Compare the result as `String`, never by bytes: `URL` turns a composed name ("Ü") into its decomposed form.
    public static func key(of url: URL, below root: URL) -> String? {
        let path = url.path
        var prefix = root.path
        if !prefix.hasSuffix("/") { prefix += "/" }
        guard path.utf8.count > prefix.utf8.count, path.utf8.starts(with: prefix.utf8) else { return nil }
        return String(decoding: Array(path.utf8.dropFirst(prefix.utf8.count)), as: UTF8.self)
    }

    /// The address of the item in `folder`, the one place that builds it. Only a real folder (or package) ends in a
    /// slash: a path with a trailing slash names what a link points to, so a link, whatever it points to, is
    /// addressed as the link itself. `isSymlink` comes from the listing's `lstat` view of the entry.
    public func url(in folder: URL) -> URL {
        url(in: folder, followingLink: false)
    }

    /// With `followingLink`, a folder or package row ends in a slash also when it is a link: the address then names
    /// what the link leads to, for showing a folder in a window. Every other use takes `url(in:)`.
    public func url(in folder: URL, followingLink: Bool) -> URL {
        folder.appendingPathComponent(key, isDirectory: kind != .file && (followingLink || !isSymlink))
    }

    /// The same as `url(in:)` under `name`, the name a rename gave the item a moment ago (only the last part changes).
    public func url(in folder: URL, named name: String) -> URL {
        folder.appendingPathComponent(key(named: name), isDirectory: kind != .file && !isSymlink)
    }

    /// The address as a path, for text and for calls that take one: joined as text from `folder`'s path and the key,
    /// so that the name keeps its exact bytes (`URL` may decompose it). No trailing slash.
    public func path(in folder: URL) -> String {
        let base = folder.standardizedFileURL.path
        return base.hasSuffix("/") ? base + key : base + "/" + key
    }
}
