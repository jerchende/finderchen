import XCTest

@testable import FinderchenKit

/// Only the error mapping is tested; nothing here touches the Trash.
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
}
