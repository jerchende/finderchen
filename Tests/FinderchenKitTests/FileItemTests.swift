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

/// A search hit is a row that knows its folder below the start folder.
final class FileItemHitTests: XCTestCase {
    private func hit(_ name: String, _ location: String, _ kind: FileItem.Kind = .file, link: Bool = false) -> FileItem {
        FileItem(
            name: name, displayName: name, kind: kind, isSymlink: link, isHidden: false,
            size: kind == .file ? 1 : nil, modified: Date(timeIntervalSince1970: 0), fileID: 1,
            location: location)
    }

    func testKeyAndURLOfAHit() throws {
        let root = URL(fileURLWithPath: "/tmp/start", isDirectory: true)
        let plain = hit("b.txt", "x/y")
        XCTAssertEqual(plain.key, "x/y/b.txt")
        XCTAssertEqual(plain.url(in: root).path, "/tmp/start/x/y/b.txt")
        XCTAssertFalse(plain.url(in: root).absoluteString.hasSuffix("/"))
        XCTAssertTrue(hit("d", "x", .folder).url(in: root).absoluteString.hasSuffix("/"))
        XCTAssertFalse(hit("l", "x", .folder, link: true).url(in: root).absoluteString.hasSuffix("/"))
        // A rename replaces only the last part.
        XCTAssertEqual(plain.url(in: root, named: "c.txt").path, "/tmp/start/x/y/c.txt")
        // In the folder view nothing changes.
        let row = hit("a", "")
        XCTAssertEqual(row.key, "a")
        XCTAssertEqual(row.url(in: root).path, "/tmp/start/a")

        let names = ["a:b", "U\u{0308}ber", "line\nbreak", "plain"]
        for first in names {
            for second in names {
                let item = hit(second, first)
                let url = item.url(in: root)
                let key = FileItem.key(of: url, below: root)
                XCTAssertEqual(key?.unicodeScalars.map(\.value), item.key.unicodeScalars.map(\.value))
                XCTAssertEqual(Array(item.key.utf8), Array((first + "/" + second).utf8))
            }
        }
        // A composed name ("Ü", the common form on disk): the URL decomposes it, so the key is equal as a String
        // but not byte-equal. Pinned so that it does not change silently.
        let composed = hit("\u{DC}ber.txt", "\u{DC}")
        let back = FileItem.key(of: composed.url(in: root), below: root)
        XCTAssertEqual(back, composed.key)
        XCTAssertNotEqual(Array(try XCTUnwrap(back).utf8), Array(composed.key.utf8))
        // A name starting with a combining mark right after the slash still matches the prefix.
        let mark = FileItem.key(of: hit("\u{0308}x", "a").url(in: root), below: root)
        XCTAssertEqual(mark, "a/\u{0308}x")

        XCTAssertNil(FileItem.key(of: root, below: root))
        XCTAssertNil(FileItem.key(of: URL(fileURLWithPath: "/tmp/startx/a"), below: root))
        XCTAssertNil(FileItem.key(of: URL(fileURLWithPath: "/tmp/other"), below: root))
        XCTAssertEqual(FileItem.key(of: URL(fileURLWithPath: "/a/b"), below: URL(fileURLWithPath: "/")), "a/b")
    }

    /// Fix round 1, minors 4 and 5: every row address comes from here.
    func testKeyNamedLinkFollowingURLAndPath() throws {
        let root = URL(fileURLWithPath: "/tmp/start", isDirectory: true)
        XCTAssertEqual(hit("b.txt", "x/y").key(named: "c.txt"), "x/y/c.txt")
        XCTAssertEqual(hit("b.txt", "").key(named: "c.txt"), "c.txt", "in a folder only the name")
        XCTAssertEqual(hit("b.txt", "x").key(named: "b.txt"), hit("b.txt", "x").key)

        // Following the link: a folder or package row ends in a slash also as a link; a file never does.
        let link = hit("l", "x", .folder, link: true)
        XCTAssertTrue(link.url(in: root, followingLink: true).absoluteString.hasSuffix("/l/"))
        XCTAssertEqual(link.url(in: root, followingLink: false), link.url(in: root))
        XCTAssertTrue(hit("p", "x", .package).url(in: root, followingLink: true).absoluteString.hasSuffix("/p/"))
        XCTAssertTrue(hit("d", "", .folder).url(in: root, followingLink: true).absoluteString.hasSuffix("/start/d/"))
        XCTAssertFalse(hit("f", "x", .file, link: true).url(in: root, followingLink: true).absoluteString.hasSuffix("/"))
        XCTAssertEqual(link.url(in: root, followingLink: true).path, "/tmp/start/x/l")

        // The path is joined as text: the name keeps its bytes, also a composed one.
        let composed = hit("\u{DC}ber.txt", "\u{DC}")
        XCTAssertEqual(Array(composed.path(in: root).utf8), Array("/tmp/start/\u{DC}/\u{DC}ber.txt".utf8))
        XCTAssertEqual(hit("a", "").path(in: root), "/tmp/start/a")
        XCTAssertEqual(hit("a", "b").path(in: URL(fileURLWithPath: "/")), "/b/a")
        XCTAssertEqual(hit("a", "").path(in: URL(fileURLWithPath: "/tmp/x/../start")), "/tmp/start/a")
    }
}
