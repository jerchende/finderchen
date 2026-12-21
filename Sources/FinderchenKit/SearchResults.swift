import Foundation

/// The hits of a search: sorted like `sorted(_:by:)`, each key once. Keys and locations compare as `String`
/// (canonical equivalence), never by bytes: a location that came from a `URL` is decomposed, the scan's is not.
/// A hit is found by the key index, never by searching the order: for a few names the system order is not
/// transitive, and then "each key once" and "nothing lost" still hold, only the place may differ.
///
/// Cost of one change with `n` items and `m` hits: the hits are sorted (`m log m`, name keys made once per hit), each
/// finds its place by binary search with the name keys kept for every item (`m log n` comparisons, none of which
/// makes a key), and the items are copied once (`n`). Items of the touched folders are looked for only when a folder
/// or key of the change is present at all; a change that only adds new folders' hits does not look at the items.
struct SearchResults: Sendable {
    private(set) var items: [FileItem] = []
    /// `nameKey(of:)` of every item, in the order of `items`.
    private var nameKeys: [[UInt8]?] = []
    /// The key of every item.
    private(set) var keys: Set<String> = []
    /// How many items each location holds; a location without items has no entry.
    private var counts: [String: Int] = [:]
    /// Grows with every change of `items`.
    private(set) var version = 0

    init() {}

    /// Adds `hits`; one with the key of an item takes its place. Of equal keys among `hits` the last counts.
    mutating func merge(_ hits: [FileItem], by order: SortOrder) {
        replace(in: [], with: hits, by: order)
    }

    /// The items directly in `location` (not those of its subfolders) become `hits`.
    mutating func replace(in location: String, with hits: [FileItem], by order: SortOrder) {
        replace(in: [location], with: hits, by: order)
    }

    /// `replace(in:with:by:)` for many folders in one pass.
    mutating func replace(in locations: Set<String>, with hits: [FileItem], by order: SortOrder) {
        var incomingKeys = Set<String>()
        var unique: [FileItem] = []
        for hit in hits.reversed() where incomingKeys.insert(hit.key).inserted { unique.append(hit) }
        let incoming = FinderchenKit.sorted(unique, by: order)

        var keptItems = items
        var keptKeys = nameKeys
        var removed: [FileItem] = []
        let touched = locations.contains { counts[$0] != nil } || incomingKeys.contains { keys.contains($0) }
        if touched {
            let incomingLocations = Set(incoming.map(\.location))
            keptItems = []
            keptKeys = []
            keptItems.reserveCapacity(items.count)
            keptKeys.reserveCapacity(items.count)
            for index in items.indices {
                let item = items[index]
                if locations.contains(item.location)
                    || (incomingLocations.contains(item.location) && incomingKeys.contains(item.key)) {
                    removed.append(item)
                } else {
                    keptItems.append(item)
                    keptKeys.append(nameKeys[index])
                }
            }
        }
        if removed == incoming { return }

        var merged: [FileItem] = []
        var mergedKeys: [[UInt8]?] = []
        merged.reserveCapacity(keptItems.count + incoming.count)
        mergedKeys.reserveCapacity(keptItems.count + incoming.count)
        var start = 0
        for item in incoming {
            let key = nameKey(of: item)
            var low = start
            var high = keptItems.count
            while low < high {
                let middle = (low + high) / 2
                if sortsBefore(item, keptItems[middle], by: order, keyA: key, keyB: keptKeys[middle]) {
                    high = middle
                } else {
                    low = middle + 1
                }
            }
            merged.append(contentsOf: keptItems[start..<low])
            mergedKeys.append(contentsOf: keptKeys[start..<low])
            merged.append(item)
            mergedKeys.append(key)
            start = low
        }
        merged.append(contentsOf: keptItems[start...])
        mergedKeys.append(contentsOf: keptKeys[start...])

        for item in removed { forget(item) }
        for item in incoming { note(item) }
        items = merged
        nameKeys = mergedKeys
        version += 1
    }

    /// Removes the item `location` names and everything below it; "" is the start folder, so everything goes.
    mutating func remove(below location: String) {
        let base = Self.parts(location)
        let inside = locations(inside: base)
        let parent = base.dropLast().joined(separator: "/")
        let name = base.last
        removeAll { inside.contains($0.location) || ($0.location == parent && $0.name == name) }
    }

    /// Removes what lies in the folder `location` and below it, not the folder's own item (that one belongs to its
    /// parent).
    mutating func remove(inside location: String) {
        let inside = locations(inside: Self.parts(location))
        if inside.isEmpty { return }
        removeAll { inside.contains($0.location) }
    }

    /// The locations holding items that are `base` or below it.
    private func locations(inside base: [String]) -> Set<String> {
        Set(counts.keys.filter { Self.parts($0).starts(with: base) })
    }

    /// Keeps only the items directly in `locations`.
    mutating func keepOnly(in locations: Set<String>) {
        guard counts.keys.contains(where: { !locations.contains($0) }) else { return }
        removeAll { !locations.contains($0.location) }
    }

    mutating func resort(by order: SortOrder) {
        let resorted = FinderchenKit.sorted(items, by: order)
        guard resorted != items else { return }
        items = resorted
        nameKeys = resorted.map(nameKey(of:))
        version += 1
    }

    var count: Int { items.count }

    /// How many items lie directly in `locations`.
    func count(in locations: Set<String>) -> Int {
        locations.reduce(0) { $0 + (counts[$1] ?? 0) }
    }

    private mutating func removeAll(where gone: (FileItem) -> Bool) {
        var keptItems: [FileItem] = []
        var keptKeys: [[UInt8]?] = []
        keptItems.reserveCapacity(items.count)
        keptKeys.reserveCapacity(items.count)
        var removedAny = false
        for index in items.indices {
            let item = items[index]
            if gone(item) {
                forget(item)
                removedAny = true
            } else {
                keptItems.append(item)
                keptKeys.append(nameKeys[index])
            }
        }
        guard removedAny else { return }
        items = keptItems
        nameKeys = keptKeys
        version += 1
    }

    private mutating func note(_ item: FileItem) {
        keys.insert(item.key)
        counts[item.location, default: 0] += 1
    }

    private mutating func forget(_ item: FileItem) {
        keys.remove(item.key)
        if let count = counts[item.location], count > 1 {
            counts[item.location] = count - 1
        } else {
            counts[item.location] = nil
        }
    }

    /// The names of a location, split at every "/" scalar: a name that starts with a combining mark stays apart from
    /// the slash before it (as `Character`s the two would be one). "" has none.
    static func parts(_ location: String) -> [String] {
        if location.isEmpty { return [] }
        return location.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
    }
}
