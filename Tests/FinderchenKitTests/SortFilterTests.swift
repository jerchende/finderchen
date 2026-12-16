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
        for key in [SortOrder.Key.name, .modified, .size, .kind] {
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

    func testSpeedSanity() {
        var items: [FileItem] = []
        for i in 0..<10_000 {
            items.append(item("Datei \((i * 7919) % 10_000) \u{E4}bc.txt", id: UInt64(i)))
        }
        let folded = FoldedNames(items)
        var start = Date()
        _ = folded.indexes(matching: "abc 12")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05)
        start = Date()
        _ = sorted(items, by: .byName)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
    }
}
