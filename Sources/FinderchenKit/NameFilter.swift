import Foundation

/// Case and diacritic insensitive, as UTF-8 bytes. ASCII takes a fast path.
private func foldedBytes(_ text: String) -> [UInt8] {
    var ascii = true
    for byte in text.utf8 where byte >= 0x80 { ascii = false; break }
    if ascii {
        return text.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
    }
    return Array(fold(text).utf8)
}

private func fold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        .precomposedStringWithCanonicalMapping
}

private func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
    let n = needle.count
    let h = haystack.count
    if n == 0 { return 0 }
    if n > h { return nil }
    let first = needle[0]
    return haystack.withUnsafeBufferPointer { hay in
        needle.withUnsafeBufferPointer { ndl in
            var i = 0
            let last = h - n
            while i <= last {
                if hay[i] == first {
                    var j = 1
                    while j < n && hay[i + j] == ndl[j] { j += 1 }
                    if j == n { return i }
                }
                i += 1
            }
            return nil
        }
    }
}

/// Folded display names, prepared once per folder so each key press is a cheap scan.
public struct FoldedNames: Sendable {
    private let names: [[UInt8]]

    public init(_ items: [FileItem]) {
        names = items.map { foldedBytes($0.displayName) }
    }

    /// Indexes of the items whose name contains `query`; all of them for an empty query.
    public func indexes(matching query: String) -> [Int] {
        if query.isEmpty { return Array(names.indices) }
        let needle = foldedBytes(query)
        if needle.isEmpty { return Array(names.indices) }
        var result: [Int] = []
        for index in names.indices where find(needle, in: names[index]) != nil {
            result.append(index)
        }
        return result
    }
}

/// The rule of the filter for one item at a time (the search): the same folding as `FoldedNames`, on the display name.
public struct NameQuery: Sendable {
    private let needle: [UInt8]

    public init(_ text: String) { needle = foldedBytes(text) }

    public var isEmpty: Bool { needle.isEmpty }

    public func matches(_ item: FileItem) -> Bool {
        if needle.isEmpty { return false }
        return find(needle, in: foldedBytes(item.displayName)) != nil
    }
}

/// Range of the first hit in the original name, widened to whole characters.
public func matchRange(of query: String, in name: String) -> Range<String.Index>? {
    if query.isEmpty { return nil }
    let needle = foldedBytes(query)
    if needle.isEmpty { return nil }
    var folded: [UInt8] = []
    var starts: [(offset: Int, index: String.Index)] = []
    var index = name.startIndex
    while index < name.endIndex {
        let next = name.index(after: index)
        starts.append((folded.count, index))
        folded.append(contentsOf: foldedBytes(String(name[index..<next])))
        index = next
    }
    guard let hit = find(needle, in: folded) else { return nil }
    let end = hit + needle.count
    guard let first = starts.last(where: { $0.offset <= hit }) else { return nil }
    let upper = starts.first(where: { $0.offset >= end })?.index ?? name.endIndex
    return first.index..<upper
}
