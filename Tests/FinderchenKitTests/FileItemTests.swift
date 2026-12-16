import XCTest
@testable import FinderchenKit

final class FileItemTests: XCTestCase {
    private func makeItem(name: String) -> FileItem {
        FileItem(
            name: name, displayName: name, kind: .file, isSymlink: false,
            isHidden: false, size: 1, modified: Date(timeIntervalSince1970: 0), fileID: 1)
    }

    func testEquality() {
        XCTAssertEqual(makeItem(name: "a"), makeItem(name: "a"))
        XCTAssertNotEqual(makeItem(name: "a"), makeItem(name: "b"))
    }
}
