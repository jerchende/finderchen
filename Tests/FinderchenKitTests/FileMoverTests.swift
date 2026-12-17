import XCTest

@testable import FinderchenKit

final class FileMoverTests: XCTestCase {
    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func assertFailure(
        _ reason: FileFailure.Reason, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void
    ) {
        do {
            try body()
            XCTFail("expected \(reason)", file: file, line: line)
        } catch let failure as FileFailure {
            XCTAssertEqual(failure.reason, reason, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    // MARK: - Behaviour shared with the disk image tests

    /// Runs on a temporary folder and, with disk tests enabled, on images of other file systems.
    private func inEveryFolder(_ body: (URL) throws -> Void) throws {
        let temp = try TempFolder()
        try body(temp.url)
        guard ProcessInfo.processInfo.environment["FINDERCHEN_DISK_TESTS"] == "1" else { return }
        for fileSystem in ["ExFAT", "HFS+"] {
            try OwnImage.with(fileSystem: fileSystem) { image in
                try body(image.mountPoint)
            }
        }
    }

    func testTakenTargetIsRefusedAndBothStayUntouched() throws {
        try inEveryFolder { folder in
            let source = folder.appendingPathComponent("one.txt")
            let target = folder.appendingPathComponent("two.txt")
            try "one".write(to: source, atomically: true, encoding: .utf8)
            try "two".write(to: target, atomically: true, encoding: .utf8)
            assertFailure(.taken) { try FileMover.move(source, to: target) }
            XCTAssertEqual(try text(source), "one")
            XCTAssertEqual(try text(target), "two")
            try FileManager.default.removeItem(at: source)
            try FileManager.default.removeItem(at: target)
        }
    }

    func testChangeOfCaseOnly() throws {
        try inEveryFolder { folder in
            let source = folder.appendingPathComponent("a")
            let target = folder.appendingPathComponent("A")
            try "x".write(to: source, atomically: true, encoding: .utf8)
            try FileMover.move(source, to: target)
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.lowercased() == "a" }
            XCTAssertEqual(names, ["A"])
            try FileManager.default.removeItem(at: target)
        }
    }

    func testPlainMoveToFreeName() throws {
        try inEveryFolder { folder in
            let source = folder.appendingPathComponent("free-1")
            let target = folder.appendingPathComponent("free-2")
            try "x".write(to: source, atomically: true, encoding: .utf8)
            try FileMover.move(source, to: target)
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
            XCTAssertEqual(try text(target), "x")
            try FileManager.default.removeItem(at: target)
        }
    }

    // MARK: - Local behaviour

    func testChangeOfUnicodeForm() throws {
        let temp = try TempFolder()
        let composed = "\u{FC}.txt"
        let decomposed = "u\u{308}.txt"
        let source = temp.url.appendingPathComponent(composed)
        try "x".write(to: source, atomically: true, encoding: .utf8)
        try FileMover.move(source, to: temp.url.appendingPathComponent(decomposed))
        let names = try FileManager.default.contentsOfDirectory(atPath: temp.url.path)
        XCTAssertEqual(names.count, 1)
        XCTAssertEqual(Array(names[0].unicodeScalars), Array(decomposed.unicodeScalars))
    }

    /// On APFS a name keeps its bytes; HFS+ and ExFAT store every name decomposed whatever they are given.
    func testPathFormKeepsTheBytesOfTheName() throws {
        let temp = try TempFolder()
        let folder = temp.url
        let composed = folder.path + "/\u{00DC}ber.txt"
        XCTAssertTrue(FileManager.default.createFile(atPath: folder.path + "/source.txt", contents: Data("x".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: folder.path + "/other.txt", contents: Data("y".utf8)))

        try FileMover.move(path: folder.path + "/source.txt", to: composed)

        let names = (FileChecks.names(atPath: folder.path) ?? []).map { Array($0.utf8) }
        XCTAssertTrue(names.contains(Array("\u{00DC}ber.txt".utf8)), "\(names)")
        assertFailure(.taken) { try FileMover.move(path: folder.path + "/other.txt", to: composed) }
    }

    func testPathFormRejectsAZeroByteInTheName() throws {
        let temp = try TempFolder()
        let folder = temp.url.path
        XCTAssertTrue(FileManager.default.createFile(atPath: folder + "/source.txt", contents: Data("x".utf8)))
        let before = FileChecks.names(atPath: folder)

        assertFailure(.invalidName) { try FileMover.move(path: folder + "/source.txt", to: folder + "/cut\u{0}off.txt") }
        assertFailure(.invalidName) { try FileMover.move(path: folder + "/source.txt\u{0}more", to: folder + "/other.txt") }
        XCTAssertEqual(FileChecks.names(atPath: folder), before)
    }

    func testMissingSourceIsGone() throws {
        let temp = try TempFolder()
        assertFailure(.gone) {
            try FileMover.move(temp.url.appendingPathComponent("nope"), to: temp.url.appendingPathComponent("target"))
        }
    }

    func testLockedFileIsLocked() throws {
        let temp = try TempFolder()
        try temp.file("locked")
        let source = temp.url.appendingPathComponent("locked")
        XCTAssertEqual(chflags(source.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(source.path, 0) }
        assertFailure(.locked) { try FileMover.move(source, to: temp.url.appendingPathComponent("other")) }
    }

    func testLockedFolderAroundSourceIsLocked() throws {
        let temp = try TempFolder()
        let folder = try temp.folder("inside")
        try Data().write(to: folder.appendingPathComponent("file"))
        XCTAssertEqual(chflags(folder.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(folder.path, 0) }
        assertFailure(.locked) {
            try FileMover.move(folder.appendingPathComponent("file"), to: folder.appendingPathComponent("renamed"))
        }
    }

    func testLockedTargetFolderIsLocked() throws {
        let temp = try TempFolder()
        try temp.file("file")
        let folder = try temp.folder("target")
        XCTAssertEqual(chflags(folder.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(folder.path, 0) }
        assertFailure(.locked) {
            try FileMover.move(temp.url.appendingPathComponent("file"), to: folder.appendingPathComponent("file"))
        }
    }

    func testFolderWithoutWriteAccessIsNoPermission() throws {
        let temp = try TempFolder()
        let folder = try temp.folder("readonly")
        try Data().write(to: folder.appendingPathComponent("file"))
        XCTAssertEqual(chmod(folder.path, 0o500), 0)
        defer { _ = chmod(folder.path, 0o700) }
        assertFailure(.noPermission) {
            try FileMover.move(folder.appendingPathComponent("file"), to: folder.appendingPathComponent("renamed"))
        }
    }

    func testDanglingSymlinkMovesAsLinkAndCountsAsTaken() throws {
        let temp = try TempFolder()
        let link = temp.url.appendingPathComponent("link")
        let moved = temp.url.appendingPathComponent("moved")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        try FileMover.move(link, to: moved)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: moved.path), "nowhere")
        XCTAssertNil(try? FileManager.default.attributesOfItem(atPath: link.path))

        try temp.file("plain")
        assertFailure(.taken) { try FileMover.move(temp.url.appendingPathComponent("plain"), to: moved) }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: moved.path), "nowhere")
    }

    func testTakenCarriesTheTargetURL() throws {
        let temp = try TempFolder()
        try temp.file("one")
        try temp.file("two")
        let target = temp.url.appendingPathComponent("two")
        do {
            try FileMover.move(temp.url.appendingPathComponent("one"), to: target)
            XCTFail("expected .taken")
        } catch let failure as FileFailure {
            XCTAssertEqual(failure.reason, .taken)
            XCTAssertEqual(failure.url, target)
        }
        let missing = temp.url.appendingPathComponent("missing")
        do {
            try FileMover.move(missing, to: temp.url.appendingPathComponent("free"))
            XCTFail("expected .gone")
        } catch let failure as FileFailure {
            XCTAssertEqual(failure.url, missing, "other reasons keep the source")
        }
    }

    func testFolderIntoItselfOrBelowIsIntoItself() throws {
        let temp = try TempFolder()
        let folder = try temp.folder("outer")
        let inner = try temp.folder("outer/inner")
        assertFailure(.intoItself) { try FileMover.move(folder, to: folder.appendingPathComponent("moved")) }
        assertFailure(.intoItself) { try FileMover.move(folder, to: inner.appendingPathComponent("moved")) }
    }

    func testSymlinkToFolderIsNotFollowed() throws {
        let temp = try TempFolder()
        let real = try temp.folder("real")
        try Data("x".utf8).write(to: real.appendingPathComponent("inner"))
        let link = temp.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real")
        try FileMover.move(link, to: temp.url.appendingPathComponent("link2"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: temp.url.appendingPathComponent("link2").path), "real")
        XCTAssertTrue(FileManager.default.fileExists(atPath: real.appendingPathComponent("inner").path))
    }

    func testDifferentVolumesReportExdev() throws {
        // The temporary folder and /dev are on different file systems, so rename cannot cross.
        let temp = try TempFolder()
        try temp.file("file")
        assertFailure(.other(EXDEV)) {
            try FileMover.move(temp.url.appendingPathComponent("file"), to: URL(fileURLWithPath: "/dev/finderchen-test-target"))
        }
    }

    // MARK: - Disk images

    func testOwnImageIsDetachedWhenTheBodyThrows() throws {
        try requireDiskTests()
        struct Boom: Error {}
        var attachedAfter: Bool?
        var imageForCheck: OwnImage?
        do {
            try OwnImage.with { image in
                imageForCheck = image
                XCTAssertTrue(image.isAttached)
                throw Boom()
            }
            XCTFail("expected the body to throw")
        } catch is Boom {
            attachedAfter = imageForCheck?.isAttached
        }
        XCTAssertEqual(attachedAfter, false)
    }
}
