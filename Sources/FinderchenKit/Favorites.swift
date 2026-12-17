import Foundation

/// The folders in the sidebar, in order.
public struct Favorites: Codable, Equatable {
    public var folders: [URL]

    public init(folders: [URL]) {
        self.folders = folders
    }

    private enum CodingKeys: String, CodingKey { case folders }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Bad entries are skipped, the others stay.
        folders = try container.decode([Lossy<URL>].self, forKey: .folders).compactMap(\.value)
    }

    /// Downloads, Documents and Applications.
    public static let initial: Favorites = {
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        let downloads = manager.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Downloads", isDirectory: true)
        let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Documents", isDirectory: true)
        return Favorites(folders: [downloads, documents, URL(fileURLWithPath: "/Applications", isDirectory: true)])
    }()

    private func index(of url: URL) -> Int? {
        folders.firstIndex { $0.isSamePlace(as: url) }
    }

    /// `position` is the index the folder has afterwards; out of range is clamped. A folder that
    /// is already there is moved, not doubled.
    public mutating func insert(_ url: URL, at position: Int) {
        if let existing = index(of: url) { folders.remove(at: existing) }
        folders.insert(url, at: min(max(position, 0), folders.count))
    }

    /// `to` is the index the item has AFTER the move (remove, then insert at `to`). This is not the
    /// NSTableView drop convention, where the target row is counted before the removal. Indexes out
    /// of range are ignored.
    public mutating func move(from: Int, to: Int) {
        guard folders.indices.contains(from), folders.indices.contains(to) else { return }
        let item = folders.remove(at: from)
        folders.insert(item, at: to)
    }

    /// A folder was renamed or moved: favourites at it and below it follow and keep their positions. A favourite
    /// that one of them lands on exactly goes, so it stays once; any other favourite at the target stays and now
    /// names what lies there.
    public mutating func move(from old: URL, to new: URL) {
        let oldKey = old.standardizedFileURL.path
        let newKey = new.standardizedFileURL.path
        guard oldKey != newKey else { return }
        let oldPrefix = oldKey.hasSuffix("/") ? oldKey : oldKey + "/"
        let newPrefix = newKey.hasSuffix("/") ? newKey : newKey + "/"
        let moved: [URL?] = folders.map { folder in
            let path = folder.standardizedFileURL.path
            if path == oldKey { return URL(fileURLWithPath: newKey, isDirectory: true) }
            guard path.hasPrefix(oldPrefix) else { return nil }
            return URL(fileURLWithPath: newPrefix + path.dropFirst(oldPrefix.count), isDirectory: true)
        }
        let landings = Set(moved.compactMap { $0?.standardizedFileURL.path })
        folders = zip(folders, moved).compactMap { folder, target in
            if let target { return target }
            return landings.contains(folder.standardizedFileURL.path) ? nil : folder
        }
    }

    public mutating func remove(at position: Int) {
        guard folders.indices.contains(position) else { return }
        folders.remove(at: position)
    }
}
