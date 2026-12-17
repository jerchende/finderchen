import XCTest

@testable import FinderchenKit

final class FileStampTests: XCTestCase {
    func testFileStampReadsSizeAndIdentity() throws {
        let temp = try TempFolder()
        try temp.file("a", size: 12, modified: Date(timeIntervalSince1970: 1_700_000_000))
        let stamp = try FileStamp.read(temp.url.appendingPathComponent("a"))
        XCTAssertEqual(stamp.size, 12)
        XCTAssertEqual(stamp.modified, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(stamp, try FileStamp.read(temp.url.appendingPathComponent("a")))
        try temp.file("b")
        XCTAssertNotEqual(stamp.inode, try FileStamp.read(temp.url.appendingPathComponent("b")).inode)
    }

    func testFileStampDoesNotFollowSymlinks() throws {
        let temp = try TempFolder()
        try temp.file("target", size: 500)
        let link = temp.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target")
        let stamp = try FileStamp.read(link)
        XCTAssertEqual(stamp.size, 6, "length of the link text, not of the target")
        try FileManager.default.createSymbolicLink(atPath: temp.url.appendingPathComponent("dangling").path, withDestinationPath: "x")
        XCTAssertNoThrow(try FileStamp.read(temp.url.appendingPathComponent("dangling")))
    }

    func testMissingFileThrowsGone() throws {
        let temp = try TempFolder()
        XCTAssertThrowsError(try FileStamp.read(temp.url.appendingPathComponent("nope"))) {
            XCTAssertEqual(($0 as? FileFailure)?.reason, .gone)
        }
    }

    private func tree() throws -> TempFolder {
        let temp = try TempFolder()
        let sub = try temp.folder("sub")
        try Data(count: 3).write(to: sub.appendingPathComponent("x"))
        try temp.file("y", size: 5)
        return temp
    }

    func testTreeStampIsStableAndSeesChanges() throws {
        let temp = try tree()
        let before = try TreeStamp.read(temp.url)
        XCTAssertEqual(before, try TreeStamp.read(temp.url))

        let x = temp.url.appendingPathComponent("sub/x")
        try Data(count: 4).write(to: x)
        XCTAssertNotEqual(before, try TreeStamp.read(temp.url), "size")

        let afterSize = try TreeStamp.read(temp.url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 5)], ofItemAtPath: x.path)
        XCTAssertNotEqual(afterSize, try TreeStamp.read(temp.url), "modification date")

        let afterDate = try TreeStamp.read(temp.url)
        try FileManager.default.moveItem(at: x, to: temp.url.appendingPathComponent("sub/x2"))
        XCTAssertNotEqual(afterDate, try TreeStamp.read(temp.url), "name")
    }

    func testTreeStampSeesNanosecondDifferences() throws {
        let temp = try TempFolder()
        try temp.file("a")
        let path = temp.url.appendingPathComponent("a").path
        var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 100), timespec(tv_sec: 1_700_000_000, tv_nsec: 100)]
        XCTAssertEqual(utimensat(AT_FDCWD, path, &times, 0), 0)
        let first = try TreeStamp.read(temp.url)
        times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 200), timespec(tv_sec: 1_700_000_000, tv_nsec: 200)]
        XCTAssertEqual(utimensat(AT_FDCWD, path, &times, 0), 0)
        XCTAssertNotEqual(first, try TreeStamp.read(temp.url))
    }

    func testTreeStampIgnoresFileContents() throws {
        let temp = try TempFolder()
        try Data("aaaa".utf8).write(to: temp.url.appendingPathComponent("f"))
        let path = temp.url.appendingPathComponent("f").path
        var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 5), timespec(tv_sec: 1_700_000_000, tv_nsec: 5)]
        XCTAssertEqual(utimensat(AT_FDCWD, path, &times, 0), 0)
        var folderTimes = times
        XCTAssertEqual(utimensat(AT_FDCWD, temp.url.path, &folderTimes, 0), 0)
        let first = try TreeStamp.read(temp.url)
        try Data("bbbb".utf8).write(to: temp.url.appendingPathComponent("f"))
        XCTAssertEqual(utimensat(AT_FDCWD, path, &times, 0), 0)
        XCTAssertEqual(utimensat(AT_FDCWD, temp.url.path, &folderTimes, 0), 0)
        XCTAssertEqual(first, try TreeStamp.read(temp.url))
    }

    func testTreeStampDoesNotFollowSymlinks() throws {
        let outside = try TempFolder()
        try outside.file("big", size: 10)
        let temp = try TempFolder()
        let link = temp.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: outside.url.path)
        let before = try TreeStamp.read(temp.url)
        try outside.file("more", size: 1)
        XCTAssertEqual(before, try TreeStamp.read(temp.url))
    }

    func testTreeStampDiffersForOtherRoot() throws {
        let first = try tree()
        let second = try tree()
        XCTAssertNotEqual(try TreeStamp.read(first.url), try TreeStamp.read(second.url))
    }

    func testMissingRootThrowsGone() throws {
        let temp = try TempFolder()
        XCTAssertThrowsError(try TreeStamp.read(temp.url.appendingPathComponent("nope"))) {
            XCTAssertEqual(($0 as? FileFailure)?.reason, .gone)
        }
    }
}
