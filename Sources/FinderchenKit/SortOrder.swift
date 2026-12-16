import Foundation

public struct SortOrder: Codable, Equatable, Sendable {
    public enum Key: String, Codable, Sendable {
        case name, modified, size, kind
    }

    public var key: Key
    public var ascending: Bool

    public init(key: Key, ascending: Bool) {
        self.key = key
        self.ascending = ascending
    }

    public static let byName = SortOrder(key: .name, ascending: true)
    public static let newestFirst = SortOrder(key: .modified, ascending: false)

    /// Same key flips the direction; another key starts with its natural direction
    /// (modified and size descending, name and kind ascending).
    public func toggled(_ key: Key) -> SortOrder {
        if key == self.key {
            return SortOrder(key: key, ascending: !ascending)
        }
        return SortOrder(key: key, ascending: !(key == .modified || key == .size))
    }
}

private struct SortEntry {
    var item: FileItem
    var kindName: String
}

/// Thread-safe, deterministic. Folders (including symlinked folders) always come first.
public func sorted(_ items: [FileItem], by order: SortOrder) -> [FileItem] {
    let ascending = order.ascending
    let key = order.key

    func nameOrder(_ a: FileItem, _ b: FileItem) -> ComparisonResult {
        let result = a.displayName.localizedStandardCompare(b.displayName)
        if result != .orderedSame { return result }
        if a.name == b.name { return .orderedSame }
        return a.name < b.name ? .orderedAscending : .orderedDescending
    }

    func directed<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult {
        if x == y { return .orderedSame }
        return (x < y) == ascending ? .orderedAscending : .orderedDescending
    }

    func fallback(_ a: FileItem, _ b: FileItem) -> Bool {
        let result = nameOrder(a, b)
        if result != .orderedSame { return result == .orderedAscending }
        return a.fileID < b.fileID
    }

    func before(_ a: SortEntry, _ b: SortEntry) -> Bool {
        let aFolder = a.item.kind == .folder
        let bFolder = b.item.kind == .folder
        if aFolder != bFolder { return aFolder }
        var result = ComparisonResult.orderedSame
        switch key {
        case .name:
            let r = nameOrder(a.item, b.item)
            if r != .orderedSame { return (r == .orderedAscending) == ascending }
            return a.item.fileID < b.item.fileID
        case .modified:
            result = directed(a.item.modified, b.item.modified)
        case .kind:
            if !aFolder {
                result = a.kindName == b.kindName ? .orderedSame
                    : directed(a.kindName.lowercased(), b.kindName.lowercased())
                if result == .orderedSame && a.kindName != b.kindName {
                    result = directed(a.kindName, b.kindName)
                }
            }
        case .size:
            if !aFolder, let x = a.item.size, let y = b.item.size {
                result = directed(x, y)
            } else if !aFolder {
                // Files before packages and files without a size.
                let aHas = a.item.size != nil
                let bHas = b.item.size != nil
                if aHas != bHas { return aHas }
            }
        }
        if result != .orderedSame { return result == .orderedAscending }
        return fallback(a.item, b.item)
    }

    var entries = items.map {
        SortEntry(item: $0, kindName: key == .kind ? FileKinds.name(for: $0) : "")
    }
    entries.sort(by: before)
    return entries.map(\.item)
}
