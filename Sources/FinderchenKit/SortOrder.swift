import Foundation

public struct SortOrder: Codable, Equatable, Sendable {
    public enum Key: String, Codable, Sendable {
        /// `location` orders by code points (`String <`), not like names.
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

/// The natural name order of two items; `keyA`/`keyB` are their `NameKey`s when known. The one definition of it:
/// ranks and `sortsBefore` both go through here.
private func compareNames(
    _ a: FileItem, _ b: FileItem, keyA: [UInt8]?, keyB: [UInt8]?
) -> ComparisonResult {
    if let x = keyA, let y = keyB, let result = NameKey.compare(x, y) { return result }
    let result = a.displayName.localizedStandardCompare(b.displayName)
    if result != .orderedSame { return result }
    if a.name == b.name { return .orderedSame }
    return a.name < b.name ? .orderedAscending : .orderedDescending
}

/// The one definition of the order of two items for `order`, given how their names compare (natural direction) and,
/// only when the kind decides, their kind names. Folders first; equal by the key: name, then `location`, then file ID.
private func itemsBefore(
    _ a: FileItem, _ b: FileItem, by order: SortOrder, names: ComparisonResult,
    kinds: () -> (a: String, b: String)
) -> Bool {
    let ascending = order.ascending
    func directed<T: Comparable>(_ x: T, _ y: T) -> Int {
        if x == y { return 0 }
        return (x < y) == ascending ? -1 : 1
    }
    let aFolder = a.kind == .folder
    if aFolder != (b.kind == .folder) { return aFolder }
    var result = 0
    switch order.key {
    case .name:
        // Descending names reverse the order, equal names keep location and file ID order.
        switch names {
        case .orderedSame: break
        case .orderedAscending: return ascending
        case .orderedDescending: return !ascending
        }
    case .modified:
        result = directed(a.modified, b.modified)
    case .location:
        result = directed(a.location, b.location)
    case .kind:
        if !aFolder {
            let (x, y) = kinds()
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
    }
    if result != 0 { return result < 0 }
    if order.key != .name, names != .orderedSame { return names == .orderedAscending }
    if a.location != b.location { return a.location < b.location }
    return a.fileID < b.fileID
}

/// Position of every item in the natural name order (items that are equal by name share a
/// rank). Cheap byte keys decide most comparisons; the system comparison settles the rest.
func nameRanks(_ items: [FileItem], useKeys: Bool = NameKey.enabled) -> [Int32] {
    let count = items.count
    let keys = items.map { useKeys ? NameKey.make($0.displayName) : nil }

    var order = Array(0..<Int32(count))
    func compare(_ a: Int32, _ b: Int32) -> ComparisonResult {
        let i = Int(a), j = Int(b)
        return compareNames(items[i], items[j], keyA: keys[i], keyB: keys[j])
    }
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
    let ranks = nameRanks(items, useKeys: useKeys)
    let kindNames: [String] = order.key == .kind ? items.map { FileKinds.name(for: $0) } : []

    var indexes = Array(0..<Int32(items.count))
    indexes.sort { a, b in
        let i = Int(a), j = Int(b)
        let names: ComparisonResult = ranks[i] == ranks[j] ? .orderedSame
            : (ranks[i] < ranks[j] ? .orderedAscending : .orderedDescending)
        return itemsBefore(items[i], items[j], by: order, names: names) { (kindNames[i], kindNames[j]) }
    }
    return indexes.map { items[Int($0)] }
}

/// `sorted(_:by:)` for one pair, without ranks: to insert a single item into a sorted list. Same definition
/// (`itemsBefore`), so inserting one by one gives the order of `sorted` as long as the name order is transitive
/// (it is not for every pair of names, see `testSharpSNamesSortDeterministically`).
public func sortsBefore(_ a: FileItem, _ b: FileItem, by order: SortOrder) -> Bool {
    sortsBefore(a, b, by: order, keyA: nameKey(of: a), keyB: nameKey(of: b))
}

/// The `NameKey` `sortsBefore` uses for an item; `nil` when it has none or keys are off.
func nameKey(of item: FileItem) -> [UInt8]? {
    NameKey.enabled ? NameKey.make(item.displayName) : nil
}

/// `sortsBefore` with both name keys made beforehand by `nameKey(of:)`: for many comparisons against the same items.
func sortsBefore(_ a: FileItem, _ b: FileItem, by order: SortOrder, keyA: [UInt8]?, keyB: [UInt8]?) -> Bool {
    let names = compareNames(a, b, keyA: keyA, keyB: keyB)
    return itemsBefore(a, b, by: order, names: names) { (FileKinds.name(for: a), FileKinds.name(for: b)) }
}
