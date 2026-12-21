import XCTest
@testable import FinderchenKit

final class SortFilterTests: XCTestCase {
    private func item(
        _ name: String, _ kind: FileItem.Kind = .file, size: Int64? = nil,
        modified: TimeInterval = 0, id: UInt64 = 0
    ) -> FileItem {
        FileItem(
            name: name, displayName: name, kind: kind, isSymlink: false, isHidden: false,
            size: kind == .file ? (size ?? 1) : nil, modified: Date(timeIntervalSince1970: modified),
            fileID: id)
    }

    private func names(_ items: [FileItem]) -> [String] { items.map(\.name) }

    func testFoldersAlwaysFirst() {
        let items = [
            item("b.txt", size: 5, modified: 5), item("zdir", .folder, modified: 1),
            item("a.pdf", size: 9, modified: 9), item("adir", .folder, modified: 8),
            item("pkg.app", .package, modified: 3),
        ]
        for key in [FinderchenKit.SortOrder.Key.name, .modified, .size, .kind] {
            for ascending in [true, false] {
                let result = sorted(items, by: SortOrder(key: key, ascending: ascending))
                XCTAssertEqual(
                    result.prefix(2).map(\.kind), [.folder, .folder], "\(key) \(ascending)")
            }
        }
    }

    func testNameOrderIsNatural() {
        let result = sorted([item("b"), item("Ä"), item("a10"), item("a2")], by: .byName)
        let expected = ["b", "Ä", "a10", "a2"].sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        XCTAssertEqual(names(result), expected)
        XCTAssertEqual(names(result).filter { $0.hasPrefix("a") }, ["a2", "a10"])
    }

    func testSizeOrder() {
        let items = [
            item("big", size: 100), item("zfolder", .folder), item("small", size: 1),
            item("pb.app", .package), item("afolder", .folder), item("pa.app", .package),
        ]
        XCTAssertEqual(
            names(sorted(items, by: SortOrder(key: .size, ascending: true))),
            ["afolder", "zfolder", "small", "big", "pa.app", "pb.app"])
        XCTAssertEqual(
            names(sorted(items, by: SortOrder(key: .size, ascending: false))),
            ["afolder", "zfolder", "big", "small", "pa.app", "pb.app"])
    }

    func testEqualValuesFallBackToName() {
        let items = [
            item("b", modified: 5, id: 1), item("a", modified: 5, id: 2), item("c", modified: 5, id: 3),
        ]
        XCTAssertEqual(names(sorted(items, by: .newestFirst)), ["a", "b", "c"])
        XCTAssertEqual(names(sorted(items, by: SortOrder(key: .kind, ascending: false))), ["a", "b", "c"])
    }

    func testToggled() {
        XCTAssertEqual(SortOrder.byName.toggled(.modified), SortOrder(key: .modified, ascending: false))
        XCTAssertEqual(SortOrder.byName.toggled(.size), SortOrder(key: .size, ascending: false))
        XCTAssertEqual(SortOrder.newestFirst.toggled(.name), SortOrder(key: .name, ascending: true))
        XCTAssertEqual(SortOrder.newestFirst.toggled(.kind), SortOrder(key: .kind, ascending: true))
        XCTAssertEqual(SortOrder.byName.toggled(.name), SortOrder(key: .name, ascending: false))
        XCTAssertEqual(SortOrder.newestFirst.toggled(.modified), SortOrder(key: .modified, ascending: true))
    }

    func testKindNames() {
        XCTAssertEqual(FileKinds.name(for: item("x", .folder)), "Ordner")
        XCTAssertEqual(FileKinds.name(for: item("noext")), "Dokument")
        XCTAssertEqual(FileKinds.name(for: item("a.qqqzzz")), "Dokument")
        XCTAssertNotEqual(FileKinds.name(for: item("a.pdf")), "Dokument")
        XCTAssertEqual(FileKinds.name(for: item("a.PDF")), FileKinds.name(for: item("b.pdf")))
        XCTAssertNotEqual(FileKinds.name(for: item("a.app", .package)), "Dokument")
    }

    func testFilter() {
        let composed = "\u{DC}ber"
        let decomposed = "U\u{308}ber"
        let items = [item("Abrechnung"), item(composed), item(decomposed), item("zzz")]
        XCTAssertEqual(FoldedNames(items).indexes(matching: "RECH"), [0])
        let folded = FoldedNames(Array(items[1...]))
        for query in ["u", "\u{FC}", "U\u{308}", "\u{DC}"] {
            XCTAssertEqual(folded.indexes(matching: query), [0, 1], query)
        }
        XCTAssertEqual(folded.indexes(matching: ""), [0, 1, 2])
        XCTAssertEqual(folded.indexes(matching: ".*"), [])

        let name = "Abrechnung"
        let range = matchRange(of: "rech", in: name)
        XCTAssertEqual(range.map { String(name[$0]) }, "rech")
        let dec = matchRange(of: "u", in: decomposed)
        XCTAssertEqual(dec.map { String(decomposed[$0]) }, "U\u{308}")
        XCTAssertEqual(dec?.lowerBound, decomposed.startIndex)
        XCTAssertNil(matchRange(of: "", in: name))
        XCTAssertNil(matchRange(of: "xyz", in: name))
    }

    /// Sanity bounds for a slow machine, five times what a fast one needs; not a benchmark.
    func testSpeedSanity() {
        var items: [FileItem] = []
        for i in 0..<10_000 {
            items.append(item("Datei \((i * 7919) % 10_000) \u{E4}bc.txt", id: UInt64(i)))
        }
        let folded = FoldedNames(items)
        var start = Date()
        _ = folded.indexes(matching: "abc 12")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)
        start = Date()
        _ = sorted(items, by: .byName)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
    }

    private func generatedItems(_ count: Int) -> [FileItem] {
        var generator = SystemRandomNumberGenerator()
        let parts = [
            "a", "A", "b", "B", "\u{E4}", "\u{C4}", "a\u{308}", "A\u{308}", "\u{DC}ber", "U\u{308}ber",
            "1", "2", "10", "100", "7", " ", "  ", "-", "_", ".", "(", "\u{1F600}",
            "\u{1F468}\u{200D}\u{1F469}", "z", "Z", "x y", "file", "File",
        ]
        return (0..<count).map { i in
            var name = ""
            for _ in 0..<Int.random(in: 1...4, using: &generator) {
                name += parts.randomElement(using: &generator)!
            }
            if i % 7 == 0 { name += ".txt" }
            // Every 25th item repeats the previous name to get equal names.
            if i % 25 == 24 { name = "dup" }
            let kind: FileItem.Kind = i % 5 == 0 ? .folder : (i % 11 == 0 ? .package : .file)
            return FileItem(
                name: name, displayName: name, kind: kind, isSymlink: false, isHidden: false,
                size: kind == .file ? Int64(i % 13) : nil,
                modified: Date(timeIntervalSince1970: TimeInterval(i % 9)), fileID: UInt64(i))
        }
    }

    /// Straightforward reference: compare strings directly, no precomputation.
    private func referenceNameSorted(_ items: [FileItem], ascending: Bool) -> [FileItem] {
        items.sorted { a, b in
            let aFolder = a.kind == .folder
            let bFolder = b.kind == .folder
            if aFolder != bFolder { return aFolder }
            var r = a.displayName.localizedStandardCompare(b.displayName)
            if r == .orderedSame && a.name != b.name { r = a.name < b.name ? .orderedAscending : .orderedDescending }
            if r != .orderedSame { return (r == .orderedAscending) == ascending }
            return a.fileID < b.fileID
        }
    }

    func testFastNameSortMatchesReference() {
        for count in [500, 3_000, 5_001] {
            let items = generatedItems(count)
            for ascending in [true, false] {
                let fast = sorted(items, by: SortOrder(key: .name, ascending: ascending))
                XCTAssertEqual(
                    fast.map(\.fileID), referenceNameSorted(items, ascending: ascending).map(\.fileID),
                    "count \(count) ascending \(ascending)")
            }
        }
    }

    func testOtherKeysFallBackToReferenceNameOrder() {
        let items = generatedItems(3_000)
        let reference = referenceNameSorted(items, ascending: true)
        let position = Dictionary(uniqueKeysWithValues: reference.enumerated().map { ($1.fileID, $0) })
        for key in [SortOrder.Key.modified, .size, .kind] {
            let result = sorted(items, by: SortOrder(key: key, ascending: true))
            for (a, b) in zip(result, result.dropFirst()) where a.kind == b.kind && a.modified == b.modified && a.size == b.size
                && key != .kind {
                XCTAssertLessThan(position[a.fileID]!, position[b.fileID]!, "\(key)")
            }
        }
    }

    /// Leading zeros plus case or accents, and "ß" vs "ss", make `localizedStandardCompare` intransitive, so only determinism is checkable.
    func testSharpSNamesSortDeterministically() {
        let items = (0..<3_000).map { i in
            item(["\u{DF}", "ss", "a\u{DF}1", "ass10", "Strasse", "Stra\u{DF}e"][i % 6] + "\(i % 17)", id: UInt64(i))
        }
        let first = sorted(items, by: .byName)
        XCTAssertEqual(first.map(\.fileID), sorted(items, by: .byName).map(\.fileID))
        XCTAssertEqual(Set(first.map(\.fileID)).count, items.count)
    }

    private func hardItems(names: [String], count: Int) -> [FileItem] {
        var generator = SystemRandomNumberGenerator()
        let extensions = ["", ".txt", ".pdf", ".png", ".swift", ".zip", ".TXT", ".unknownext"]
        let locations = ["", "a", "a/b", "Ü", "z/y/x", "b", "B"]
        return (0..<count).map { index in
            let kind: FileItem.Kind = [.file, .file, .file, .folder, .package].randomElement(using: &generator)!
            var entry = item(
                names.randomElement(using: &generator)! + extensions.randomElement(using: &generator)!, kind,
                size: [nil, 0, 1, 1, 5].randomElement(using: &generator) ?? nil,
                modified: TimeInterval(Int.random(in: 0..<4, using: &generator)), id: UInt64(index))
            if kind != .file { entry.size = nil }
            entry.location = locations.randomElement(using: &generator)!
            return entry
        }
    }

    private func insertingOneByOne(_ items: [FileItem], by order: FinderchenKit.SortOrder) -> [FileItem] {
        var merged: [FileItem] = []
        for entry in items {
            let position = merged.firstIndex { sortsBefore(entry, $0, by: order) } ?? merged.count
            merged.insert(entry, at: position)
        }
        return merged
    }

    /// Task 3 merges hits one by one with `sortsBefore` and relies on it giving the order of `sorted`.
    func testMergingEqualsSorting() {
        let names = [
            "Müller", "Muller", "Mu\u{0308}ller", "MÜLLER", "a", "A", "b10", "b9", "b09", "b009", "a01", "a1",
            "Ärger", "Arger", "résumé", "Resume", "x.y", "Zeta", "12", "1", "012", "_x", "-x", "(x)",
        ]
        for key in [FinderchenKit.SortOrder.Key.name, .modified, .size, .kind, .location] {
            for ascending in [true, false] {
                let order = FinderchenKit.SortOrder(key: key, ascending: ascending)
                let items = hardItems(names: names, count: 600)
                XCTAssertEqual(insertingOneByOne(items, by: order), sorted(items, by: order), "\(key) \(ascending)")
                XCTAssertEqual(
                    insertingOneByOne(items, by: order), sorted(items, by: order, useKeys: false),
                    "no keys \(key) \(ascending)")
            }
        }
    }

    /// "ß" vs "ss" and leading zeros plus case make `localizedStandardCompare` intransitive: the name order is not
    /// a total order, so what insertion gives may depend on the insertion order. What stays true and is pinned here:
    /// `sortsBefore` is antisymmetric for different items and `sorted` is deterministic.
    func testSharpSNamesStayAntisymmetric() {
        let names = ["\u{DF}", "ss", "a\u{DF}1", "ass10", "Strasse", "Stra\u{DF}e", "A01", "a1"]
        let items = hardItems(names: names, count: 120)
        for key in [FinderchenKit.SortOrder.Key.name, .kind, .location] {
            let order = FinderchenKit.SortOrder(key: key, ascending: true)
            XCTAssertEqual(sorted(items, by: order), sorted(items, by: order))
            for a in items.prefix(40) {
                for b in items.suffix(40) where a.fileID != b.fileID {
                    XCTAssertNotEqual(sortsBefore(a, b, by: order), sortsBefore(b, a, by: order))
                }
            }
        }
    }

    func testLocationBreaksTiesOfEqualNames() {
        var a = item("same", id: 2), b = item("same", id: 1)
        a.location = "a"
        b.location = "b"
        XCTAssertEqual(sorted([b, a], by: .byName).map(\.location), ["a", "b"])
        XCTAssertTrue(sortsBefore(a, b, by: .byName))
        XCTAssertEqual(SortOrder.Key.location.rawValue, "location")
    }

    func testQueryMatchesLikeTheFilter() {
        let query = NameQuery("muller")
        for name in ["Müller.txt", "Mu\u{0308}ller.txt", "MÜLLER", "my muller"] {
            XCTAssertTrue(query.matches(item(name)), name)
        }
        XCTAssertFalse(query.matches(item("Miller")))
        XCTAssertTrue(NameQuery("").isEmpty)
        XCTAssertFalse(query.isEmpty)
        XCTAssertFalse(NameQuery("").matches(item("a")))

        let pool = ["Müller", "Mu\u{0308}ller", "MÜLLER", "Muller", "mull", "ller", "Ärger", "arger", "x.txt", "X.TXT", "résumé", "Resume"]
        let items = (0..<200).map { index in item(pool[index % pool.count] + String(index % 7), id: UInt64(index)) }
        let folded = FoldedNames(items)
        for text in ["muller", "ARGER", "x.t", "resume", "ll", "6", "zzz"] {
            let expected = Set(folded.indexes(matching: text))
            let actual = Set(items.indices.filter { NameQuery(text).matches(items[$0]) })
            XCTAssertEqual(actual, expected, text)
            XCTAssertFalse(expected.isEmpty && text != "zzz", text)
        }
    }
}

final class NameKeyTests: XCTestCase {
    func testKeyOrderAgreesWithSystemOrder() {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array(" _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$0123456789abcAB\u{E4}\u{C4}\u{F6}\u{DC}\u{E9}\u{F1}")
        let combining = "\u{308}"
        func randomName() -> String {
            var text = ""
            for _ in 0..<Int.random(in: 0...6, using: &generator) {
                text.append(alphabet.randomElement(using: &generator)!)
                if Int.random(in: 0..<12, using: &generator) == 0 { text += combining }
            }
            return text
        }
        var decided = 0
        for _ in 0..<300_000 {
            let a = randomName(), b = randomName()
            guard let x = NameKey.make(a), let y = NameKey.make(b),
                let result = NameKey.compare(x, y)
            else { continue }
            decided += 1
            XCTAssertEqual(result, a.localizedStandardCompare(b), "\(a) | \(b)")
            if result != a.localizedStandardCompare(b) { return }
        }
        XCTAssertGreaterThan(decided, 100_000)
    }

    func testKeysAreEnabledOnlyWhereTheLanguageAgrees() {
        // The tests run in a German or English locale.
        XCTAssertTrue(NameKey.keysAgree { $0.localizedStandardCompare($1) })
        // Behaves like Swedish: words starting with a dotted letter sort after z.
        XCTAssertFalse(NameKey.keysAgree { a, b in
            func rank(_ s: String) -> String {
                s.hasPrefix("\u{E4}") ? "zzz" + s : s
            }
            return rank(a).localizedStandardCompare(rank(b))
        })
    }

    func testSpanishLikeComparisonDisablesKeys() {
        // Behaves like Spanish: n-tilde sorts after every word with n.
        XCTAssertFalse(NameKey.keysAgree { a, b in
            func rank(_ s: String) -> String {
                s.replacingOccurrences(of: "\u{F1}", with: "n\u{10FFFF}")
                    .replacingOccurrences(of: "\u{D1}", with: "N\u{10FFFF}")
            }
            return rank(a).localizedStandardCompare(rank(b))
        })
    }

    /// A sanity bound for a slow machine, five times what a fast one needs.
    func testCanaryCheckIsCheap() {
        let start = Date()
        _ = NameKey.keysAgree { $0.localizedStandardCompare($1) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
    }

    func testDisabledKeysGiveSystemOrder() {
        let names = ["\u{E4}b", "zz", "\u{D6}l", "Oz", "a10", "a2", "B", "b", "x.txt", "x1.txt"]
        let items = names.enumerated().map { index, name in
            FileItem(
                name: name, displayName: name, kind: .file, isSymlink: false, isHidden: false,
                size: 1, modified: Date(timeIntervalSince1970: 0), fileID: UInt64(index))
        }
        let result = sorted(items, by: .byName, useKeys: false)
        let expected = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        XCTAssertEqual(result.map(\.name), expected)
        XCTAssertEqual(
            sorted(items, by: SortOrder(key: .name, ascending: false), useKeys: false).map(\.name),
            Array(expected.reversed()))
    }
}
