import Darwin
import XCTest

@testable import FinderchenKit

/// What is refused before the first byte is written (Review Focus 1), and what a plan holds. Every archive goes
/// through a file and `ZipDirectory.read`, as in the app.
final class ArchivePlanTests: XCTestCase {
    private typealias Hostile = HostileArchives
    private typealias Reason = ArchiveRefusal.Reason

    private func plan(_ entries: [ZipBuilder.Entry], free: Int64? = nil) throws -> ArchivePlan {
        let temp = try TempFolder()
        let directory = try archiveFile(Hostile.bytes(entries), in: temp.url).archive.directory()
        XCTAssertEqual(directory.entries.map(\.rawName), entries.map(\.name), "the archive holds the names of the test")
        return try ArchivePlan.make(directory, free: free)
    }

    private func reason(_ entries: [ZipBuilder.Entry], free: Int64? = nil) throws -> Reason? {
        do {
            _ = try plan(entries, free: free)
            return nil
        } catch let reason as Reason {
            return reason
        }
    }

    private func directory(_ entries: [ZipEntry]) -> ZipDirectory { ZipDirectory(entries: entries) }

    // MARK: - Names

    func testUnsafeNames() throws {
        let names = [
            "../x", "a/../../x", "a/..", "..", "./x", "a/./x", ".", "/abs/x", "a//b", "/", "//", "", "a\0b", "a/\0", "../",
            // The way to a resource fork: created by name, but out of reach of every path.
            "a/..namedfork/rsrc", "..namedfork/rsrc", "a/..namedfork", "a/..NamedFork/x", "..namedfork/",
            // One Character for Swift, a "/" for everybody else.
            "../\u{301}x", "a/../\u{301}x",
        ]
        for name in names {
            var shown = Array(name.utf8)
            while shown.last == 0x2F { shown.removeLast() }
            let refused = try reason([Hostile.file("gut.txt"), Hostile.file(raw: Array(name.utf8))])
            guard case .unsafeName(let path)? = refused else {
                XCTFail("\(name.debugDescription): \(String(describing: refused))")
                continue
            }
            XCTAssertEqual(Array(path.utf8), shown, name.debugDescription)
        }
        // Also where it would not be written, and before an encrypted entry sends the archive elsewhere.
        XCTAssertEqual(try reason([Hostile.file("gut.txt"), Hostile.file("__MACOSX/../x")]), .unsafeName("__MACOSX/../x"))
        var encrypted = Hostile.file("geheim.txt")
        encrypted.flags = 1
        XCTAssertEqual(try reason([encrypted, Hostile.file("../x")]), .unsafeName("../x"))
    }

    func testOrdinaryNames() throws {
        let names = ["..\\x", "C:\\x\\y", "...", ".versteckt", "a..", "Zeile\nUmbruch", "a:b", "..x/y..", "rsrc", "..namedforks/rsrc", ".vol/1"]
        XCTAssertEqual(try plan(names.map { Hostile.file($0) }).items.filter { $0.entry != nil }.map { $0.components.joined(separator: "/") }, names)
    }

    func testPathsBeyondTheSystemsLimit() throws {
        let tenThousand = String(repeating: "a/", count: 10_000) + "x"
        XCTAssertEqual(try reason([Hostile.file(tenThousand)]), .nameTooLong(tenThousand))
        XCTAssertEqual(try reason([Hostile.file(String(repeating: "a", count: 1024))]), .nameTooLong(String(repeating: "a", count: 1024)))
        XCTAssertEqual(try plan([Hostile.file(String(repeating: "a/", count: 511) + "x")]).items.count, 512)
    }

    /// A few long paths stand for far more folders than the archive has entries.
    func testTooManyParts() throws {
        let entries = (0..<100).map { index in
            let path = "d\(index)/" + String(repeating: "a/", count: 100) + "x"
            return ZipEntry(
                path: path, rawName: Array(path.utf8), kind: .file, mode: nil, modified: Hostile.date, method: 0, flags: 0,
                crc: 0, compressedSize: 0, size: 0, localHeaderOffset: 0)
        }
        XCTAssertThrowsError(try ArchivePlan.make(directory(entries), free: nil, maxParts: 10_000)) {
            XCTAssertEqual($0 as? Reason, .tooManyEntries)
        }
        XCTAssertThrowsError(try ArchivePlan.make(directory(entries), free: nil, maxParts: 1 << 24, maxFolders: 10_000)) {
            XCTAssertEqual($0 as? Reason, .tooManyEntries, "100 times 101 folders that are no entries")
        }
        XCTAssertEqual(try ArchivePlan.make(directory(entries), free: nil).items.count, 100 * 102)
    }

    /// The parts of a path are kept once, however many folders follow from it.
    func testFoldersOfAPathShareItsParts() throws {
        let plan = try plan([Hostile.file(String(repeating: "a/", count: 100) + "x")])
        let places = Set(plan.items.map { $0.components.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) } })
        XCTAssertEqual(plan.items.count, 101)
        XCTAssertEqual(places.count, 1)
    }

    func testCancel() throws {
        let control = OperationControl()
        control.cancel()
        let entry = ZipEntry(
            path: "a", rawName: [0x61], kind: .file, mode: nil, modified: Hostile.date, method: 0, flags: 0, crc: 0,
            compressedSize: 0, size: 0, localHeaderOffset: 0)
        XCTAssertThrowsError(try ArchivePlan.make(directory([entry]), free: nil, control: control)) {
            XCTAssertTrue($0 is Cancelled, "\($0)")
        }
        XCTAssertNoThrow(try ArchivePlan.make(directory([entry]), free: nil, control: OperationControl()))
    }

    // MARK: - Entries against each other

    func testPathThroughLink() throws {
        let file = Hostile.file("l/x")
        for link in [Hostile.link("l", to: "ziel"), Hostile.link("l", to: "/nirgendwo/ordner"), Hostile.link("l", to: "..")] {
            XCTAssertEqual(try reason([link, file]), .throughLink("l/x"))
            XCTAssertEqual(try reason([file, link]), .throughLink("l/x"))
        }
        XCTAssertEqual(try reason([Hostile.link("a/l", to: ".."), Hostile.file("a/l/b/x")]), .throughLink("a/l/b/x"))
        // The same name for the volume is the same link.
        XCTAssertEqual(try reason([Hostile.link("L", to: ".."), file]), .throughLink("l/x"))
        XCTAssertEqual(try reason([file, Hostile.link("L", to: "..")]), .throughLink("l/x"))
        XCTAssertEqual(try reason([Hostile.link("Stra\u{DF}e", to: ".."), Hostile.file("STRASSE/x")]), .throughLink("STRASSE/x"))
        // A link's own name as a folder entry.
        XCTAssertEqual(try reason([Hostile.link("l", to: ".."), Hostile.folder("l/")]), .sameName("l", "l"))
        XCTAssertEqual(try reason([Hostile.folder("l/"), Hostile.link("l", to: "..")]), .sameName("l", "l"))
    }

    func testSameName() throws {
        XCTAssertEqual(try reason([Hostile.file("d.txt"), Hostile.file("d.txt")]), .sameName("d.txt", "d.txt"))
        XCTAssertEqual(try reason([Hostile.file("A.txt"), Hostile.file("a.txt")]), .sameName("A.txt", "a.txt"))
        XCTAssertEqual(try reason([Hostile.link("l", to: "a"), Hostile.link("l", to: "b")]), .sameName("l", "l"))
        XCTAssertEqual(try reason([Hostile.file("l"), Hostile.link("L", to: "b")]), .sameName("l", "L"))

        guard case .sameName(let first, let second)? = try reason([Hostile.file("o/M\u{FC}ller"), Hostile.file("o/Mu\u{308}ller")]) else {
            return XCTFail("NFC and NFD")
        }
        XCTAssertEqual(Array(first.utf8), Array("o/M\u{FC}ller".utf8))
        XCTAssertEqual(Array(second.utf8), Array("o/Mu\u{308}ller".utf8))
    }

    /// Two spellings of one folder would merge on one volume and not on another; one spelling is ordinary.
    func testFolders() throws {
        XCTAssertEqual(try reason([Hostile.file("Fotos/a"), Hostile.file("fotos/b")]), .sameName("Fotos", "fotos"))
        XCTAssertEqual(try reason([Hostile.folder("o/Fotos/"), Hostile.folder("o/FOTOS/")]), .sameName("o/Fotos", "o/FOTOS"))
        let plan = try plan([
            Hostile.file("o/u/a"), Hostile.folder("o/", mode: 0o040700), Hostile.folder("o/", mode: 0o040711), Hostile.folder("o/u/"),
            Hostile.file("o/u/b"),
        ])
        XCTAssertEqual(plan.items.map(\.components), [["o"], ["o", "u"], ["o", "u", "a"], ["o", "u", "b"]])
        XCTAssertEqual(plan.items[0].entry?.mode, 0o700, "the first entry of a folder counts")
        XCTAssertNotNil(plan.items[1].entry)
    }

    func testFileAndFolder() throws {
        XCTAssertEqual(try reason([Hostile.file("x"), Hostile.file("x/y")]), .fileAndFolder("x"))
        XCTAssertEqual(try reason([Hostile.file("x/y"), Hostile.file("x")]), .fileAndFolder("x"))
        XCTAssertEqual(try reason([Hostile.file("o/x"), Hostile.folder("o/X/")]), .fileAndFolder("o/x"))
    }

    /// The key joins exactly what the volume joins, also where Swift's `lowercased()` sees two names.
    func testKeyAgreesWithTheVolume() throws {
        let temp = try TempFolder()
        guard pathconf(temp.url.path, _PC_CASE_SENSITIVE) == 0 else { throw XCTSkip("case-sensitive volume") }
        for (index, pair) in OddNames.pairs.enumerated() {
            let folder = try temp.folder("\(index)")
            let first = openat(AT_FDCWD, folder.path + "/" + pair.first, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            XCTAssertGreaterThanOrEqual(first, 0)
            close(first)
            var info = stat()
            let isSame = lstat(folder.path + "/" + pair.second, &info) == 0
            XCTAssertEqual(isSame, pair.isSame, "the volume on \(pair)")
            XCTAssertEqual(NameFolding.key(pair.first) == NameFolding.key(pair.second), isSame, "the key of \(pair)")
            XCTAssertEqual(
                try reason([Hostile.file(pair.first), Hostile.file(pair.second)]),
                isSame ? .sameName(pair.first, pair.second) : nil, "\(pair)")
        }
    }

    // MARK: - Contents

    func testWhatCannotBeUnpacked() throws {
        var encrypted = Hostile.file("a")
        encrypted.flags = 1
        XCTAssertEqual(try reason([encrypted]), .encrypted)
        var bzip2 = Hostile.file("a")
        bzip2.method = 12
        XCTAssertEqual(try reason([bzip2]), .unsupportedMethod)

        // Contradictions the reader does not judge.
        XCTAssertEqual(try reason([Hostile.link("l", to: "")]), .damaged)
        XCTAssertEqual(try reason([Hostile.link("l", to: String(repeating: "a", count: 1024))]), .damaged)
        XCTAssertNil(try reason([Hostile.link("l", to: String(repeating: "a", count: 1023))]))
        var full = Hostile.file("ordner/")
        full.external = 0o040755 << 16
        XCTAssertEqual(try reason([full]), .damaged, "a folder with data")
        XCTAssertEqual(try reason([Hostile.folder("ordner/"), full]), .damaged, "also when the folder is known")
    }

    func testEmpty() throws {
        XCTAssertEqual(try reason([]), .empty)
        XCTAssertEqual(try reason([Hostile.folder("__MACOSX/"), Hostile.file("__MACOSX/._a")]), .empty)
    }

    func testDamageOfTheReader() {
        XCTAssertEqual(Reason(.tooManyEntries), .tooManyEntries)
        for damage in [ZipDamage.noDirectory, .truncated, .badHeader, .badData] { XCTAssertEqual(Reason(damage), .damaged) }
    }

    func testSpace() throws {
        let entries = [Hostile.file("a", "12345"), Hostile.file("b", "1234567"), Hostile.link("l", to: "abc"), Hostile.folder("o/")]
        let needed = 15 + 4 * ArchivePlan.bytesPerItem
        XCTAssertEqual(try plan(entries, free: needed).totalBytes, 15)
        XCTAssertEqual(try reason(entries, free: needed - 1), .needsSpace(needed, free: needed - 1))
        XCTAssertEqual(try reason(entries, free: 0), .needsSpace(needed, free: 0))
        XCTAssertNil(try reason(entries, free: nil))
    }

    /// Sizes that no sum holds: refused, no trap.
    func testMadeUpSizes() throws {
        func file(_ name: String, _ size: UInt64) -> ZipEntry {
            ZipEntry(
                path: name, rawName: Array(name.utf8), kind: .file, mode: nil, modified: Hostile.date, method: 8, flags: 0,
                crc: 0, compressedSize: 2, size: size, localHeaderOffset: 0)
        }
        for sizes in [[UInt64.max], [UInt64(Int64.max) + 1], [UInt64(Int64.max), 1], [UInt64(Int64.max), UInt64.max]] {
            let entries = sizes.enumerated().map { file("\($0.offset)", $0.element) }
            XCTAssertThrowsError(try ArchivePlan.make(directory(entries), free: 1)) { XCTAssertEqual($0 as? Reason, .damaged) }
        }
        XCTAssertThrowsError(try ArchivePlan.make(directory([file("a", UInt64(Int64.max))]), free: .max)) {
            XCTAssertEqual($0 as? Reason, .needsSpace(.max, free: .max))
        }
    }

    // MARK: - The plan

    func testTopLevel() throws {
        let one = try plan([Hostile.file("Ordner/a"), Hostile.file("Ordner/b"), Hostile.file("__MACOSX/Ordner/._a")])
        XCTAssertEqual(one.topLevel, ["Ordner"])
        XCTAssertEqual(one.items.map(\.components), [["Ordner"], ["Ordner", "a"], ["Ordner", "b"]])
        XCTAssertNil(one.items[0].entry, "only from the paths")
        XCTAssertEqual(try plan([Hostile.file("a.txt"), Hostile.file("b.txt")]).topLevel, ["a.txt", "b.txt"])
        // A plain file of that name is no metadata, and lost data would be.
        XCTAssertEqual(try plan([Hostile.file("a"), Hostile.file("__MACOSX")]).topLevel, ["a", "__MACOSX"])
    }
}

/// Pairs of names where foldings differ, and whether APFS (case-insensitive, macOS 26 and 27) takes them for one.
enum OddNames {
    static let pairs: [(first: String, second: String, isSame: Bool)] = [
        ("A.txt", "a.txt", true),
        ("M\u{FC}ller", "Mu\u{308}LLER", true),
        ("Ma\u{DF}e", "MASSE", true),
        ("Ma\u{DF}e", "Masse", true),
        ("Ma\u{1E9E}e", "ma\u{DF}e", true),
        ("\u{131}", "I", false),
        ("\u{131}", "i", false),
        ("\u{130}", "i\u{307}", true),
        ("\u{130}", "i", false),
        ("\u{FB01}n", "FIN", true),
        ("\u{39F}\u{394}\u{39F}\u{3A3}", "\u{3BF}\u{3B4}\u{3BF}\u{3C2}", true),
        ("\u{39F}\u{394}\u{39F}\u{3A3}", "\u{3BF}\u{3B4}\u{3BF}\u{3C3}", true),
        ("\u{17F}", "S", true),
        ("\u{212A}", "k", true),
        ("\u{B5}", "\u{3BC}", true),
        ("a\u{200D}b", "ab", false),
        ("\u{FF21}", "A", false),
        ("a ", "a", false),
    ]
}
