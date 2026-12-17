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

    func testFileRootSeesInPlaceEdit() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("f")
        try Data("aaaa".utf8).write(to: file)
        let before = try TreeStamp.read(file)
        try Data("bbbbbb".utf8).write(to: file)
        XCTAssertNotEqual(before, try TreeStamp.read(file), "size")
        let sameSize = try TreeStamp.read(file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 7)], ofItemAtPath: file.path)
        XCTAssertNotEqual(sameSize, try TreeStamp.read(file), "modification date")
    }

    func testSymlinkRootUsesItsOwnAttributes() throws {
        let temp = try TempFolder()
        try temp.file("target", size: 3)
        let link = temp.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target")
        let before = try TreeStamp.read(link)
        try temp.file("target", size: 9)
        XCTAssertEqual(before, try TreeStamp.read(link), "the target is not looked at")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target-longer")
        XCTAssertNotEqual(before, try TreeStamp.read(link))
    }

    func testAddedAndRemovedFilesDeepInTheTreeShowThrough() throws {
        let temp = try tree()
        let deep = try temp.folder("sub/deeper")
        let before = try TreeStamp.read(temp.url)
        try Data().write(to: deep.appendingPathComponent("new"))
        let added = try TreeStamp.read(temp.url)
        XCTAssertNotEqual(before, added)
        try FileManager.default.removeItem(at: deep.appendingPathComponent("new"))
        XCTAssertEqual(before, try TreeStamp.read(temp.url), "folder dates are not part of the stamp")
        XCTAssertNotEqual(added, try TreeStamp.read(temp.url))
    }

    func testDSStoreAndFolderDatesAreIgnored() throws {
        let temp = try tree()
        let before = try TreeStamp.read(temp.url)
        try Data("x".utf8).write(to: temp.url.appendingPathComponent(".DS_Store"))
        try Data("x".utf8).write(to: temp.url.appendingPathComponent("sub/.DS_Store"))
        XCTAssertEqual(before, try TreeStamp.read(temp.url))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 3)], ofItemAtPath: temp.url.appendingPathComponent("sub").path)
        XCTAssertEqual(before, try TreeStamp.read(temp.url))
    }

    /// The AppleDouble header (magic 0x00051607, big endian) and some made-up payload.
    private func appleDouble(_ payload: String) -> Data { Data([0x00, 0x05, 0x16, 0x07]) + Data(payload.utf8) }

    func testAppleDoubleBesideItsFileIsIgnored() throws {
        let temp = try tree()
        try Data("a".utf8).write(to: temp.url.appendingPathComponent("doc.txt"))
        try appleDouble("tags").write(to: temp.url.appendingPathComponent("._doc.txt"))
        try appleDouble("lone").write(to: temp.url.appendingPathComponent("._alone"))
        let before = try TreeStamp.read(temp.url)
        // Tagging on ExFAT rewrites only the companion file.
        try appleDouble("tags and more").write(to: temp.url.appendingPathComponent("._doc.txt"))
        XCTAssertEqual(before, try TreeStamp.read(temp.url))
        try appleDouble("lone, edited").write(to: temp.url.appendingPathComponent("._alone"))
        XCTAssertNotEqual(before, try TreeStamp.read(temp.url), "without its partner it is an ordinary file")
    }

    func testOnlyRealAppleDoubleFilesAreIgnored() throws {
        let temp = try tree()
        try Data("a".utf8).write(to: temp.url.appendingPathComponent("doc.txt"))
        try Data("mine".utf8).write(to: temp.url.appendingPathComponent("._doc.txt"))
        try temp.folder("Foo")
        try temp.folder("._Foo")
        let before = try TreeStamp.read(temp.url)
        try Data("mine, edited".utf8).write(to: temp.url.appendingPathComponent("._doc.txt"))
        XCTAssertNotEqual(before, try TreeStamp.read(temp.url), "a file without the magic is an ordinary file")
        let edited = try TreeStamp.read(temp.url)
        try Data("x".utf8).write(to: temp.url.appendingPathComponent("._Foo/inside.txt"))
        XCTAssertNotEqual(edited, try TreeStamp.read(temp.url), "a folder named like a companion is an ordinary folder")
    }

    func testDeepTreeDoesNotKeepDescriptorsOpen() throws {
        let temp = try TempFolder()
        var folder = temp.url
        for _ in 0..<40 { folder = folder.appendingPathComponent("d", isDirectory: true) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var limits = rlimit()
        getrlimit(RLIMIT_NOFILE, &limits)
        let before = limits
        // Relative to what this process holds right now, so other tests' open files cannot matter. The margin is
        // smaller than the depth, so keeping every folder open during the descent would run out of descriptors.
        let open = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        limits.rlim_cur = rlim_t(open + 20)
        // Lowering the soft limit cannot be undone for other tests in a crash, so restore it directly.
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &limits), 0)
        defer { var restore = before; setrlimit(RLIMIT_NOFILE, &restore) }
        XCTAssertNoThrow(try TreeStamp.read(temp.url))
    }
}
