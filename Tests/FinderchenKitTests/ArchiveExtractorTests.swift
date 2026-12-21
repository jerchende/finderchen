import Darwin
import XCTest

@testable import FinderchenKit

/// Unpacking writes into the provisional folder and nowhere else, whatever the archive says and whatever others do
/// to the folder meanwhile (Review Focus 1).
final class ArchiveExtractorTests: XCTestCase {
    private typealias Hostile = HostileArchives

    private func assertError(
        _ codes: [POSIXErrorCode], file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            guard let code = ($0 as? POSIXError)?.code, codes.contains(code) else {
                return XCTFail("\($0)", file: file, line: line)
            }
        }
    }

    private func attribute(_ path: String) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = getxattr(path, "com.apple.quarantine", &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        return count < 0 ? nil : Data(bytes.prefix(count))
    }

    // MARK: - Nothing outside

    func testRefusedArchivesWriteNothing() throws {
        let archives: [(_ outside: String) -> [ZipBuilder.Entry]] = [
            { _ in [Hostile.file("gut"), Hostile.file("../außerhalb/x")] },
            { _ in [Hostile.file("gut"), Hostile.file("a/../../außerhalb/x")] },
            { [Hostile.file("gut"), Hostile.file($0 + "/x")] },
            { [Hostile.link("l", to: $0), Hostile.file("l/x")] },
            { [Hostile.file("l/x"), Hostile.link("L", to: $0)] },
            { _ in [Hostile.link("l", to: "../außerhalb"), Hostile.folder("l/", mode: 0o040700)] },
            { _ in [Hostile.file("A.txt"), Hostile.file("a.txt")] },
        ]
        for archive in archives {
            let place = try UnpackingPlace()
            let entries = archive(place.outside.path)
            let last = String(decoding: entries[entries.count - 1].name, as: UTF8.self)
            XCTAssertThrowsError(try place.unpack(entries), last) { XCTAssertTrue($0 is ArchiveRefusal.Reason, "\(last): \($0)") }
            XCTAssertEqual(try place.names(), [], last)
            try place.assertOutsideUntouched()
        }
    }

    func testLinkIsCreatedAndItsTargetLeftAlone() throws {
        let place = try UnpackingPlace()
        let targets = ["Ordner": place.outside.path, "Datei": place.outside.path + "/fremd.txt", "Hoch": "../außerhalb"]
        for (name, target) in targets {
            try place.unpack([Hostile.link(name, to: target)])
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: place.folder.path + "/" + name), target)
            XCTAssertEqual(try place.info(name).st_mode & S_IFMT, S_IFLNK)
            XCTAssertEqual(try place.info(name).st_mtimespec.tv_sec, Int(Hostile.date.timeIntervalSince1970))
        }
        try place.assertOutsideUntouched()
    }

    /// Everything goes through the descriptor: the path may lead elsewhere from the first item on.
    func testProvisionalFolderReplacedByLink() throws {
        let place = try UnpackingPlace()
        let moved = place.temp.url.appendingPathComponent("verschoben")
        let calls = HookCount()
        let (from, outside) = (place.folder.path, place.outside.path)
        try place.unpack([Hostile.file("a"), Hostile.file("o/b"), Hostile.folder("o/p/"), Hostile.link("l", to: "a")], afterItem: {
            guard calls.next() == 1 else { return }
            XCTAssertEqual(rename(from, moved.path), 0)
            XCTAssertEqual(symlink(outside, from), 0)
        })
        try place.assertOutsideUntouched()
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: moved.path).sorted(), ["a", "l", "o", "o/b", "o/p"])
    }

    func testSubfolderReplacedByLink() throws {
        let place = try UnpackingPlace()
        let calls = HookCount()
        let (from, outside) = (place.folder.path + "/o", place.outside.path)
        // O_DIRECTORY | O_NOFOLLOW: the open itself refuses the link.
        assertError([.ELOOP, .ENOTDIR]) {
            try place.unpack([Hostile.folder("o/"), Hostile.file("o/x")], afterItem: {
                guard calls.next() == 1 else { return }
                XCTAssertEqual(rename(from, from + "2"), 0)
                XCTAssertEqual(symlink(outside, from), 0)
            })
        }
        try place.assertOutsideUntouched()
    }

    /// Another real folder in its place is no link, and still not ours to fill or to give rights and dates.
    func testSubfolderReplacedByForeignFolder() throws {
        let place = try UnpackingPlace()
        let foreign = try place.temp.folder("fremder Ordner")
        chmod(foreign.path, 0o751)
        let from = place.folder.path + "/o"
        for (swapAfter, entries) in [(1, [Hostile.folder("o/"), Hostile.file("o/x")]), (2, [Hostile.folder("o/"), Hostile.file("y")])] {
            let calls = HookCount()
            assertError([.ESTALE]) {
                try place.unpack(entries, afterItem: {
                    guard calls.next() == swapAfter else { return }
                    XCTAssertEqual(rename(from, from + "\(swapAfter)"), 0)
                    XCTAssertEqual(rename(foreign.path, from), 0)
                })
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: from), [])
            XCTAssertEqual(try place.info("o").st_mode & 0o777, 0o751)
            XCTAssertEqual(rename(from, foreign.path), 0)
        }
    }

    /// The folder is checked as soon as it is open: another one put there right after `mkdirat` gets nothing.
    func testNewFolderReplacedBeforeItIsOpen() throws {
        let place = try UnpackingPlace()
        let foreign = try place.temp.folder("fremder Ordner")
        chmod(foreign.path, 0o751)
        let before = try UnpackingPlace.info(foreign)
        let from = place.folder.path + "/o"
        let archive = try archiveFile(HostileArchives.bytes([Hostile.folder("o/"), Hostile.file("o/x")]), in: place.temp.url).archive
        var extractor = ArchiveExtractor(control: OperationControl(), onBytes: { _ in })
        extractor.afterMkdir = {
            XCTAssertEqual(rename(from, from + "2"), 0)
            XCTAssertEqual(rename(foreign.path, from), 0)
        }
        let plan = try ArchivePlan.make(try archive.directory(), free: nil)
        assertError([.ESTALE]) {
            try extractor.extract(plan, archive: archive.fd, into: place.fd, quarantine: Data("0083;5f000000;Testprogramm;".utf8))
        }
        let after = try place.info("o")
        XCTAssertEqual(after.st_ino, before.st_ino)
        XCTAssertEqual(after.st_mode, before.st_mode)
        XCTAssertEqual(after.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec)
        XCTAssertNotEqual(attribute(from), Data("0083;5f000000;Testprogramm;".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: from), [])
    }

    /// A folder that is open stays the one it was: its files go where it went, and the link in its place is found
    /// when the folder gets its rights.
    func testOpenFolderReplacedByLink() throws {
        let place = try UnpackingPlace()
        let calls = HookCount()
        let (from, outside) = (place.folder.path + "/o", place.outside.path)
        assertError([.ELOOP, .ENOTDIR]) {
            try place.unpack([Hostile.folder("o/"), Hostile.file("o/x"), Hostile.file("o/y")], afterItem: {
                guard calls.next() == 2 else { return }
                XCTAssertEqual(rename(from, from + "2"), 0)
                XCTAssertEqual(symlink(outside, from), 0)
            })
        }
        XCTAssertEqual(calls.value, 3)
        try place.assertOutsideUntouched()
        XCTAssertEqual(try place.names(), ["o", "o2", "o2/x", "o2/y"])
    }

    /// A folder too far up to stay open is opened again, and must still be the one made here.
    func testClosedFolderReplacedByForeignFolder() throws {
        let place = try UnpackingPlace()
        let foreign = try place.temp.folder("fremder Ordner")
        chmod(foreign.path, 0o751)
        let from = place.folder.path + "/a"
        let deep = String(repeating: "a/", count: 40)
        let calls = HookCount()
        assertError([.ESTALE]) {
            try place.unpack([Hostile.file(deep + "x"), Hostile.file("a/y")], afterItem: {
                guard calls.next() == 41 else { return }  // 40 folders and x
                XCTAssertEqual(rename(from, from + "2"), 0)
                XCTAssertEqual(rename(foreign.path, from), 0)
            })
        }
        XCTAssertEqual(calls.value, 41)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: from), [])
        XCTAssertEqual(try place.info("a").st_mode & 0o777, 0o751)
    }

    // MARK: - Nothing overwritten

    /// Exclusive creation has the last word, also about what another program put there.
    func testNothingThereIsOverwritten() throws {
        for entry in [Hostile.file("b"), Hostile.link("b", to: "a"), Hostile.folder("b/")] {
            for planted in ["Datei", "Link", "Ordner"] {
                let place = try UnpackingPlace()
                let path = place.folder.path + "/b"
                let target = place.outside.path + "/fremd.txt"
                switch planted {
                case "Datei": try Data("dazwischen".utf8).write(to: URL(fileURLWithPath: path))
                case "Link": XCTAssertEqual(symlink(target, path), 0)
                default: XCTAssertEqual(mkdir(path, 0o711), 0)
                }
                let before = try place.info("b")
                assertError([.EEXIST]) { try place.unpack([entry]) }
                let after = try place.info("b")
                XCTAssertEqual(after.st_ino, before.st_ino, planted)
                XCTAssertEqual(after.st_ctimespec.tv_nsec, before.st_ctimespec.tv_nsec, planted)
                if planted == "Datei" { XCTAssertEqual(try place.text("b"), "dazwischen") }
                try place.assertOutsideUntouched()
            }
        }
    }

    /// If the plan's key ever missed a pair the volume joins, the second item is an error and the first stays.
    func testNamesTheVolumeJoinsWithoutAPlan() throws {
        let probe = try TempFolder()
        guard pathconf(probe.url.path, _PC_CASE_SENSITIVE) == 0 else { throw XCTSkip("case-sensitive volume") }
        for pair in OddNames.pairs where pair.isSame {
            let files = try UnpackingPlace()
            assertError([.EEXIST]) {
                try files.unpackUnchecked([Hostile.file(pair.first, "erste"), Hostile.file(pair.second, "zweite")])
            }
            XCTAssertEqual(try files.names().count, 1, "\(pair)")
            XCTAssertEqual(try files.text(pair.first), "erste", "\(pair)")

            let folders = try UnpackingPlace()
            assertError([.EEXIST]) {
                try folders.unpackUnchecked([Hostile.folder(pair.first + "/"), Hostile.folder(pair.second + "/")])
            }
            XCTAssertEqual(try folders.names().count, 1, "\(pair)")
        }
        // A file through a link that differs in case: links come last, so the link is what fails.
        let place = try UnpackingPlace()
        assertError([.EEXIST]) {
            try place.unpackUnchecked([Hostile.link("L", to: place.outside.path), Hostile.folder("l/"), Hostile.file("l/x")])
        }
        XCTAssertEqual(try place.names(), ["l", "l/x"])
        try place.assertOutsideUntouched()
    }

    func testPlanWithUnsafeNamesWritesNothing() throws {
        for name in ["../x", "/x", "o/../../x", "./x"] {
            let place = try UnpackingPlace()
            assertError([.EINVAL]) { try place.unpackUnchecked([Hostile.file("a"), Hostile.file(name)]) }
            XCTAssertEqual(try place.names(), [])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: place.temp.url.path).count, 3)
        }
        let place = try UnpackingPlace()
        defer { place.removeNamedFork(in: "o") }
        assertError([.EINVAL]) {
            try place.unpackUnchecked([Hostile.folder("o/"), Hostile.folder("o/..namedfork/"), Hostile.file("o/..namedfork/rsrc")])
        }
        XCTAssertEqual(try place.names(), [], "..namedfork")
        assertError([.EINVAL]) {
            let item = ArchivePlan.Item(components: ["../außerhalb/x"], entry: nil)
            try place.extract(ArchivePlan(items: [item], topLevel: [], totalBytes: 0), try archiveFile([0], in: place.temp.url).archive)
        }
        try place.assertOutsideUntouched()
    }

    // MARK: - Rights, dates, quarantine

    func testRights() throws {
        let place = try UnpackingPlace()
        try place.unpack([
            Hostile.folder("zu/", mode: 0o040000), Hostile.file("zu/setuid", mode: 0o106755), Hostile.folder("zu/innen/", mode: 0o042555),
            Hostile.file("zu/innen/nur lesen", mode: 0o100440), Hostile.file("ohne", mode: nil), Hostile.file("nur Pfad/x"),
            Hostile.folder("ohne Rechte/", mode: nil),
        ])
        let mode = { (path: String) in try place.info(path).st_mode & 0o7777 }
        XCTAssertEqual(try mode("zu"), 0o700)
        XCTAssertEqual(try mode("zu/setuid"), 0o755)
        XCTAssertEqual(try mode("zu/innen"), 0o755)
        XCTAssertEqual(try mode("zu/innen/nur lesen"), 0o440)
        XCTAssertEqual(try place.text("zu/innen/nur lesen"), "Inhalt")

        // What a new file and a new folder get in this process.
        let usual = try TempFolder()
        close(open(usual.url.path + "/datei", O_CREAT | O_WRONLY, 0o666))
        mkdir(usual.url.path + "/ordner", 0o777)
        XCTAssertEqual(try mode("ohne"), try UnpackingPlace.info(usual.url.appendingPathComponent("datei")).st_mode & 0o7777)
        let folder = try UnpackingPlace.info(usual.url.appendingPathComponent("ordner")).st_mode & 0o7777
        XCTAssertEqual(try mode("nur Pfad"), folder)
        XCTAssertEqual(try mode("ohne Rechte"), folder)

        let empty = try UnpackingPlace()
        XCTAssertEqual(try FileChecks.usualFolderMode(in: empty.fd), folder & 0o777 | 0o700)
        XCTAssertEqual(try empty.names(), [], "asked without a trace")
    }

    func testDates() throws {
        let place = try UnpackingPlace()
        let dates = (0..<5).map { Date(timeIntervalSince1970: 900_000_000 + Double($0) * 1_000_000) }
        try place.unpack([
            Hostile.folder("o/", modified: dates[0]), Hostile.folder("o/p/", modified: dates[1]),
            Hostile.file("o/p/x", modified: dates[2]), Hostile.link("o/p/l", to: "x", modified: dates[3]),
            Hostile.file("o/y", modified: dates[4]),
        ])
        for (path, date) in zip(["o", "o/p", "o/p/x", "o/p/l", "o/y"], dates) {
            XCTAssertEqual(try place.info(path).st_mtimespec.tv_sec, Int(date.timeIntervalSince1970), path)
        }
    }

    func testQuarantineOnEveryFileAndFolder() throws {
        let place = try UnpackingPlace()
        let value = Data("0083;5f000000;Testprogramm;".utf8)
        let program = place.folder.path + "/o/programm"
        let seen = HookCount()
        try place.unpack(
            [Hostile.folder("o/"), Hostile.file("o/programm", mode: 0o100755), Hostile.file("nur Pfad/x", mode: 0o100444), Hostile.file("leer", "")],
            quarantine: value,
            onBytes: { _ in
                // The first piece of the content is there: marked already, and not executable yet.
                guard seen.next() == 1 else { return }
                XCTAssertEqual(self.attribute(program), value)
                XCTAssertEqual(try? place.info("o/programm").st_mode & 0o777, 0o600)
            })
        XCTAssertGreaterThan(seen.value, 0)
        XCTAssertEqual(try place.names(), ["leer", "nur Pfad", "nur Pfad/x", "o", "o/programm"])
        for name in try place.names() { XCTAssertEqual(attribute(place.folder.path + "/" + name), value, name) }
    }

    // MARK: - Whole archives

    func testFinderArchiveLeavesNoMetadataFiles() throws {
        let place = try UnpackingPlace()
        let root = try SampleTree.make(in: place.temp.url)
        let url = place.temp.url.appendingPathComponent("ditto.zip")
        let made = try runTool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", root.path, url.path])
        XCTAssertEqual(made.status, 0, made.output)
        let archive = try OpenArchive(url)
        let directory = try archive.directory()
        XCTAssertTrue(directory.entries.contains { $0.path.hasPrefix("__MACOSX/") }, "the archive has metadata")

        let plan = try ArchivePlan.make(directory, free: nil)
        var bytes: Int64 = 0
        try place.extract(plan, archive, onBytes: { bytes += $0 })
        XCTAssertEqual(bytes, plan.totalBytes)
        XCTAssertEqual(plan.topLevel, [SampleTree.rootName])
        let names = try place.names()
        XCTAssertFalse(names.contains { $0.contains("__MACOSX") || $0.contains("._") }, "\(names)")
        let unpacked = try treeItems(place.folder.appendingPathComponent(SampleTree.rootName))
        let expected = try treeItems(root)
        assertSameItems(unpacked, expected)
        XCTAssertEqual(Set(unpacked.keys.map { Array($0.utf8) }), Set(expected.keys.map { Array($0.utf8) }), "name bytes")
    }

    func testErrorInTheMiddle() throws {
        let place = try UnpackingPlace()
        var broken = Hostile.file("o/kaputt")
        broken.data[0] ^= 1
        XCTAssertThrowsError(try place.unpack([Hostile.file("o/gut"), broken, Hostile.file("o/danach"), Hostile.link("l", to: "o")])) {
            XCTAssertEqual($0 as? ZipDamage, .badData)
        }
        XCTAssertEqual(try place.names(), ["o", "o/gut", "o/kaputt"])
        XCTAssertEqual(try place.text("o/gut"), "Inhalt")
    }

    func testLinkTextWithNUL() throws {
        let place = try UnpackingPlace()
        XCTAssertThrowsError(try place.unpack([Hostile.link("l", to: "a\0b")])) { XCTAssertEqual($0 as? ZipDamage, .badData) }
        XCTAssertEqual(try place.names(), [])
    }

    /// Empty files have no pieces, so the check between items is what stops them.
    func testCancelBetweenEmptyFiles() throws {
        let place = try UnpackingPlace()
        let control = OperationControl()
        let calls = HookCount()
        XCTAssertThrowsError(
            try place.unpack((0..<20).map { Hostile.folder("\($0)/") }, control: control,
                afterItem: { if calls.next() == 3 { control.cancel() } })
        ) { XCTAssertTrue($0 is Cancelled, "\($0)") }
        XCTAssertEqual(try place.names().count, 3)
    }

    // MARK: - Names and depth

    func testNameTooLongForTheVolume() throws {
        let place = try UnpackingPlace()
        assertError([.ENAMETOOLONG]) { try place.unpack([Hostile.file(String(repeating: "n", count: 256))]) }
        XCTAssertEqual(try place.names(), [])
    }

    /// Within the archive's limit, but no path of the system leads there: nobody could delete it again.
    func testPathOutOfReachWritesNothing() throws {
        let place = try UnpackingPlace()
        assertError([.ENAMETOOLONG]) { try place.unpack([Hostile.file("gut"), Hostile.file(String(repeating: "a/", count: 511) + "x")]) }
        XCTAssertEqual(try place.names(), [])
    }

    func testDepthCostsNoDescriptors() throws {
        let place = try UnpackingPlace()
        let deep = String(repeating: "a/", count: 300)
        // New descriptors get the lowest free numbers, so the first thousand show every one of a few hundred.
        let openCount = { (0..<Int32(1000)).filter { fcntl($0, F_GETFD) >= 0 }.count }
        let most = HookCount()
        let before = openCount()
        let calls = HookCount()
        try place.unpack([Hostile.file(deep + "x"), Hostile.file("y"), Hostile.file(deep + "z")], afterItem: {
            guard calls.next() % 50 == 0 else { return }
            while most.value < openCount() - before { most.next() }
        })
        XCTAssertGreaterThan(calls.value, 300)
        XCTAssertLessThanOrEqual(most.value, 33, "the archive and 32 folders of 300")
        XCTAssertEqual(try place.text(deep + "x"), "Inhalt")
        XCTAssertEqual(try place.text(deep + "z"), "Inhalt")
    }
}

// MARK: - Helpers

/// The folder an archive is unpacked into, and beside it a folder that nothing may touch.
final class UnpackingPlace {
    let temp: TempFolder
    /// Our provisional folder.
    let folder: URL
    let fd: Int32
    let outside: URL
    private let outsideBefore: [String]

    init() throws {
        temp = try TempFolder()
        folder = temp.url.appendingPathComponent("vorläufig")
        outside = temp.url.appendingPathComponent("außerhalb")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o751])
        try Data("fremd".utf8).write(to: outside.appendingPathComponent("fremd.txt"))
        chmod(outside.appendingPathComponent("fremd.txt").path, 0o640)
        fd = open(folder.path, O_RDONLY | O_DIRECTORY)
        outsideBefore = try Self.state(of: outside)
    }

    deinit { close(fd) }

    /// Plan and extraction as the job runs them.
    func unpack(
        _ entries: [ZipBuilder.Entry], control: OperationControl = OperationControl(), quarantine: Data? = nil,
        onBytes: @escaping (Int64) -> Void = { _ in }, afterItem: (@Sendable () -> Void)? = nil
    ) throws {
        let archive = try archiveFile(HostileArchives.bytes(entries), in: temp.url).archive
        let plan = try ArchivePlan.make(try archive.directory(), free: nil)
        try extract(plan, archive, control: control, quarantine: quarantine, onBytes: onBytes, afterItem: afterItem)
    }

    /// Extraction of items that `ArchivePlan.make` would refuse together.
    func unpackUnchecked(_ entries: [ZipBuilder.Entry], afterItem: (@Sendable () -> Void)? = nil) throws {
        let archive = try archiveFile(HostileArchives.bytes(entries), in: temp.url).archive
        let items = try archive.directory().entries.map { ArchivePlan.Item(components: $0.pathParts[...], entry: $0) }
        try extract(ArchivePlan(items: items, topLevel: [], totalBytes: 0), archive, afterItem: afterItem)
    }

    func extract(
        _ plan: ArchivePlan, _ archive: OpenArchive, control: OperationControl = OperationControl(),
        quarantine: Data? = nil, onBytes: @escaping (Int64) -> Void = { _ in }, afterItem: (@Sendable () -> Void)? = nil
    ) throws {
        try ArchiveExtractor(control: control, onBytes: onBytes, afterItem: afterItem)
            .extract(plan, archive: archive.fd, into: fd, quarantine: quarantine)
    }

    /// Everything in the provisional folder, by its path there.
    func names() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
    }

    /// Takes `folder/..namedfork/rsrc` away by descriptor: no path leads there, so the usual removal would fail.
    func removeNamedFork(in folder: String) {
        let parent = openat(fd, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard parent >= 0 else { return }
        defer { close(parent) }
        let fork = openat(parent, "..namedfork", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fork >= 0 else { return }
        unlinkat(fork, "rsrc", 0)
        close(fork)
        unlinkat(parent, "..namedfork", AT_REMOVEDIR)
    }

    func text(_ path: String) throws -> String {
        String(decoding: try Data(contentsOf: folder.appendingPathComponent(path)), as: UTF8.self)
    }

    func info(_ path: String) throws -> stat { try Self.info(folder.appendingPathComponent(path)) }

    static func info(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info
    }

    /// No new entry, and the same modes, dates, attributes and contents: any change moves `ctime` too.
    func assertOutsideUntouched(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Self.state(of: outside), outsideBefore, "outside", file: file, line: line)
    }

    private static func state(of folder: URL) throws -> [String] {
        let names = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
        return try ([""] + names).map { name in
            let url = name.isEmpty ? folder : folder.appendingPathComponent(name)
            let info = try info(url)
            let text = info.st_mode & S_IFMT == S_IFREG ? String(decoding: try Data(contentsOf: url), as: UTF8.self) : ""
            return "\(name) \(info.st_ino) \(String(info.st_mode, radix: 8)) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) "
                + "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec) \(text)"
        }
    }
}

/// A counter that a `@Sendable` hook may change.
final class HookCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// Counts the call and returns its number, from 1.
    @discardableResult
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
