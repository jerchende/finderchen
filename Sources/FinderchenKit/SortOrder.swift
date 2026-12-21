import Foundation

public struct SortOrder: Codable, Equatable, Sendable {
    public enum Key: String, Codable, Sendable {
        case name, modified, size, kind, location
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

/// Position of every item in the natural name order (items that are equal by name share a
/// rank). Cheap byte keys decide most comparisons; the system comparison settles the rest.
func nameRanks(_ items: [FileItem], useKeys: Bool = NameKey.enabled) -> [Int32] {
    let count = items.count
    let keys = items.map { useKeys ? NameKey.make($0.displayName) : nil }

    // Total order on indexes: localized, then the plain name. Equal names stay equal.
    func compare(_ a: Int32, _ b: Int32) -> ComparisonResult {
        let i = Int(a), j = Int(b)
        if let x = keys[i], let y = keys[j], let result = NameKey.compare(x, y) { return result }
        let result = items[i].displayName.localizedStandardCompare(items[j].displayName)
        if result != .orderedSame { return result }
        let x = items[i].name
        let y = items[j].name
        if x == y { return .orderedSame }
        return x < y ? .orderedAscending : .orderedDescending
    }

    var order = Array(0..<Int32(count))
    order.sort { compare($0, $1) == .orderedAscending }

    var ranks = [Int32](repeating: 0, count: count)
    var rank: Int32 = 0
    for position in 0..<count {
        if position > 0 && compare(order[position - 1], order[position]) != .orderedSame {
            rank += 1
        }
        ranks[Int(order[position])] = rank
    }
    return ranks
}

/// Thread-safe, deterministic. Folders (including symlinked folders) always come first.
public func sorted(_ items: [FileItem], by order: SortOrder) -> [FileItem] {
    sorted(items, by: order, useKeys: NameKey.enabled)
}

func sorted(_ items: [FileItem], by order: SortOrder, useKeys: Bool) -> [FileItem] {
    let ascending = order.ascending
    let ranks = nameRanks(items, useKeys: useKeys)
    let kindNames: [String] = order.key == .kind ? items.map { FileKinds.name(for: $0) } : []
    let kindFolded: [String] = kindNames.map { $0.lowercased() }

    func directed<T: Comparable>(_ x: T, _ y: T) -> Int {
        if x == y { return 0 }
        return (x < y) == ascending ? -1 : 1
    }

    func before(_ a: Int32, _ b: Int32) -> Bool {
        let i = Int(a), j = Int(b)
        let aFolder = items[i].kind == .folder
        let bFolder = items[j].kind == .folder
        if aFolder != bFolder { return aFolder }
        var result = 0
        switch order.key {
        case .name:
            // Descending names reverse the order, equal names keep file ID order.
            result = directed(ranks[i], ranks[j])
            if result != 0 { return result < 0 }
            if items[i].location != items[j].location { return items[i].location < items[j].location }
            return items[i].fileID < items[j].fileID
        case .modified:
            result = directed(items[i].modified, items[j].modified)
        case .kind:
            if !aFolder {
                result = directed(kindFolded[i], kindFolded[j])
                if result == 0 { result = directed(kindNames[i], kindNames[j]) }
            }
        case .location:
            result = directed(items[i].location, items[j].location)
        case .size:
            if !aFolder {
                switch (items[i].size, items[j].size) {
                case let (x?, y?): result = directed(x, y)
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): break
                }
            }
        }
        if result != 0 { return result < 0 }
        if ranks[i] != ranks[j] { return ranks[i] < ranks[j] }
        if items[i].location != items[j].location { return items[i].location < items[j].location }
        return items[i].fileID < items[j].fileID
    }

    var indexes = Array(0..<Int32(items.count))
    indexes.sort(by: before)
    return indexes.map { items[Int($0)] }
}

/// The order of `sorted(_:by:)` for one pair, without ranks: to insert a single item into a sorted list.
public func sortsBefore(_ a: FileItem, _ b: FileItem, by order: SortOrder) -> Bool {
    let ascending = order.ascending
    func directed<T: Comparable>(_ x: T, _ y: T) -> Int {
        if x == y { return 0 }
        return (x < y) == ascending ? -1 : 1
    }
    let aFolder = a.kind == .folder
    let bFolder = b.kind == .folder
    if aFolder != bFolder { return aFolder }

    let nameResult = compareNames(a, b, useKeys: NameKey.enabled)
    switch order.key {
    case .name:
        let result = ascending ? nameResult : reversed(nameResult)
        if result != .orderedSame { return result == .orderedAscending }
        if a.location != b.location { return a.location < b.location }
        return a.fileID < b.fileID
    case .modified, .location, .kind, .size:
        var result = 0
        switch order.key {
        case .modified: result = directed(a.modified, b.modified)
        case .location: result = directed(a.location, b.location)
        case .kind:
            if !aFolder {
                let x = FileKinds.name(for: a), y = FileKinds.name(for: b)
                result = directed(x.lowercased(), y.lowercased())
                if result == 0 { result = directed(x, y) }
            }
        case .size:
            if !aFolder {
                switch (a.size, b.size) {
                case let (x?, y?): result = directed(x, y)
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): break
                }
            }
        case .name: break
        }
        if result != 0 { return result < 0 }
        if nameResult != .orderedSame { return nameResult == .orderedAscending }
        if a.location != b.location { return a.location < b.location }
        return a.fileID < b.fileID
    }
}

private func reversed(_ result: ComparisonResult) -> ComparisonResult {
    switch result {
    case .orderedAscending: return .orderedDescending
    case .orderedDescending: return .orderedAscending
    case .orderedSame: return .orderedSame
    }
}

/// The natural name order of two items, as `nameRanks` ranks them.
private func compareNames(_ a: FileItem, _ b: FileItem, useKeys: Bool) -> ComparisonResult {
    if useKeys, let x = NameKey.make(a.displayName), let y = NameKey.make(b.displayName),
        let result = NameKey.compare(x, y) { return result }
    let result = a.displayName.localizedStandardCompare(b.displayName)
    if result != .orderedSame { return result }
    if a.name == b.name { return .orderedSame }
    return a.name < b.name ? .orderedAscending : .orderedDescending
}
