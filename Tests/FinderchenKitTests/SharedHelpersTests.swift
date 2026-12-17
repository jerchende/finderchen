import Foundation
import XCTest
@testable import FinderchenKit

final class SharedHelpersTests: XCTestCase {
    func testFileExtension() {
        XCTAssertEqual(fileExtension(of: "Report.PDF"), "pdf")
        XCTAssertEqual(fileExtension(of: "archive.tar.gz"), "gz")
        XCTAssertEqual(fileExtension(of: ".profile"), "")
        XCTAssertEqual(fileExtension(of: "noextension"), "")
        XCTAssertEqual(fileExtension(of: "trailing."), "")
    }

    func testSamePlaceAndContains() {
        let folder = URL(fileURLWithPath: "/tmp/demo/a", isDirectory: true)
        XCTAssertTrue(folder.isSamePlace(as: URL(fileURLWithPath: "/tmp/demo/b/../a")))
        XCTAssertFalse(folder.isSamePlace(as: URL(fileURLWithPath: "/tmp/demo/a2")))
        XCTAssertTrue(folder.contains(folder))
        XCTAssertTrue(folder.contains(URL(fileURLWithPath: "/tmp/demo/a/x/y")))
        XCTAssertFalse(folder.contains(URL(fileURLWithPath: "/tmp/demo/a2/x")), "a name prefix is not a parent")
        XCTAssertTrue(URL(fileURLWithPath: "/").contains(folder))
    }

    func testVolumeKeys() {
        XCTAssertEqual(URL(fileURLWithPath: "/Volumes/Stick/a/b").volumeKey, "/Volumes/Stick")
        XCTAssertEqual(URL(fileURLWithPath: "/Volumes/Stick").mountedVolume, "/Volumes/Stick")
        XCTAssertEqual(URL(fileURLWithPath: "/Users/demo/a").volumeKey, "/")
        XCTAssertNil(URL(fileURLWithPath: "/Volumes").mountedVolume)
    }

    func testClonableNeedsTheSameClonableVolume() throws {
        let temp = try TempFolder()
        try temp.file("a")
        let folder = try temp.folder("in")
        let isAPFS = (try? temp.url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
        XCTAssertEqual(OperationEnvironment.clonable(temp.url.appendingPathComponent("a"), folder), isAPFS)
        XCTAssertFalse(OperationEnvironment.clonable(temp.url.appendingPathComponent("missing"), folder))
    }

    func testFreeBytesOfAFolderAndOfNothing() throws {
        let temp = try TempFolder()
        XCTAssertGreaterThan(try XCTUnwrap(Volumes.freeBytes(of: temp.url)), 0)
        XCTAssertNil(Volumes.freeBytes(of: temp.url.appendingPathComponent("missing", isDirectory: true)))
    }
}
