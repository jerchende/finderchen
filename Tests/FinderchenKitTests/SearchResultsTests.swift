import Foundation
import XCTest

@testable import FinderchenKit

final class SearchResultsTests: XCTestCase {
    private func hit(
        _ key: String, folder: Bool = false, modified: TimeInterval = 0, size: Int64 = 1, fileID: UInt64 = 1
    ) -> FileItem {
        var parts = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let name = parts.removeLast()
        return FileItem(
            name: name, displayName: name, kind: folder ? .folder : .file, isSymlink: false, isHidden: false,
            size: folder ? nil : size, modified: Date(timeIntervalSince1970: modified), fileID: fileID,
            location: parts.joined(separator: "/"))
    }

    private func keys(_ results: SearchResults) -> [String] { results.items.map(\.key) }

    /// Ordinary names in many folders, merged in batches of every size, give exactly the order of `sorted(_:by:)`.
    func testMergeKeepsTheOrderOfSortedAndReplacesEqualKeys() {
        var generator = SeededGenerator(seed: 7)
        let words = ["alpha", "Beta", "gamma", "delta 2", "delta 10", "Äpfel", "zeta", "eta", "theta", "iota"]
        var all: [FileItem] = []
        for index in 0..<400 {
            let folder = ["", "a", "a/b", "ab", "c/d/e"][index % 5]
            let word = words[Int.random(in: 0..<words.count, using: &generator)]
            let name = "\(word) \(index)" + (index % 3 == 0 ? "" : ".txt")
            all.append(hit(
                folder.isEmpty ? name : folder + "/" + name, folder: index % 7 == 0,
                modified: Double(Int.random(in: 0..<50, using: &generator)),
                size: Int64(Int.random(in: 0..<50, using: &generator)), fileID: UInt64(index)))
        }
        let orders: [FinderchenKit.SortOrder] = [
            .byName, .newestFirst, FinderchenKit.SortOrder(key: .name, ascending: false), FinderchenKit.SortOrder(key: .size, ascending: false),
            FinderchenKit.SortOrder(key: .kind, ascending: true), FinderchenKit.SortOrder(key: .location, ascending: true),
            FinderchenKit.SortOrder(key: .location, ascending: false),
        ]
        for order in orders {
            var results = SearchResults()
            var rest = all.shuffled(using: &generator)
            while !rest.isEmpty {
                let size = min(rest.count, Int.random(in: 1...60, using: &generator))
                results.merge(Array(rest.prefix(size)), by: order)
                rest.removeFirst(size)
            }
            XCTAssertEqual(keys(results), sorted(all, by: order).map(\.key), "order \(order)")
        }

        var results = SearchResults()
        results.merge([hit("a/x.txt", fileID: 1), hit("a/y.txt", fileID: 2)], by: .byName)
        results.merge([hit("a/x.txt", fileID: 9)], by: .byName)
        XCTAssertEqual(keys(results), ["a/x.txt", "a/y.txt"])
        XCTAssertEqual(results.items.map(\.fileID), [9, 2], "the new item took the place of the old one")
        results.merge([hit("a/z.txt", fileID: 3), hit("a/z.txt", fileID: 4)], by: .byName)
        XCTAssertEqual(keys(results), ["a/x.txt", "a/y.txt", "a/z.txt"], "a key twice in one batch counts once")
        XCTAssertEqual(results.items.last?.fileID, 4)
        XCTAssertEqual(results.keys, ["a/x.txt", "a/y.txt", "a/z.txt"])
    }

    /// A location in composed and in decomposed form is one place: the key stays once.
    func testEqualKeysInBothUnicodeFormsAreOneKey() {
        let composed = "\u{00DC}ber"
        let decomposed = "U\u{0308}ber"
        var results = SearchResults()
        results.merge([hit(composed + "/x.txt", fileID: 1)], by: .byName)
        results.merge([hit(decomposed + "/x.txt", fileID: 2)], by: .byName)
        XCTAssertEqual(results.items.map(\.fileID), [2])
        results.replace(in: decomposed, with: [], by: .byName)
        XCTAssertTrue(results.items.isEmpty)
        XCTAssertTrue(results.keys.isEmpty)
    }

    func testReplaceTouchesOnlyThatFolder() {
        var results = SearchResults()
        results.merge(
            [hit("a/old.txt"), hit("a/b/deep.txt"), hit("ab/next.txt"), hit("a", folder: true), hit("top.txt")],
            by: .byName)
        results.replace(in: "a", with: [hit("a/new.txt")], by: .byName)
        XCTAssertEqual(keys(results), ["a", "a/b/deep.txt", "a/new.txt", "ab/next.txt", "top.txt"])
        XCTAssertEqual(keys(results), sorted(results.items, by: .byName).map(\.key))
    }

    func testRemoveBelowTakesTheFolderAndItsContentsOnly() {
        var results = SearchResults()
        results.merge(
            [hit("a", folder: true), hit("a/x.txt"), hit("a/b/y.txt"), hit("ab", folder: true), hit("ab/z.txt")],
            by: .byName)
        results.remove(below: "a")
        XCTAssertEqual(keys(results), ["ab", "ab/z.txt"])
        XCTAssertEqual(results.keys, ["ab", "ab/z.txt"])
    }

    func testResortFollowsTheNewOrder() {
        var results = SearchResults()
        let items = [hit("b/1.txt", modified: 3), hit("a/2.txt", modified: 1), hit("3.txt", modified: 2)]
        results.merge(items, by: .byName)
        results.resort(by: .newestFirst)
        XCTAssertEqual(keys(results), sorted(items, by: .newestFirst).map(\.key))
        results.merge([hit("c/4.txt", modified: 5)], by: .newestFirst)
        XCTAssertEqual(keys(results), ["c/4.txt", "b/1.txt", "3.txt", "a/2.txt"])
    }
}

/// A reproducible source of random numbers (SplitMix64).
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
