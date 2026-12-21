import Darwin
import XCTest

@testable import FinderchenKit

/// A number shared between the test and a worker thread.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int64 = 0

    func add(_ amount: Int64) {
        lock.lock()
        stored += amount
        lock.unlock()
    }

    var value: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// Archives of `ZipWriter`, judged by the system's tools (Review Focus 3) and by our own reader.
final class ZipRoundTripTests: XCTestCase {
    private let megabyte = 1 << 20

    // MARK: - Others read what we write

    func testSystemToolsReadOwnArchive() throws {
        let temp = try TempFolder()
        let root = try SampleTree.make(in: temp.url)
        let archive = temp.url.appendingPathComponent("Baum.zip")
        try pack(root, to: archive)

        let test = try runTool("/usr/bin/unzip", ["-tq", archive.path])
        XCTAssertEqual(test.status, 0, test.output)
        XCTAssertTrue(test.output.contains("No errors detected"), test.output)

        // Every non-ASCII name carries the UTF-8 flag and its NFC bytes, as zipinfo shows them.
        let names = centralNames(Array(try Data(contentsOf: archive)))
        XCTAssertEqual(names.count, try treeItems(root).count)
        for (name, flags) in names {
            let isASCII = name.allSatisfy { $0 < 0x80 }
            XCTAssertEqual(flags & 0x0800 != 0, !isASCII, String(decoding: name, as: UTF8.self))
            let text = String(decoding: name, as: UTF8.self)
            XCTAssertEqual(name, Array(text.precomposedStringWithCanonicalMapping.utf8), "NFC: \(text)")
        }
        let info = try runTool("/usr/bin/zipinfo", ["-v", archive.path])
        XCTAssertEqual(info.status, 0, info.output)
        // zipinfo garbles four-byte characters such as the emoji; the bytes above are checked for every name.
        for name in ["Baum/\(SampleTree.nfcName)", "Baum/M\u{00E4}dchen/Br\u{00FC}cke.txt"] {
            XCTAssertTrue(info.output.contains(name), "zipinfo names \(name)")
        }
        XCTAssertFalse(contains(Array(info.output.utf8), [0xCC, 0x88]), "no combining mark: no NFD name in the archive")
        XCTAssertEqual(info.output.components(separatedBy: "file system or operating system of origin:      Unix").count - 1, names.count)

        let listing = try runTool("/usr/bin/zipinfo", ["-1", archive.path])
        for line in listing.output.split(separator: "\n") {
            XCTAssertFalse(line.hasPrefix("__MACOSX"), String(line))
            XCTAssertFalse(line.split(separator: "/").contains { $0.hasPrefix("._") }, String(line))
        }
    }

    func testDittoUnpacksOwnArchive() throws {
        let temp = try TempFolder()
        let root = try SampleTree.make(in: temp.url)
        let archive = temp.url.appendingPathComponent("Baum.zip")
        try pack(root, to: archive)
        let out = temp.url.appendingPathComponent("ditto")

        let result = try runTool("/usr/bin/ditto", ["-x", "-k", archive.path, out.path])
        XCTAssertEqual(result.status, 0, result.output)
        let unpacked = try treeItems(out.appendingPathComponent(SampleTree.rootName))
        let expected = nfc(try treeItems(root))
        assertSameItems(unpacked, expected)
        XCTAssertEqual(Set(unpacked.keys.map { Array($0.utf8) }), Set(expected.keys.map { Array($0.utf8) }), "names in NFC")
        XCTAssertEqual(unpacked["Baum/Leer"]?.kind, .folder)
        XCTAssertEqual(unpacked["Baum/Ordner/werkzeug.sh"]?.mode, 0o751)
        XCTAssertEqual(unpacked["Baum/Ordner/nur lesen.txt"]?.mode, 0o440)
        XCTAssertEqual(unpacked["Baum/Alt.txt"]?.modified, SampleTree.oldDate)
        XCTAssertEqual(unpacked["Baum/Absolut"]?.data, Array("/nirgendwo/absolut".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [SampleTree.rootName])
        let attributed = out.appendingPathComponent("Baum/Mit Attribut.txt").path
        XCTAssertEqual(getxattr(attributed, "net.example.finderchen-test", nil, 0, 0, XATTR_NOFOLLOW), -1)
    }

    func testOwnReaderReadsOwnArchive() throws {
        let temp = try TempFolder()
        let root = try SampleTree.make(in: temp.url)
        let archive = temp.url.appendingPathComponent("Baum.zip")
        try pack(root, to: archive)

        let items = try archiveItems(archive, in: temp.url)
        assertSameItems(items, nfc(try treeItems(root)))
        let opened = try OpenArchive(archive)
        let entries = try opened.directory().entries
        let link = try XCTUnwrap(entries.first { $0.path == "Baum/Absolut" })
        XCTAssertEqual(try ZipData.contents(of: link, from: opened.fd, limit: 1024), Array("/nirgendwo/absolut".utf8))
        XCTAssertThrowsError(try ZipData.contents(of: link, from: opened.fd, limit: 5)) {
            XCTAssertEqual($0 as? ZipDamage, .badData)
        }
        XCTAssertEqual(entries.first { $0.path == "Baum/Zufall.bin" }?.method, 8)
        XCTAssertEqual(entries.first { $0.path == "Baum/Leere Datei.txt" }?.method, 0)
        XCTAssertEqual(entries.first { $0.path == "Baum/Link auf Ordner" }?.method, 0)
        XCTAssertEqual(entries.first { $0.path == "Baum/Leer" }?.kind, .folder)
    }

    // MARK: - ZIP64

    func testZip64FromThreshold() throws {
        let temp = try TempFolder()
        let root = temp.url.appendingPathComponent("Klein")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var content = [UInt8](repeating: 0, count: 3072)
        arc4random_buf(&content, content.count)  // stays 3 KB packed: what follows starts past 1024
        try Data(content).write(to: root.appendingPathComponent("drei.txt"))
        // Small, after the 3 KB: only its offset passes the threshold, as for every entry after 4 GB.
        let small = Array("zwei".utf8)
        try Data(small).write(to: root.appendingPathComponent("zwei.txt"))
        let archive = temp.url.appendingPathComponent("Klein.zip")
        try pack(root, to: archive, zip64Threshold: 1024)

        let test = try runTool("/usr/bin/unzip", ["-tq", archive.path])
        XCTAssertEqual(test.status, 0, test.output)
        let bytes = Array(try Data(contentsOf: archive))
        XCTAssertEqual(Array(bytes[(bytes.count - 42)...].prefix(4)), [0x50, 0x4b, 0x06, 0x07], "ZIP64 locator")
        let entries = try OpenArchive(archive).directory().entries
        XCTAssertEqual(entries.count, 3)
        let file = try XCTUnwrap(entries.first { $0.path == "Klein/drei.txt" })
        XCTAssertEqual(file.size, 3072)
        XCTAssertEqual(try OpenArchive(archive).unpacked(file, in: temp.url), content)
        let after = try XCTUnwrap(entries.first { $0.path == "Klein/zwei.txt" })
        XCTAssertGreaterThan(after.localHeaderOffset, 3072)
        XCTAssertEqual(try OpenArchive(archive).unpacked(after, in: temp.url), small)
        assertOffsetOnlyZip64(bytes, name: "Klein/zwei.txt", offset: after.localHeaderOffset)

        let out = temp.url.appendingPathComponent("ditto")
        let ditto = try runTool("/usr/bin/ditto", ["-x", "-k", archive.path, out.path])
        XCTAssertEqual(ditto.status, 0, ditto.output)
        XCTAssertEqual(Array(try Data(contentsOf: out.appendingPathComponent("Klein/drei.txt"))), content)
        XCTAssertEqual(Array(try Data(contentsOf: out.appendingPathComponent("Klein/zwei.txt"))), small)
    }

    /// The records of an entry whose sizes fit but whose offset does not, read without our reader: a local
    /// header with version 45 and no ZIP64 field, a central record with the offset marker and an 8-byte field.
    private func assertOffsetOnlyZip64(_ bytes: [UInt8], name: String, offset: UInt64, line: UInt = #line) {
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
        let local = Int(offset)
        let nameBytes = Array(name.utf8)
        XCTAssertEqual(u32(local), 0x0403_4b50, line: line)
        XCTAssertEqual(u16(local + 4), 45, "version needed", line: line)
        let localExtra = bytes[(local + 30 + nameBytes.count)...].prefix(u16(local + 28))
        XCTAssertFalse(localExtra.starts(with: [0x01, 0x00]), "no ZIP64 field in the local header", line: line)
        let central = bytes.indices.dropLast(46).first {
            u32($0) == 0x0201_4b50 && bytes[($0 + 46)...].starts(with: nameBytes) && u16($0 + 28) == nameBytes.count
        }
        guard let central else { return XCTFail("no central record for \(name)", line: line) }
        XCTAssertEqual(u16(central + 6), 45, line: line)
        XCTAssertEqual(u32(central + 20), u32(local + 18), "compressed size in the field itself", line: line)
        XCTAssertEqual(u32(central + 24), u32(local + 22), "size in the field itself", line: line)
        XCTAssertNotEqual(u32(central + 24), 0xFFFF_FFFF, line: line)
        XCTAssertEqual(u32(central + 42), 0xFFFF_FFFF, "offset marked", line: line)
        let extra = Array(bytes[(central + 46 + nameBytes.count)...].prefix(u16(central + 30)))
        XCTAssertEqual(Array(extra.prefix(4)), [0x01, 0x00, 0x08, 0x00], "an 8-byte ZIP64 field", line: line)
        XCTAssertEqual(extra.dropFirst(4).prefix(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }, offset, line: line)
    }

    func testZip64From65535Entries() throws {
        let temp = try TempFolder()
        let archive = temp.url.appendingPathComponent("viele.zip")
        let empty = temp.url.appendingPathComponent("leer")
        try Data().write(to: empty)
        let source = open(empty.path, O_RDONLY)
        defer { close(source) }
        let fd = open(archive.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(fd) }
        let writer = ZipWriter(fd: fd, control: OperationControl(), onBytes: { _ in })
        for index in 0..<65_536 {
            try writer.addFile("viele/\(index)", from: source, size: 0, modified: SampleTree.date, mode: 0o644)
        }
        try writer.finish()

        let test = try runTool("/usr/bin/unzip", ["-tq", archive.path])
        XCTAssertEqual(test.status, 0, test.output)
        let entries = try OpenArchive(archive).directory().entries
        XCTAssertEqual(entries.count, 65_536)
        XCTAssertEqual(entries.last?.path, "viele/65535")
        XCTAssertTrue(entries.allSatisfy { $0.size == 0 && $0.kind == .file })
    }

    /// Only with FINDERCHEN_LARGE_TESTS=1: a sparse 5 GB file, a few megabytes of archive.
    func testOver4GB() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FINDERCHEN_LARGE_TESTS"] == "1", "large test")
        let temp = try TempFolder()
        let big = temp.url.appendingPathComponent("gross.bin")
        let size: UInt64 = 5_368_709_120
        let source = open(big.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(source) }
        XCTAssertEqual(ftruncate(source, off_t(size)), 0)
        let archive = temp.url.appendingPathComponent("gross.zip")
        let fd = open(archive.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(fd) }
        let written = Counter()
        let writer = ZipWriter(fd: fd, control: OperationControl(), onBytes: { written.add($0) })
        try writer.addFile("gross.bin", from: source, size: size, modified: SampleTree.date, mode: 0o644)
        try writer.finish()
        XCTAssertEqual(written.value, Int64(size))

        let test = try runTool("/usr/bin/unzip", ["-tq", archive.path])
        XCTAssertEqual(test.status, 0, test.output)
        let opened = try OpenArchive(archive)
        let entry = try XCTUnwrap(opened.directory().entries.first)
        XCTAssertEqual(entry.size, 5_368_709_120)
        XCTAssertLessThan(opened.size, 64 << 20)
        // Unpacked once to nowhere: the 5 GB come out with the right CRC.
        let null = open("/dev/null", O_WRONLY)
        defer { close(null) }
        let unpacked = Counter()
        try ZipData.extract(entry, from: opened.fd, to: null, control: OperationControl(), onBytes: { unpacked.add($0) })
        XCTAssertEqual(unpacked.value, Int64(size))
    }

    // MARK: - Sources that change while they are read (P3)

    func testFileThatShrinksWhileReadIsPackedAsRead() throws {
        let temp = try TempFolder()
        let (url, source) = try randomFile(in: temp.url, bytes: 3 * megabyte)
        defer { close(source) }
        let original = Array(try Data(contentsOf: url))
        let (archive, entries) = try packOne(source, size: 3 * megabyte, in: temp.url) { piece in
            if piece == 1 { XCTAssertEqual(ftruncate(source, off_t(self.megabyte + self.megabyte / 2)), 0) }
        }
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.size, UInt64(megabyte + megabyte / 2))
        XCTAssertEqual(try OpenArchive(archive).unpacked(entry, in: temp.url), Array(original.prefix(megabyte + megabyte / 2)))
        XCTAssertEqual(try runTool("/usr/bin/unzip", ["-tq", archive.path]).status, 0)
    }

    func testFileThatGrowsWhileReadIsPackedAsRead() throws {
        let temp = try TempFolder()
        let (url, source) = try randomFile(in: temp.url, bytes: 2 * megabyte)
        defer { close(source) }
        let more = [UInt8](repeating: 7, count: megabyte)
        let (archive, entries) = try packOne(source, size: 2 * megabyte, in: temp.url) { piece in
            if piece == 1 { XCTAssertEqual(pwrite(source, more, more.count, off_t(2 * self.megabyte)), more.count) }
        }
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.size, UInt64(3 * megabyte))
        XCTAssertEqual(try OpenArchive(archive).unpacked(entry, in: temp.url), Array(try Data(contentsOf: url)))
        XCTAssertEqual(try runTool("/usr/bin/unzip", ["-tq", archive.path]).status, 0)
    }

    func testFileThatGrowsPastItsHeaderThrowsAndLeavesTheArchiveAsBefore() throws {
        let temp = try TempFolder()
        let (_, source) = try randomFile(in: temp.url, bytes: megabyte)
        defer { close(source) }
        let (_, small) = try randomFile(in: temp.url, bytes: 1000, name: "klein")
        defer { close(small) }
        let archive = temp.url.appendingPathComponent("a.zip")
        let fd = open(archive.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(fd) }
        let bytes = Counter()
        let writer = ZipWriter(fd: fd, control: OperationControl(), onBytes: { bytes.add($0) })
        // A header without ZIP64 holds 3 MB here, as it holds 4 GB in real archives.
        writer.smallLimit = UInt64(3 * megabyte)
        let more = [UInt8](repeating: 0, count: 4 * megabyte)
        var pieces = 0
        writer.betweenPieces = {
            pieces += 1
            if pieces == 1 { XCTAssertEqual(pwrite(source, more, more.count, off_t(self.megabyte)), more.count) }
        }
        XCTAssertThrowsError(
            try writer.addFile("wächst", from: source, size: UInt64(megabyte), modified: SampleTree.date, mode: 0o644)
        ) { XCTAssertEqual($0 as? ZipWriteError, .sourceChanged) }
        try writer.addFile("klein", from: small, size: 1000, modified: SampleTree.date, mode: 0o644)
        try writer.finish()

        XCTAssertEqual(bytes.value, 1000, "the failed entry gave its bytes back")
        XCTAssertEqual(try runTool("/usr/bin/unzip", ["-tq", archive.path]).status, 0)
        let opened = try OpenArchive(archive)
        XCTAssertEqual(try opened.directory().entries.map(\.path), ["klein"])
        XCTAssertLessThan(opened.size, 2000, "nothing of the failed entry is left")
    }

    func testUnreadableSourceLeavesTheArchiveAsBefore() throws {
        let temp = try TempFolder()
        let (url, small) = try randomFile(in: temp.url, bytes: 1000)
        defer { close(small) }
        let writeOnly = open(url.path, O_WRONLY)
        defer { close(writeOnly) }
        let archive = temp.url.appendingPathComponent("a.zip")
        let fd = open(archive.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(fd) }
        let writer = ZipWriter(fd: fd, control: OperationControl(), onBytes: { _ in })
        XCTAssertThrowsError(
            try writer.addFile("geht nicht", from: writeOnly, size: 1000, modified: SampleTree.date, mode: 0o644)
        ) { XCTAssertEqual($0 as? ZipWriteError, .sourceUnreadable(EBADF)) }
        try writer.addFile("geht", from: small, size: 1000, modified: SampleTree.date, mode: 0o644)
        try writer.finish()
        XCTAssertEqual(try runTool("/usr/bin/unzip", ["-tq", archive.path]).status, 0)
        XCTAssertEqual(try OpenArchive(archive).directory().entries.map(\.path), ["geht"])
    }

    func testArchiveThatCannotSeekIsRefused() throws {
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&ends), 0)
        defer { ends.forEach { close($0) } }
        let writer = ZipWriter(fd: ends[1], control: OperationControl(), onBytes: { _ in })
        XCTAssertThrowsError(try writer.addFolder("a", modified: SampleTree.date, mode: 0o755)) {
            XCTAssertEqual($0 as? ZipWriteError, .notSeekable)
        }
    }

    func testUnsafeNamesAreRefused() throws {
        let temp = try TempFolder()
        let fd = open(temp.url.appendingPathComponent("a.zip").path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(fd) }
        let writer = ZipWriter(fd: fd, control: OperationControl(), onBytes: { _ in })
        let fused = ["../\u{301}x", "x/\u{600}/.."]  // a "/" fused with a combining or prepended character
        for name in ["", "/abs", "a//b", "a/./b", "../a", "a/..", "a\0b", "a/", String(repeating: "x", count: 65_536)] + fused {
            XCTAssertThrowsError(try writer.addLink(name, target: "x", modified: SampleTree.date, mode: 0o755), name) {
                XCTAssertEqual($0 as? ZipWriteError, .badName)
            }
        }
        XCTAssertNoThrow(try writer.addFolder("a/b", modified: SampleTree.date, mode: 0o755))
    }

    // MARK: - Pause and cancel

    func testPauseStopsWriting() throws {
        let temp = try TempFolder()
        let (_, source) = try randomFile(in: temp.url, bytes: 3 * megabyte)
        defer { close(source) }
        let archive = temp.url.appendingPathComponent("a.zip")
        let fd = open(archive.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(fd) }
        let control = OperationControl()
        let bytes = Counter()
        let paused = expectation(description: "paused after the first piece")
        let bytesWhilePaused = expectation(description: "bytes while paused")
        bytesWhilePaused.isInverted = true
        bytesWhilePaused.assertForOverFulfill = false
        let writer = ZipWriter(fd: fd, control: control, onBytes: { amount in
            if control.isPaused { bytesWhilePaused.fulfill() }
            bytes.add(amount)
        })
        var pieces = 0
        let atPause = Counter()
        writer.betweenPieces = {
            pieces += 1
            if pieces == 1 {
                atPause.add(bytes.value)
                control.pause()
                paused.fulfill()
            }
        }
        let done = expectation(description: "packed")
        let size = UInt64(3 * megabyte)
        DispatchQueue.global().async {
            do {
                try writer.addFile("a", from: source, size: size, modified: SampleTree.date, mode: 0o644)
                try writer.finish()
            } catch {
                XCTFail("\(error)")
            }
            done.fulfill()
        }
        wait(for: [paused], timeout: 30)
        // The span is what is tested: a writer that ignores the pause has the next piece within milliseconds.
        wait(for: [bytesWhilePaused], timeout: 0.5)
        XCTAssertEqual(bytes.value, Int64(megabyte))
        XCTAssertEqual(atPause.value, Int64(megabyte))
        control.resume()
        wait(for: [done], timeout: 30)
        XCTAssertEqual(bytes.value, Int64(3 * megabyte))
        XCTAssertEqual(try runTool("/usr/bin/unzip", ["-tq", archive.path]).status, 0)
    }

    func testCancelEndsWriting() throws {
        let temp = try TempFolder()
        let (_, source) = try randomFile(in: temp.url, bytes: 3 * megabyte)
        defer { close(source) }
        let fd = open(temp.url.appendingPathComponent("a.zip").path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(fd) }
        let control = OperationControl()
        let bytes = Counter()
        let writer = ZipWriter(fd: fd, control: control, onBytes: { bytes.add($0) })
        writer.betweenPieces = { control.cancel() }
        XCTAssertThrowsError(
            try writer.addFile("a", from: source, size: UInt64(3 * megabyte), modified: SampleTree.date, mode: 0o644)
        ) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertEqual(bytes.value, 0)
    }

    func testPauseStopsExtracting() throws {
        let temp = try TempFolder()
        let (archive, entry) = try packedRandomFile(in: temp.url)
        let output = open(temp.url.appendingPathComponent("out").path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(output) }
        let control = OperationControl()
        let bytes = Counter()
        let paused = expectation(description: "paused after the first piece")
        let bytesWhilePaused = expectation(description: "bytes while paused")
        bytesWhilePaused.isInverted = true
        bytesWhilePaused.assertForOverFulfill = false
        var pieces = 0
        let atPause = Counter()
        let done = expectation(description: "unpacked")
        DispatchQueue.global().async {
            do {
                try ZipData.extract(
                    entry, from: archive.fd, to: output, control: control,
                    onBytes: { amount in
                        if control.isPaused { bytesWhilePaused.fulfill() }
                        bytes.add(amount)
                    },
                    betweenPieces: {
                        pieces += 1
                        if pieces == 1 {
                            atPause.add(bytes.value)
                            control.pause()
                            paused.fulfill()
                        }
                    })
            } catch {
                XCTFail("\(error)")
            }
            done.fulfill()
        }
        wait(for: [paused], timeout: 30)
        wait(for: [bytesWhilePaused], timeout: 0.5)
        XCTAssertEqual(bytes.value, atPause.value)
        XCTAssertGreaterThan(atPause.value, 0)
        XCTAssertLessThan(atPause.value, Int64(entry.size), "paused in the middle of the entry")
        control.resume()
        wait(for: [done], timeout: 30)
        XCTAssertEqual(bytes.value, Int64(entry.size))
    }

    func testCancelEndsExtracting() throws {
        let temp = try TempFolder()
        let (archive, entry) = try packedRandomFile(in: temp.url)
        let output = open(temp.url.appendingPathComponent("out").path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(output) }
        let control = OperationControl()
        XCTAssertThrowsError(
            try ZipData.extract(
                entry, from: archive.fd, to: output, control: control, onBytes: { _ in },
                betweenPieces: { control.cancel() })
        ) { XCTAssertTrue($0 is Cancelled) }
        var info = stat()
        fstat(output, &info)
        XCTAssertGreaterThan(info.st_size, 0)
        XCTAssertLessThanOrEqual(info.st_size, off_t(megabyte), "stopped after the first piece")
    }

    func testCancelWhileInputMakesNoOutput() throws {
        let temp = try TempFolder()
        // 3 MB of empty stored blocks and a last one: data that unpacks to nothing at all.
        let blocks = Array([[UInt8]](repeating: [0, 0, 0, 0xFF, 0xFF], count: 3 * megabyte / 5).joined()) + [1, 0, 0, 0xFF, 0xFF]
        var entry = ZipBuilder.Entry.deflated("leer", [])
        entry.data = blocks
        entry.compressedSize = UInt64(blocks.count)
        let (_, archive) = try archiveFile(ZipBuilder(entries: [entry]).bytes, in: temp.url)
        let read = try XCTUnwrap(archive.directory().entries.first)
        XCTAssertEqual(try archive.unpacked(read, in: temp.url), [], "a valid entry")

        let output = open(temp.url.appendingPathComponent("out").path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(output) }
        let control = OperationControl()
        var reads = 0
        XCTAssertThrowsError(
            try ZipData.extract(
                read, from: archive.fd, to: output, control: control, onBytes: { _ in }, betweenPieces: nil,
                afterReading: {
                    reads += 1
                    control.cancel()
                })
        ) { XCTAssertTrue($0 is Cancelled, "\($0)") }
        XCTAssertEqual(reads, 1, "stopped after the first piece read")
    }

    // MARK: - Helpers

    private func randomFile(in folder: URL, bytes count: Int, name: String = "quelle") throws -> (URL, Int32) {
        let url = folder.appendingPathComponent(name)
        var bytes = [UInt8](repeating: 0, count: count)
        arc4random_buf(&bytes, count)
        try Data(bytes).write(to: url)
        let fd = open(url.path, O_RDWR)
        guard fd >= 0 else { throw POSIXError(.ENOENT) }
        return (url, fd)
    }

    /// Packs `source` as the only entry; `betweenPieces` gets the number of the piece just packed.
    private func packOne(
        _ source: Int32, size: Int, in folder: URL, betweenPieces: @escaping (Int) -> Void
    ) throws -> (URL, [ZipEntry]) {
        let archive = folder.appendingPathComponent("a.zip")
        let fd = open(archive.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        defer { close(fd) }
        let writer = ZipWriter(fd: fd, control: OperationControl(), onBytes: { _ in })
        var pieces = 0
        writer.betweenPieces = {
            pieces += 1
            betweenPieces(pieces)
        }
        try writer.addFile("a", from: source, size: UInt64(size), modified: SampleTree.date, mode: 0o644)
        try writer.finish()
        return (archive, try OpenArchive(archive).directory().entries)
    }

    /// An archive with one deflated file of 3 MB random bytes.
    private func packedRandomFile(in folder: URL) throws -> (OpenArchive, ZipEntry) {
        let (_, source) = try randomFile(in: folder, bytes: 3 * megabyte)
        defer { close(source) }
        let (url, entries) = try packOne(source, size: 3 * megabyte, in: folder) { _ in }
        return (try OpenArchive(url), try XCTUnwrap(entries.first))
    }

    /// Name bytes and flags of every central directory record, read without our reader: from the end record
    /// of an archive without comment and without ZIP64.
    private func centralNames(_ bytes: [UInt8]) -> [(name: [UInt8], flags: UInt16)] {
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        let end = bytes.count - 22
        XCTAssertEqual(u32(end), 0x0605_4b50)
        var names: [(name: [UInt8], flags: UInt16)] = []
        var index = u32(end + 16)
        while index < end {
            XCTAssertEqual(u32(index), 0x0201_4b50)
            let length = u16(index + 28)
            names.append((Array(bytes[index + 46..<index + 46 + length]), UInt16(u16(index + 8))))
            index += 46 + length + u16(index + 30) + u16(index + 32)
        }
        return names
    }

    private func contains(_ bytes: [UInt8], _ pattern: [UInt8]) -> Bool {
        bytes.indices.dropLast(pattern.count - 1).contains { bytes[$0..<$0 + pattern.count].elementsEqual(pattern) }
    }
}
