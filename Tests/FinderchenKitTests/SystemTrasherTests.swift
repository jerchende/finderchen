import XCTest

@testable import FinderchenKit

/// The error mapping and the argument the Trash gets; nothing here touches the Trash.
final class SystemTrasherTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/nowhere/item")

    private func map(_ error: NSError, in folder: URL? = nil) -> FileFailure.Reason {
        SystemTrasher.failure(for: error, url: folder.map { $0.appendingPathComponent("item") } ?? url).reason
    }

    func testUnsupportedBecomesNoTrash() {
        XCTAssertEqual(map(NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)), .noTrash)
    }

    func testPosixUnderlyingErrorKeepsItsCode() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        XCTAssertEqual(map(NSError(domain: NSCocoaErrorDomain, code: 1, userInfo: [NSUnderlyingErrorKey: posix])), .volumeFull)
    }

    func testKnownCocoaCodes() {
        XCTAssertEqual(map(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)), .gone)
        XCTAssertEqual(map(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)), .noPermission)
    }

    func testUnknownErrorKeepsItsCode() {
        XCTAssertEqual(map(NSError(domain: "Other", code: 4711)), .other(4711))
        XCTAssertEqual(map(NSError(domain: "Other", code: Int.max)), .other(Int32.max))
    }

    func testLockedItemAndLockedFolderAreLocked() throws {
        let temp = try TempFolder()
        try temp.file("item")
        let item = temp.url.appendingPathComponent("item")
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        XCTAssertEqual(chflags(item.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertEqual(SystemTrasher.failure(for: error, url: item).reason, .locked)
        XCTAssertEqual(chflags(item.path, 0), 0)

        XCTAssertEqual(chflags(temp.url.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(temp.url.path, 0) }
        XCTAssertEqual(SystemTrasher.failure(for: NSError(domain: "Other", code: 1), url: item).reason, .locked)
    }

    func testPosixPermissionErrorOnLockedItemIsLocked() throws {
        let temp = try TempFolder()
        try temp.file("locked")
        try temp.file("free")
        let locked = temp.url.appendingPathComponent("locked")
        let free = temp.url.appendingPathComponent("free")
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let error = NSError(domain: NSCocoaErrorDomain, code: 1, userInfo: [NSUnderlyingErrorKey: posix])
        XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(locked.path, 0) }
        XCTAssertEqual(SystemTrasher.failure(for: error, url: locked).reason, .locked)
        XCTAssertEqual(SystemTrasher.failure(for: error, url: free).reason, .noPermission)
    }

    // MARK: - The argument

    /// Records what `trashItem` would get and answers with a place in the test folder; never the Trash.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URL] = []
        var urls: [URL] { lock.lock(); defer { lock.unlock() }; return seen }

        func trasher(answer: URL) -> SystemTrasher {
            SystemTrasher(trashItem: { url in
                self.lock.lock()
                self.seen.append(url)
                self.lock.unlock()
                return answer
            })
        }
    }

    func testALinkReachesTheTrashAsItselfWithoutASlashWhateverItPointsTo() throws {
        let temp = try TempFolder()
        let fm = FileManager.default
        try temp.folder("target")
        try temp.file("target/inner")
        try temp.file("file.txt")
        try fm.createSymbolicLink(atPath: temp.url.appendingPathComponent("toFolder").path, withDestinationPath: "target")
        try fm.createSymbolicLink(atPath: temp.url.appendingPathComponent("toFile").path, withDestinationPath: "file.txt")
        try fm.createSymbolicLink(atPath: temp.url.appendingPathComponent("dangling").path, withDestinationPath: "nothing")
        let recorder = Recorder()
        let answer = temp.url.appendingPathComponent("in the trash")
        let trasher = recorder.trasher(answer: answer)
        // Spelled with and without a slash, as a URL from the list, the pasteboard or a drop may come.
        let given: [(URL, String)] = [
            (temp.url.appendingPathComponent("toFolder", isDirectory: true), "toFolder"),
            (temp.url.appendingPathComponent("toFolder", isDirectory: false), "toFolder"),
            (temp.url.appendingPathComponent("toFile", isDirectory: true), "toFile"),
            (temp.url.appendingPathComponent("dangling", isDirectory: true), "dangling"),
            (temp.url.appendingPathComponent("dangling", isDirectory: false), "dangling"),
            (temp.url.appendingPathComponent("target", isDirectory: true), "target"),
            (temp.url.appendingPathComponent("file.txt", isDirectory: false), "file.txt"),
        ]
        for (url, _) in given { XCTAssertEqual(try trasher.trash(url), answer) }
        XCTAssertEqual(recorder.urls.count, given.count)
        for ((url, name), passed) in zip(given, recorder.urls) {
            XCTAssertFalse(passed.hasDirectoryPath, url.absoluteString)
            XCTAssertFalse(passed.absoluteString.hasSuffix("/"), passed.absoluteString)
            XCTAssertFalse(passed.path.hasSuffix("/"), passed.path)
            // Nothing resolved or standardized: only the slash went.
            XCTAssertEqual(passed.path, temp.url.path + "/" + name)
            var expected = url.absoluteString
            if expected.hasSuffix("/") { expected.removeLast() }
            XCTAssertEqual(passed.absoluteString, expected)
        }
        // A seam only: nothing moved.
        for name in ["toFolder", "toFile", "dangling", "target", "target/inner", "file.txt"] {
            XCTAssertNotNil(FileChecks.info(temp.url.path + "/" + name), name)
        }
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: temp.url.path + "/toFolder"), "target")
    }

    func testANameKeepsItsBytesOnItsWayToTheTrash() throws {
        let recorder = Recorder()
        let trasher = recorder.trasher(answer: URL(fileURLWithPath: "/nowhere"))
        // Precomposed and decomposed "é", and bytes a name may hold: only the slash goes.
        for text in ["file:///nowhere/Caf%C3%A9/", "file:///nowhere/Cafe%CC%81/", "file:///nowhere/a%20b%23c%25/"] {
            _ = try trasher.trash(try XCTUnwrap(URL(string: text)))
        }
        XCTAssertEqual(
            recorder.urls.map(\.absoluteString),
            ["file:///nowhere/Caf%C3%A9", "file:///nowhere/Cafe%CC%81", "file:///nowhere/a%20b%23c%25"])
    }

    func testAFailureNamesTheURLItWasGiven() {
        let given = URL(fileURLWithPath: "/nowhere/link", isDirectory: true)
        let trasher = SystemTrasher(trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError) })
        XCTAssertThrowsError(try trasher.trash(given)) {
            XCTAssertEqual(($0 as? FileFailure)?.url, given)
            XCTAssertEqual(($0 as? FileFailure)?.reason, .gone)
        }
        let silent = SystemTrasher(trashItem: { _ in nil })
        XCTAssertThrowsError(try silent.trash(given)) { XCTAssertEqual(($0 as? FileFailure)?.reason, .other(0)) }
    }

    func testTheRealTrashIsNeverReachedUnderTests() {
        let before = SystemTrasher.reachedUnderTests
        let item = URL(fileURLWithPath: "/nowhere/item")
        XCTAssertThrowsError(try SystemTrasher().trash(item)) { XCTAssertEqual(($0 as? FileFailure)?.reason, .other(0)) }
        XCTAssertEqual(SystemTrasher.reachedUnderTests, before + 1)
        // The guard reports this test after its end: that report is the point of this test.
        XCTExpectFailure("the guard reports the reach of the real Trash")
    }
}
