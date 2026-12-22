import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// What leaves a window for a link: a path with a trailing slash names what the link points to, so the Trash, the
/// pasteboard and a drag get the link without one, whatever it points to. A real folder keeps its slash.
@MainActor
final class LinkAddressTests: XCTestCase {
    /// Records every URL that reaches the Trash, then moves the item into the scratch Trash like `FakeTrasher`.
    private final class RecordingTrasher: Trasher, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URL] = []
        let inner: FakeTrasher

        init(folder: URL) { inner = FakeTrasher(folder: folder) }

        var urls: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return seen
        }

        func trash(_ url: URL) throws -> URL {
            lock.lock()
            seen.append(url)
            lock.unlock()
            return try inner.trash(url)
        }
    }

    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let folder: URL
        let trasher: RecordingTrasher

        func item(_ name: String) -> FileItem? { window.model.rows.first { $0.name == name } }
        var trash: URL { scratch.url.appendingPathComponent("trash") }
    }

    /// The links of every kind beside a real folder and a file: `toFolder` → `target/` (with `inner`), `toFile` →
    /// `file.txt`, `dangling` → nothing.
    private func setup() throws -> Setup {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        try scratch.folder("a/target")
        try scratch.file("a/target/inner", size: 3)
        try scratch.file("a/file.txt", size: 3)
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: folder.path + "/toFolder", withDestinationPath: "target")
        try fm.createSymbolicLink(atPath: folder.path + "/toFile", withDestinationPath: "file.txt")
        try fm.createSymbolicLink(atPath: folder.path + "/dangling", withDestinationPath: "nothing")
        var services = try testServices(scratch)
        let trasher = RecordingTrasher(folder: try scratch.folder("trash"))
        services.operations = Services.make(
            supportDirectory: scratch.url.appendingPathComponent("support"), trasher: trasher, finder: nil,
            apps: FakeApps(), viewer: FakeViewer(), pasteboard: scratch.pasteboard()
        ).operations
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.beep = {}
        window.waitForRows(of: folder)
        return Setup(scratch: scratch, services: services, manager: manager, window: window, folder: folder, trasher: trasher)
    }

    private static let links = ["toFolder", "toFile", "dangling"]

    private func assertNoSlash(_ url: URL?, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let url else { return XCTFail("no URL for \(name)", file: file, line: line) }
        XCTAssertFalse(url.hasDirectoryPath, name, file: file, line: line)
        XCTAssertFalse(url.absoluteString.hasSuffix("/"), url.absoluteString, file: file, line: line)
        XCTAssertEqual(url.lastPathComponent, name, file: file, line: line)
    }

    /// The links and the target are where they were: the link itself still points to its target.
    private func assertTargetsUntouched(_ s: Setup, file: StaticString = #filePath, line: UInt = #line) {
        var info = stat()
        XCTAssertEqual(lstat(s.folder.path + "/target", &info), 0, file: file, line: line)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR, "the target is still a folder", file: file, line: line)
        XCTAssertNotNil(FileChecks.info(s.folder.path + "/target/inner"), file: file, line: line)
        XCTAssertNotNil(FileChecks.info(s.folder.path + "/file.txt"), file: file, line: line)
    }

    // MARK: - The Trash

    func testTheTrashGetsEachLinkWithoutASlashAndTheTargetsStay() throws {
        // The Finder's sound at the end of each trash job, expected here: 2 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash, .movedToTrash])
        let s = try setup()
        XCTAssertEqual(s.item("toFolder")?.kind, .folder, "the list sees through the link")
        s.window.list.showSelection(Set(Self.links))
        s.window.moveToTrash(nil)
        waitUntil { s.trasher.urls.count == 3 && s.services.isSettled }
        for name in Self.links {
            assertNoSlash(s.trasher.urls.first { $0.lastPathComponent == name }, name)
            // The link went, as a link.
            var info = stat()
            XCTAssertEqual(lstat(s.trash.path + "/" + name, &info), 0, name)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK, name)
            XCTAssertNil(FileChecks.info(s.folder.path + "/" + name), name)
        }
        assertTargetsUntouched(s)
        // A real folder keeps its slash on its way: nothing changed there.
        s.window.list.showSelection(["target"])
        s.window.moveToTrash(nil)
        waitUntil { s.trasher.urls.count == 4 && s.services.isSettled }
        XCTAssertEqual(s.trasher.urls.last?.hasDirectoryPath, true)
    }

    // MARK: - Pasteboard and drag

    private func written(_ s: Setup) -> [String] {
        (s.services.pasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: .fileURL) }
    }

    func testCopyAndCutWriteEachLinkWithoutASlash() throws {
        let s = try setup()
        let items = (Self.links + ["target"]).compactMap(s.item)
        XCTAssertEqual(items.count, 4)
        for cut in [false, true] {
            s.window.copyToClipboard(items, in: s.folder, cut: cut)
            waitUntil { self.written(s).count == 4 }
            let urls = written(s).compactMap(URL.init(string:))
            for name in Self.links { assertNoSlash(urls.first { $0.lastPathComponent == name }, name) }
            XCTAssertEqual(urls.first { $0.lastPathComponent == "target" }?.hasDirectoryPath, true)
            // Read back as another program reads file URLs.
            let read = s.services.pasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            XCTAssertEqual(read?.filter { !$0.hasDirectoryPath }.map(\.lastPathComponent).sorted(), Self.links.sorted())
            s.services.pasteboard.clearContents()
        }
        assertTargetsUntouched(s)
    }

    func testADragWritesEachLinkWithoutASlash() throws {
        let s = try setup()
        let list = s.window.list
        for name in Self.links + ["target", "file.txt"] {
            let row = try XCTUnwrap(list.items.firstIndex { $0.name == name }, name)
            let written = try XCTUnwrap(list.tableView(list.table, pasteboardWriterForRow: row) as? NSURL) as URL
            let item = try XCTUnwrap(s.item(name))
            if name == "target" {
                XCTAssertTrue(written.hasDirectoryPath)
            } else {
                assertNoSlash(written, name)
            }
            XCTAssertEqual(written.path, s.folder.path + "/" + name)
            // The window's own address for a drag, also under a new name.
            XCTAssertEqual(s.window.dragURL(of: item, in: s.folder), written)
        }
    }

    // MARK: - Quick Look

    func testQuickLookGetsTheLinkByItsOwnAddress() throws {
        let s = try setup()
        for name in Self.links {
            assertNoSlash(PreviewController.Item(file: try XCTUnwrap(s.item(name)), folder: s.folder).url, name)
        }
    }
}
