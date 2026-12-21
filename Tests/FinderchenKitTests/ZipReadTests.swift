import Darwin
import XCTest

@testable import FinderchenKit

/// `ZipDirectory` and `ZipData` on archives of the system's tools and on damaged and hostile archives built
/// byte by byte.
final class ZipReadTests: XCTestCase {
    // MARK: - Archives of other tools

    func testDittoArchive() throws {
        let temp = try TempFolder()
        let root = try SampleTree.make(in: temp.url)
        let archive = temp.url.appendingPathComponent("ditto.zip")
        let made = try runTool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", root.path, archive.path])
        XCTAssertEqual(made.status, 0, made.output)

        try assertReadsTree(archive, root: root, in: temp.url)
        let paths = try OpenArchive(archive).directory().entries.map(\.path)
        XCTAssertTrue(paths.contains("__MACOSX/Baum/._Mit Attribut.txt"), "reported as it is: \(paths)")
    }

    func testZipArchive() throws {
        let temp = try TempFolder()
        let root = try SampleTree.make(in: temp.url)
        let made = try runTool("/usr/bin/zip", ["-r", "-y", "-q", "zip.zip", SampleTree.rootName], in: temp.url)
        XCTAssertEqual(made.status, 0, made.output)
        try assertReadsTree(temp.url.appendingPathComponent("zip.zip"), root: root, in: temp.url)
    }

    func testZip64ArchiveOfZip() throws {
        let temp = try TempFolder()
        let root = try SampleTree.make(in: temp.url)
        let made = try runTool("/usr/bin/zip", ["-r", "-y", "-q", "-fz", "zip64.zip", SampleTree.rootName], in: temp.url)
        XCTAssertEqual(made.status, 0, made.output)
        let archive = temp.url.appendingPathComponent("zip64.zip")
        let bytes = Array(try Data(contentsOf: archive))
        XCTAssertEqual(Array(bytes[(bytes.count - 42)...].prefix(4)), [0x50, 0x4b, 0x06, 0x07], "ZIP64 locator")
        try assertReadsTree(archive, root: root, in: temp.url)
    }

    /// Same paths byte for byte (NFD stays NFD), kinds, sizes, modes, file dates, contents and link texts.
    private func assertReadsTree(_ archive: URL, root: URL, in folder: URL, line: UInt = #line) throws {
        let items = try archiveItems(archive, in: folder)
        let expected = try treeItems(root)
        assertSameItems(items, expected, line: line)
        XCTAssertEqual(Set(items.keys.map { Array($0.utf8) }), Set(expected.keys.map { Array($0.utf8) }), line: line)
        let files = try OpenArchive(archive).directory().entries.filter { $0.kind == .file && !$0.path.hasPrefix("__MACOSX") }
        for entry in files {
            let item = try XCTUnwrap(expected[entry.path], entry.path, line: line)
            XCTAssertEqual(entry.size, UInt64(item.data.count), entry.path, line: line)
        }
    }

    // MARK: - Names and dates

    func testNameWithoutFlagThatIsNotUTF8IsCP437() throws {
        let temp = try TempFolder()
        var entry = ZipBuilder.Entry.stored("x", "a")
        entry.name = [0x4D, 0x81, 0x6C, 0x6C, 0x65, 0x72, 0x2E, 0x74, 0x78, 0x74]
        let read = try archiveFile(ZipBuilder(entries: [entry]).bytes, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.first?.path, "M\u{00FC}ller.txt")
        XCTAssertEqual(read.entries.first?.rawName, entry.name)
    }

    func testValidUTF8WithoutFlagKeepsItsBytes() throws {
        let temp = try TempFolder()
        let nfd = "Ma\u{0308}dchen.txt"
        let read = try archiveFile(ZipBuilder(entries: [.stored(nfd, "a")]).bytes, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.first.map { Array($0.path.utf8) }, Array(nfd.utf8), "NFD stays NFD")
    }

    func testFlaggedNameIsUTF8AndBrokenUTF8FallsBackToCP437() throws {
        let temp = try TempFolder()
        var flagged = ZipBuilder.Entry.stored("\u{1F98A}.txt", "a")
        flagged.flags = 0x0800
        var broken = ZipBuilder.Entry.stored("x", "b")
        broken.name = [0x81, 0x2E, 0x74]
        broken.flags = 0x0800
        let read = try archiveFile(ZipBuilder(entries: [flagged, broken]).bytes, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.map(\.path), ["\u{1F98A}.txt", "\u{00FC}.t"])
    }

    /// Decision 29 keeps the name's bytes: a field that offers another text is not taken.
    func testUnicodePathFieldIsIgnored() throws {
        let temp = try TempFolder()
        let raw: [UInt8] = [0x4D, 0x81, 0x6C, 0x6C, 0x65, 0x72]
        var entry = ZipBuilder.Entry.stored("x", "a")
        entry.name = raw
        var field = FieldWriter()
        field.u16(0x7075)
        field.u16(UInt16(5 + "../evil".utf8.count))
        field.raw([1])
        field.u32(crc(raw))
        field.raw(Array("../evil".utf8))
        entry.centralExtra = field.bytes
        let read = try archiveFile(ZipBuilder(entries: [entry]).bytes, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.first?.path, "M\u{00FC}ller")
    }

    func testDatesAreUTCFromExtraFieldsElseLocalDOSTime() throws {
        let temp = try TempFolder()
        // 2026-06-15 14:34:56 as DOS time, which is local time.
        let dosTime: UInt16 = 14 << 11 | 34 << 5 | 28
        let dosDate: UInt16 = (2026 - 1980) << 9 | 6 << 5 | 15
        let stamp: UInt32 = 978_307_200  // 2001-01-01 00:00:00 UTC
        func entry(_ name: String, extraID: UInt16?) -> ZipBuilder.Entry {
            var entry = ZipBuilder.Entry.stored(name, "a")
            entry.time = dosTime
            entry.date = dosDate
            var field = FieldWriter()
            if extraID == 0x5455 {
                field.u16(0x5455)
                field.u16(5)
                field.raw([1])  // modification time
                field.u32(stamp)
            } else if extraID == 0x5855 {
                field.u16(0x5855)
                field.u16(8)
                field.u32(0)  // access time
                field.u32(stamp)
            }
            entry.centralExtra = field.bytes
            return entry
        }
        let extended = entry("extended", extraID: 0x5455)
        let older = entry("older", extraID: 0x5855)
        let plain = entry("plain", extraID: nil)
        let read = try archiveFile(ZipBuilder(entries: [extended, older, plain]).bytes, in: temp.url).archive.directory()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let local = calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 14, minute: 34, second: 56))
        XCTAssertEqual(read.entries.map(\.modified), [SampleTree.oldDate, SampleTree.oldDate, local])
    }

    /// "/" and a combining or prepended character form one Swift Character; the format knows only bytes.
    func testSlashesAreFoundInTheBytes() throws {
        let temp = try TempFolder()
        let names = ["x\u{600}/", "y\u{600}//", "a/\u{301}b", "c\u{600}/d"]
        let read = try archiveFile(ZipBuilder(entries: names.map { .stored($0, "") }).bytes, in: temp.url)
            .archive.directory()
        XCTAssertEqual(read.entries.map(\.kind), [.folder, .folder, .file, .file])
        XCTAssertEqual(read.entries.map { Array($0.path.utf8) }, ["x\u{600}", "y\u{600}", "a/\u{301}b", "c\u{600}/d"].map { Array($0.utf8) })
        XCTAssertEqual(
            read.entries.map { $0.pathParts.map { Array($0.utf8) } },
            [["x\u{600}"], ["y\u{600}"], ["a", "\u{301}b"], ["c\u{600}", "d"]].map { $0.map { Array($0.utf8) } })
    }

    func testDamagedDOSTimeIsClamped() throws {
        let temp = try TempFolder()
        var entry = ZipBuilder.Entry.stored("a", "x")
        entry.time = 25 << 11 | 61 << 5 | 31  // hour 25, minute 61, second 62
        entry.date = (2001 - 1980) << 9  // month 0, day 0
        let read = try archiveFile(ZipBuilder(entries: [entry]).bytes, in: temp.url).archive.directory()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let clamped = calendar.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: 23, minute: 59, second: 59))
        XCTAssertEqual(read.entries.first?.modified, clamped)
    }

    func testShortTimeFieldsAreSkipped() throws {
        let temp = try TempFolder()
        var entry = ZipBuilder.Entry.stored("a", "x")
        entry.time = 12 << 11
        entry.date = (2001 - 1980) << 9 | 1 << 5 | 1
        entry.centralExtra = [0x55, 0x54, 0x01, 0x00, 0x01] + [0x55, 0x58, 0x04, 0x00, 0, 0, 0, 0]
        let read = try archiveFile(ZipBuilder(entries: [entry]).bytes, in: temp.url).archive.directory()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        XCTAssertEqual(read.entries.first?.modified, calendar.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: 12)))
    }

    func testLongestComment() throws {
        let temp = try TempFolder()
        var builder = ZipBuilder(entries: [.stored("a.txt", "abc")])
        builder.comment = [UInt8](repeating: 0x20, count: 0xFFFF)
        let read = try archiveFile(builder.bytes, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.map(\.path), ["a.txt"])
    }

    func testZip64FieldsOfAReadArchive() throws {
        let temp = try TempFolder()
        var first = ZipBuilder.Entry.stored("a.txt", "abc")
        first.zip64 = true
        var second = ZipBuilder.Entry.stored("b.txt", "defg")
        second.zip64 = true
        let (_, archive) = try archiveFile(ZipBuilder(entries: [first, second]).bytes, in: temp.url)
        let entries = try archive.directory().entries
        XCTAssertEqual(entries.map(\.size), [3, 4])
        XCTAssertEqual(entries.map(\.localHeaderOffset), [0, UInt64(first.localHeader().count)])
        XCTAssertEqual(try archive.unpacked(entries[1], in: temp.url), Array("defg".utf8))
    }

    /// Opening reads the end (at most 65,557 bytes), the directory and each local header's own bytes.
    func testOpeningReadsTheDirectoryAndEachLocalHeaderOnly() throws {
        let temp = try TempFolder()
        let megabyte = String(repeating: "x", count: 1 << 20)
        let builder = ZipBuilder(entries: [.stored("a", megabyte), .stored("b", megabyte), .stored("c", megabyte)])
        let layout = builder.build()
        let (_, archive) = try archiveFile(layout.bytes, in: temp.url)
        var total = 0
        _ = try ZipDirectory.read(fd: archive.fd, size: archive.size, onRead: { _, length in total += length })
        let directoryAndEnd = layout.bytes.count - Int(layout.directoryOffset)
        let bound = 65_557 + directoryAndEnd + 3 * (30 + 1)
        XCTAssertLessThanOrEqual(total, bound, "\(total) bytes read of \(layout.bytes.count)")
        print("Opening an archive of \(layout.bytes.count) bytes read \(total) bytes (bound \(bound))")
    }

    /// False end records in the tail, each with a ZIP64 locator that points far before it, cost a few bytes each.
    func testManyFalseEndRecordsAreCheckedWithSmallReads() throws {
        let temp = try TempFolder()
        let count = 100
        let falseEnd = locator(at: 0, disks: 1) + ZipBuilder(entries: []).bytes
        let bytes = [UInt8](repeating: 0, count: 128 * 1024) + Array(repeating: falseEnd, count: count).joined() + [0]
        let (_, archive) = try archiveFile(bytes, in: temp.url)
        var total = 0
        XCTAssertThrowsError(
            try ZipDirectory.read(fd: archive.fd, size: archive.size, onRead: { _, length in total += length })
        ) { XCTAssertEqual($0 as? ZipDamage, .noDirectory) }
        XCTAssertLessThanOrEqual(total, 65_557 + count * (20 + 56 + 4), "bytes read")
    }

    func testKindsAndModes() throws {
        let temp = try TempFolder()
        var link = ZipBuilder.Entry.stored("link", "target")
        link.external = 0o120755 << 16
        var windowsFolder = ZipBuilder.Entry.stored("dir/", "")
        windowsFolder.madeBy = 0 << 8 | 20
        windowsFolder.external = 0x10
        var unixFolder = ZipBuilder.Entry.stored("dir2", "")
        unixFolder.external = 0o040750 << 16
        var windowsFile = ZipBuilder.Entry.stored("file", "x")
        windowsFile.madeBy = 0 << 8 | 20
        windowsFile.external = 0o100755 << 16
        let read = try archiveFile(ZipBuilder(entries: [link, windowsFolder, unixFolder, windowsFile]).bytes, in: temp.url)
            .archive.directory()
        XCTAssertEqual(read.entries.map(\.kind), [.link, .folder, .folder, .file])
        XCTAssertEqual(read.entries.map(\.mode), [0o755, nil, 0o750, nil], "a mode only from Unix")
        XCTAssertEqual(read.entries.map(\.path), ["link", "dir", "dir2", "file"])
    }

    // MARK: - Damage

    func testCutArchiveHasNoDirectory() throws {
        let temp = try TempFolder()
        let bytes = ZipBuilder(entries: [.stored("a.txt", "abc")]).bytes
        XCTAssertEqual(try readDamage(Array(bytes.dropLast(10)), in: temp.url), .noDirectory)
        XCTAssertEqual(try readDamage(Array(bytes.prefix(10)), in: temp.url), .noDirectory)
        XCTAssertEqual(try readDamage([], in: temp.url), .noDirectory)
        XCTAssertEqual(try readDamage(Array(repeating: 0, count: 200), in: temp.url), .noDirectory)
    }

    func testDirectoryPastTheEndIsTruncated() throws {
        let temp = try TempFolder()
        var builder = ZipBuilder(entries: [.stored("a.txt", "abc")])
        builder.directoryOffset = 0x7FFF_0000
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .truncated)
        builder.directoryOffset = nil
        builder.directorySize = 0xFFFF_FFF0
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .truncated)
    }

    func testLocalHeaderThatDisagreesIsBadHeader() throws {
        let temp = try TempFolder()
        var renamed = ZipBuilder.Entry.stored("a.txt", "abc")
        renamed.localName = Array("b.txt".utf8)
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [renamed]).bytes, in: temp.url), .badHeader)

        // The same check when unpacking, for an entry that does not match the archive.
        let (_, archive) = try archiveFile(ZipBuilder(entries: [.stored("a.txt", "abc")]).bytes, in: temp.url)
        let entry = try XCTUnwrap(archive.directory().entries.first)
        var otherName = entry
        otherName.rawName = Array("b.txt".utf8)
        var otherCRC = entry
        otherCRC.crc ^= 1
        for wrong in [otherName, otherCRC] {
            XCTAssertThrowsError(try archive.unpacked(wrong, in: temp.url)) { XCTAssertEqual($0 as? ZipDamage, .badHeader) }
        }
        XCTAssertEqual(try archive.unpacked(entry, in: temp.url), Array("abc".utf8))
    }

    func testFlippedDataByteIsBadData() throws {
        let temp = try TempFolder()
        let text = Array(String(repeating: "Daten, die sich gut packen lassen. ", count: 200).utf8)
        for entry in [ZipBuilder.Entry.deflated("a.txt", text), .stored("b.txt", "abcdef")] {
            var bytes = ZipBuilder(entries: [entry]).bytes
            bytes[30 + entry.name.count + entry.data.count / 2] ^= 0x10
            let (url, archive) = try archiveFile(bytes, in: temp.url)
            let read = try XCTUnwrap(archive.directory().entries.first)
            XCTAssertThrowsError(try archive.unpacked(read, in: temp.url)) { XCTAssertEqual($0 as? ZipDamage, .badData) }
            unlink(url.path)
        }
    }

    func testZipBombStopsAfterItsSize() throws {
        let temp = try TempFolder()
        let zeros = [UInt8](repeating: 0, count: 10 << 20)
        var bomb = ZipBuilder.Entry.deflated("bomb", zeros)
        bomb.size = 1000
        bomb.crc = crc(Array(zeros.prefix(1000)))
        let (_, archive) = try archiveFile(ZipBuilder(entries: [bomb]).bytes, in: temp.url)
        let entry = try XCTUnwrap(archive.directory().entries.first)
        let outputURL = temp.url.appendingPathComponent("out")
        let output = open(outputURL.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        defer { close(output) }
        var written: Int64 = 0
        XCTAssertThrowsError(
            try ZipData.extract(entry, from: archive.fd, to: output, control: OperationControl(), onBytes: { written += $0 })
        ) { XCTAssertEqual($0 as? ZipDamage, .badData) }
        var info = stat()
        fstat(output, &info)
        XCTAssertLessThanOrEqual(info.st_size, 1000, "never more than the entry's size on disk")
        XCTAssertLessThanOrEqual(written, 1000)
        XCTAssertThrowsError(try ZipData.contents(of: entry, from: archive.fd, limit: 4096)) {
            XCTAssertEqual($0 as? ZipDamage, .badData)
        }
    }

    func testDataThatEndsEarlyIsBadDataNotAHang() throws {
        let temp = try TempFolder()
        let plain = (0..<5000).map { UInt8(truncatingIfNeeded: $0 * 7) }
        var short = ZipBuilder.Entry.deflated("short", plain)
        short.size = 6000
        var cut = ZipBuilder.Entry.deflated("cut", plain)
        cut.data.removeLast(cut.data.count / 2)
        cut.compressedSize = UInt64(cut.data.count)
        var garbage = ZipBuilder.Entry.deflated("garbage", plain)
        garbage.data = [UInt8](repeating: 0xFF, count: 64)
        garbage.compressedSize = 64
        var nothing = ZipBuilder.Entry.deflated("nothing", plain)
        nothing.data = []
        nothing.compressedSize = 0
        let (_, archive) = try archiveFile(ZipBuilder(entries: [short, cut, garbage, nothing]).bytes, in: temp.url)
        let entries = try archive.directory().entries
        // On a thread of its own: an extractor that loops for ever fails this test instead of hanging the run.
        let outcomes = Log<String>()
        let done = expectation(description: "all unpacked or refused")
        DispatchQueue.global().async {
            for entry in entries {
                do {
                    _ = try archive.unpacked(entry, in: temp.url)
                    outcomes.append("\(entry.path): no error")
                } catch {
                    outcomes.append("\(entry.path): \(error)")
                }
            }
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        XCTAssertEqual(outcomes.items, entries.map { "\($0.path): badData" })
    }

    func testStoredEntryWhoseSizesDisagreeIsBadData() throws {
        let temp = try TempFolder()
        var entry = ZipBuilder.Entry.stored("a.txt", "abc")
        entry.size = 5
        let (_, archive) = try archiveFile(ZipBuilder(entries: [entry]).bytes, in: temp.url)
        let read = try XCTUnwrap(archive.directory().entries.first)
        XCTAssertThrowsError(try archive.unpacked(read, in: temp.url)) { XCTAssertEqual($0 as? ZipDamage, .badData) }
    }

    func testEncryptedAndUnknownMethodsAreNotUnpacked() throws {
        let temp = try TempFolder()
        var encrypted = ZipBuilder.Entry.stored("secret", "xxxxxxxxxxxxyyy")
        encrypted.flags = 1
        var strong = ZipBuilder.Entry.stored("strong", "xxxxxxxxxxxxyyy")
        strong.flags = 0x41
        var bzip2 = ZipBuilder.Entry.stored("bzip2", "BZh9")
        bzip2.method = 12
        let (_, archive) = try archiveFile(ZipBuilder(entries: [encrypted, strong, bzip2]).bytes, in: temp.url)
        let entries = try archive.directory().entries
        XCTAssertEqual(entries.map(\.isEncrypted), [true, true, false])
        for entry in entries {
            XCTAssertThrowsError(try archive.unpacked(entry, in: temp.url)) { XCTAssertEqual($0 as? ZipDamage, .badData) }
        }
    }

    // MARK: - Hostile archives

    func testEntriesThatShareBytesAreBadHeader() throws {
        let temp = try TempFolder()
        // Two directory records for the one local header.
        var twin = ZipBuilder.Entry.stored("a.txt", "abc")
        twin.hasLocalHeader = false
        twin.offset = 0
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [.stored("a.txt", "abc"), twin]).bytes, in: temp.url), .badHeader)

        // An entry whose data holds another entry's header and data (overlapping zip bomb).
        let inner = ZipBuilder.Entry.stored("inner", "abc")
        var outer = ZipBuilder.Entry.stored("outer", "")
        outer.data = inner.localHeader()
        outer.crc = crc(outer.data)
        outer.size = UInt64(outer.data.count)
        outer.compressedSize = outer.size
        var nested = inner
        nested.hasLocalHeader = false
        nested.offset = 30 + 5  // inside the data of "outer"
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [outer, nested]).bytes, in: temp.url), .badHeader)
    }

    func testDataReachingIntoTheDirectoryIsBadHeader() throws {
        let temp = try TempFolder()
        var long = ZipBuilder.Entry.stored("a.txt", "abc")
        long.size = 40
        long.compressedSize = 40
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [long]).bytes, in: temp.url), .badHeader)
        long.size = 400
        long.compressedSize = 400
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [long]).bytes, in: temp.url), .truncated)
    }

    func testUnusualNamesAreReportedAsTheyAre() throws {
        let temp = try TempFolder()
        let names = ["a\u{0}b.txt", "", "/", "../x", "a/../../x", "/abs/x", "a\\b.txt", "dir//", "a.txt", "a.txt", "A.txt"]
        let entries = names.map { ZipBuilder.Entry.stored($0, "x") }
        let read = try archiveFile(ZipBuilder(entries: entries).bytes, in: temp.url).archive.directory()
        XCTAssertEqual(
            read.entries.map(\.path), ["a\u{0}b.txt", "", "", "../x", "a/../../x", "/abs/x", "a\\b.txt", "dir", "a.txt", "a.txt", "A.txt"])
        XCTAssertEqual(read.entries.map(\.kind), [.file, .file, .folder, .file, .file, .file, .file, .folder, .file, .file, .file])
        XCTAssertEqual(read.entries.map(\.rawName), names.map { Array($0.utf8) })
    }

    func testCommentWithAFakeEndRecord() throws {
        let temp = try TempFolder()
        var builder = ZipBuilder(entries: [.stored("a.txt", "abc")])
        // A complete end record in the comment: it also reaches the end, and other readers may take it.
        var fake = FieldWriter()
        fake.u32(0x0605_4b50)
        fake.raw([UInt8](repeating: 0, count: 16))
        fake.u16(0)
        builder.comment = fake.bytes
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .badHeader)

        // The signature alone in a comment is just text.
        builder.comment = fake.bytes + Array("und mehr".utf8)
        let read = try archiveFile(builder.bytes, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.map(\.path), ["a.txt"])
    }

    func testOnlyTheEndRecordAtTheEndCounts() throws {
        let temp = try TempFolder()
        let bytes = ZipBuilder(entries: [.stored("a.txt", "abc"), .stored("b.txt", "def")]).bytes
        let read = try archiveFile(bytes + bytes.suffix(22), in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.map(\.path), ["a.txt", "b.txt"])
    }

    func testSeveralDisksAreBadHeader() throws {
        let temp = try TempFolder()
        var builder = ZipBuilder(entries: [.stored("a.txt", "abc")])
        builder.disk = 1
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .badHeader)
    }

    func testZip64LocatorThatPointsNowhere() throws {
        let temp = try TempFolder()
        for (offset, disks, damage) in [(UInt64(1) << 40, UInt32(1), ZipDamage.truncated), (0, 1, .badHeader), (0, 2, .badHeader)] {
            var builder = ZipBuilder(entries: [.stored("a.txt", "abc")])
            builder.beforeEnd = locator(at: offset, disks: disks)
            XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), damage, "\(offset) \(disks)")
        }
    }

    func testCountsTheRecordsDoNotHaveAreBadHeader() throws {
        let temp = try TempFolder()
        var builder = ZipBuilder(entries: [.stored("a.txt", "abc")])
        builder.count = 0xFFFE
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .badHeader)

        // Half a million entries claimed by a ZIP64 record in a file of a few hundred bytes.
        builder.count = 0xFFFF
        builder.beforeEnd = zip64(builder, count: 500_000)
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .badHeader)
    }

    func testEntryCap() throws {
        let temp = try TempFolder()
        var builder = ZipBuilder(entries: [.stored("a", "1"), .stored("b", "2"), .stored("c", "3")])
        XCTAssertNil(try readDamage(builder.bytes, in: temp.url, maxEntries: 3))
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url, maxEntries: 2), .tooManyEntries)
        // Counted in the records, whatever the end record claims.
        builder.count = 1
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url, maxEntries: 2), .tooManyEntries)
        // Four thousand million claimed: refused before a record is read.
        builder.count = 0xFFFF
        builder.beforeEnd = zip64(builder, count: 4_000_000_000)
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .tooManyEntries)
    }

    func testDirectorySizeLimit() throws {
        let temp = try TempFolder()
        let long = String(repeating: "n", count: 0xFFFF)
        let layout = ZipBuilder(entries: [.stored(long, "1"), .stored("b", "2")]).build()
        let size = layout.directoryEnd - layout.directoryOffset
        XCTAssertNil(try readDamage(layout.bytes, in: temp.url, maxDirectorySize: size))
        XCTAssertEqual(try readDamage(layout.bytes, in: temp.url, maxDirectorySize: size - 1), .tooManyEntries)
        // Refused before a record is parsed: a broken first record does not matter any more.
        var broken = layout.bytes
        broken[Int(layout.directoryOffset)] = 0
        XCTAssertEqual(try readDamage(broken, in: temp.url, maxDirectorySize: size), .badHeader)
        XCTAssertEqual(try readDamage(broken, in: temp.url, maxDirectorySize: size - 1), .tooManyEntries)
    }

    func testDirectorySizeLimitByDefaultIs256MB() throws {
        let temp = try TempFolder()
        let limit: UInt32 = 256 << 20
        for (size, damage) in [(limit, ZipDamage.badHeader), (limit + 1, .tooManyEntries)] {
            // A sparse file: a hole where the directory should be, then the end record.
            var builder = ZipBuilder(entries: [])
            builder.count = 1
            builder.directorySize = size
            let url = temp.url.appendingPathComponent("\(size).zip")
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
            let file = try FileHandle(forWritingTo: url)
            try file.seek(toOffset: UInt64(size))
            try file.write(contentsOf: builder.bytes)
            try file.close()
            let archive = try OpenArchive(url)
            XCTAssertThrowsError(try ZipDirectory.read(fd: archive.fd, size: archive.size)) {
                XCTAssertEqual($0 as? ZipDamage, damage, "\(size)")
            }
        }
    }

    func testTrailingBytesAfterTheEndRecord() throws {
        let temp = try TempFolder()
        let bytes = ZipBuilder(entries: [.stored("a.txt", "abc")]).bytes
        let junk = [UInt8](repeating: 0, count: 100)
        let read = try archiveFile(bytes + junk, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.map(\.path), ["a.txt"], "one end record fits: accepted")
        XCTAssertEqual(try readDamage(bytes + bytes.suffix(22) + junk, in: temp.url), .badHeader, "two fit")
        XCTAssertEqual(try readDamage(junk + junk, in: temp.url), .noDirectory)
    }

    func testTrailingBytesAfterAZip64Archive() throws {
        let temp = try TempFolder()
        var builder = ZipBuilder(entries: [.stored("a.txt", "abc")])
        builder.count = 0xFFFF
        builder.beforeEnd = zip64(builder, count: 1)
        let read = try archiveFile(builder.bytes + [UInt8](repeating: 0, count: 100), in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.map(\.path), ["a.txt"])
    }

    /// The end record of a ZIP stored inside an archive counts from that ZIP's own start.
    func testStoredZipInsideIsNotTakenForTheArchive() throws {
        let temp = try TempFolder()
        let inner = ZipBuilder(entries: [.stored("inner.txt", "abc")]).bytes
        let empty = ZipBuilder(entries: []).bytes
        let junk = [UInt8](repeating: 0, count: 100)
        let outer = ZipBuilder(entries: [.stored("inner.zip", inner), .stored("empty.zip", empty), .stored("b", "x")])
        let read = try archiveFile(outer.bytes + junk, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries.map(\.path), ["inner.zip", "empty.zip", "b"], "trailing bytes")
    }

    func testCutArchiveWithAStoredZipInsideIsDamaged() throws {
        let temp = try TempFolder()
        let inner = ZipBuilder(entries: [.stored("inner.txt", "abc")]).bytes
        let empty = ZipBuilder(entries: []).bytes
        // Cut off before the directory: only the inner end record is left, with the last entry after it.
        for (name, zip) in [("empty", empty), ("not empty", inner)] {
            let cut = ZipBuilder(entries: [.stored("inside.zip", zip), .stored("b", "x")]).build()
            let bytes = Array(cut.bytes[..<Int(cut.directoryOffset)])
            XCTAssertEqual(try readDamage(bytes, in: temp.url), .noDirectory, "\(name) ZIP in a cut archive")
        }
    }

    func testOffsetsAndSizesNearTheLimitDoNotOverflow() throws {
        let temp = try TempFolder()
        var far = ZipBuilder.Entry.stored("a.txt", "abc")
        far.zip64 = true
        far.offset = .max - 10
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [far]).bytes, in: temp.url), .truncated)
        var huge = ZipBuilder.Entry.stored("a.txt", "abc")
        huge.zip64 = true
        huge.size = .max
        huge.compressedSize = .max
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [huge]).bytes, in: temp.url), .truncated)

        var builder = ZipBuilder(entries: [.stored("a.txt", "abc")])
        let layout = builder.build()
        builder.beforeEnd = zip64Record(count: 1, directorySize: .max, directoryOffset: layout.directoryOffset)
            + locator(at: layout.directoryEnd, disks: 1)
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .truncated)
        builder.beforeEnd = locator(at: .max - 4, disks: 1)
        XCTAssertEqual(try readDamage(builder.bytes, in: temp.url), .truncated)
    }

    func testBrokenExtraFieldsAreBadHeader() throws {
        let temp = try TempFolder()
        var overrun = ZipBuilder.Entry.stored("a.txt", "abc")
        overrun.centralExtra = [0x55, 0x54, 0xFF, 0x00, 1]
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [overrun]).bytes, in: temp.url), .badHeader)
        var missing = ZipBuilder.Entry.stored("a.txt", "abc")
        missing.size = 0xFFFF_FFFF
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [missing]).bytes, in: temp.url), .badHeader)
        var short = ZipBuilder.Entry.stored("a.txt", "abc")
        short.compressedSize = 0xFFFF_FFFF
        short.centralExtra = [0x01, 0x00, 0x04, 0x00, 1, 2, 3, 4]
        XCTAssertEqual(try readDamage(ZipBuilder(entries: [short]).bytes, in: temp.url), .badHeader)
    }

    func testEmptyArchiveHasNoEntries() throws {
        let temp = try TempFolder()
        let read = try archiveFile(ZipBuilder(entries: []).bytes, in: temp.url).archive.directory()
        XCTAssertEqual(read.entries, [])
    }

    func testNeverReadsOutsideTheFile() throws {
        let temp = try TempFolder()
        var pastEnd = ZipBuilder(entries: [.stored("a.txt", "abc")])
        pastEnd.directoryOffset = 0x10000
        var entryPastEnd = ZipBuilder.Entry.stored("a.txt", "abc")
        entryPastEnd.offset = 0x8000
        var dataPastEnd = ZipBuilder.Entry.stored("a.txt", "abc")
        dataPastEnd.size = 0x8000
        dataPastEnd.compressedSize = 0x8000
        var locatorPastEnd = ZipBuilder(entries: [.stored("a.txt", "abc")])
        locatorPastEnd.beforeEnd = locator(at: 0x10000, disks: 1)
        let valid = ZipBuilder(entries: [.stored("a.txt", "abc"), .deflated("b.txt", Array(repeating: 1, count: 5000))]).bytes
        let archives = [
            valid, Array(valid.dropLast(3)), pastEnd.bytes, ZipBuilder(entries: [entryPastEnd]).bytes,
            ZipBuilder(entries: [dataPastEnd]).bytes, locatorPastEnd.bytes,
        ]
        for (index, bytes) in archives.enumerated() {
            // Bytes after the archive that a reader past `size` would find; they must stay unread.
            let (url, archive) = try archiveFile(bytes + [UInt8](repeating: 0x50, count: 0x20000), in: temp.url)
            var furthest: UInt64 = 0
            _ = try? ZipDirectory.read(fd: archive.fd, size: UInt64(bytes.count)) { offset, length in
                furthest = max(furthest, offset + UInt64(length))
            }
            XCTAssertLessThanOrEqual(furthest, UInt64(bytes.count), "archive \(index)")
            unlink(url.path)
        }
    }

    // MARK: - Helpers

    private func locator(at offset: UInt64, disks: UInt32) -> [UInt8] {
        var field = FieldWriter()
        field.u32(0x0706_4b50)
        field.u32(0)
        field.u64(offset)
        field.u32(disks)
        return field.bytes
    }

    /// A ZIP64 end record claiming `count` entries for the builder's directory, and its locator.
    private func zip64(_ builder: ZipBuilder, count: UInt64) -> [UInt8] {
        let layout = builder.build()
        return zip64Record(
            count: count, directorySize: layout.directoryEnd - layout.directoryOffset,
            directoryOffset: layout.directoryOffset) + locator(at: layout.directoryEnd, disks: 1)
    }

    private func zip64Record(count: UInt64, directorySize: UInt64, directoryOffset: UInt64) -> [UInt8] {
        var field = FieldWriter()
        field.u32(0x0606_4b50)
        field.u64(44)
        field.u16(45)
        field.u16(45)
        field.u32(0)
        field.u32(0)
        field.u64(count)
        field.u64(count)
        field.u64(directorySize)
        field.u64(directoryOffset)
        return field.bytes
    }
}
