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

/// The address of a listed item: a path with a trailing slash names what a link points to, so only a real folder
/// gets one.
final class FileItemURLTests: XCTestCase {
    func testOnlyARealFolderEndsInASlashALinkIsAlwaysItself() throws {
        let temp = try TempFolder()
        let fm = FileManager.default
        try temp.folder("target")
        try temp.folder("Real.app")
        try temp.file("file.txt")
        try temp.file("other.txt")
        try fm.createSymbolicLink(atPath: temp.url.appendingPathComponent("toFolder").path, withDestinationPath: "target")
        try fm.createSymbolicLink(atPath: temp.url.appendingPathComponent("toApp").path, withDestinationPath: "Real.app")
        try fm.createSymbolicLink(atPath: temp.url.appendingPathComponent("toFile").path, withDestinationPath: "file.txt")
        try fm.createSymbolicLink(atPath: temp.url.appendingPathComponent("dangling").path, withDestinationPath: "nothing")
        let items = Dictionary(uniqueKeysWithValues: try DirectoryReader.read(temp.url).map { ($0.name, $0) })
        // The listing sees through the links to folders: that is why the address must not go by the kind alone.
        XCTAssertEqual(items["toFolder"]?.kind, .folder)
        XCTAssertEqual(items["toApp"]?.kind, .package)

        let expected: [String: Bool] = [
            "target": true, "Real.app": true, "file.txt": false,
            "toFolder": false, "toApp": false, "toFile": false, "dangling": false,
        ]
        for (name, isFolder) in expected {
            let item = try XCTUnwrap(items[name], name)
            let url = item.url(in: temp.url)
            XCTAssertEqual(url.hasDirectoryPath, isFolder, name)
            XCTAssertEqual(url.absoluteString.hasSuffix("/"), isFolder, name)
            XCTAssertEqual(url.lastPathComponent, name)
            XCTAssertEqual(url.deletingLastPathComponent().path, temp.url.path)
            XCTAssertEqual(url.path, temp.url.path + "/" + name)
            // Under the name a rename gave it a moment ago: the same rule.
            let renamed = item.url(in: temp.url, named: "x")
            XCTAssertEqual(renamed.lastPathComponent, "x")
            XCTAssertEqual(renamed.hasDirectoryPath, isFolder, name)
        }
    }
}
