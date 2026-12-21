import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Reads folders for the window; the next read of a folder of a given name waits until the test lets it go.
private final class FolderHold: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var armed: String?
    private var held = false

    var isHolding: Bool { lock.lock(); defer { lock.unlock() }; return held }

    func arm(_ name: String) { lock.lock(); armed = name; lock.unlock() }

    func release() { gate.signal() }

    func read(_ url: URL) throws -> [FileItem] {
        lock.lock()
        let hit = armed == url.lastPathComponent
        if hit {
            armed = nil
            held = true
        }
        lock.unlock()
        if hit, gate.wait(timeout: .now() + 30) == .timedOut { XCTFail("a held read was never let go") }
        return try DirectoryReader.read(url)
    }
}

/// Holds a job of the operation center before its work until the test lets it go.
private final class LaneHold: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var holding = false

    var isHolding: Bool { lock.lock(); defer { lock.unlock() }; return holding }

    func hold() {
        lock.lock()
        holding = true
        lock.unlock()
        if gate.wait(timeout: .now() + 30) == .timedOut { XCTFail("a held job was never let go") }
    }

    func release() { gate.signal() }
}

/// The file commands on search hits: two hits share their name, and every command acts on exactly the one the user
/// chose, in its own folder. A real tree in a throwaway folder, the test's own pasteboard, the fake Trash and a
/// recording opener; no window is shown.
@MainActor
final class HitCommandTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let start: URL
        let opened: OpenerLog

        var model: FolderModel { window.model }
        var list: FileListController { window.list }
        func url(_ path: String) -> URL { start.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
        var keys: [String] { model.rows.map(\.key) }
        func row(_ key: String) -> Int? { list.items.firstIndex { $0.key == key } }
        func item(_ key: String) -> FileItem? { list.items.first { $0.key == key } }
        var trashed: [String] {
            let trash = scratch.url.appendingPathComponent("trash")
            return ((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []).sorted()
        }
    }

    /// Every file of the tree has ".txt", so all of them are hits of "x"; the folders are not.
    private nonisolated static let tree = ["x.txt", "a/x.txt", "b/x.txt"]

    private func setup(files: [String] = tree, hold: FolderHold? = nil) throws -> Setup {
        let scratch = try Scratch()
        let start = try scratch.folder("s")
        for path in files { try scratch.file("s/" + path, size: 3) }
        let opened = OpenerLog()
        var services = try testServices(scratch, opened: opened)
        if let hold { services.folderReader = { try hold.read($0) } }
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: start)
        window.waitForRows(of: start)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        window.model.search(for: "x")
        waitUntil { window.model.searchState?.phase == .finished && Set(window.model.rows.map(\.key)) == Set(files) }
        addTeardownBlock { @MainActor in
            // No scan or watcher outlives the test.
            window.model.endSearch()
            waitUntil { window.model.liveScansForTests == 0 && window.model.liveWatchersForTests == 0 }
        }
        return Setup(scratch: scratch, services: services, manager: manager, window: window, start: start, opened: opened)
    }

    private func editor(_ session: RenameSession) -> NSTextView {
        (session.field.currentEditor() as? NSTextView) ?? NSTextView()
    }

    private func type(_ text: String, in session: RenameSession) {
        let editor = editor(session)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange)
    }

    private func command(_ selector: Selector, in session: RenameSession) {
        _ = session.control(session.field, textView: editor(session), doCommandBy: selector)
    }

    private func enter(_ session: RenameSession) { command(#selector(NSResponder.insertNewline(_:)), in: session) }
    private func tab(_ session: RenameSession) { command(#selector(NSResponder.insertTab(_:)), in: session) }
    private func escape(_ session: RenameSession) { command(#selector(NSResponder.cancelOperation(_:)), in: session) }

    /// Selects the hit and opens the field the way ⇧⌘R does. Its Tab may never go on by the time limit.
    private func startRename(_ key: String, in s: Setup, file: StaticString = #filePath, line: UInt = #line) throws -> RenameSession {
        s.list.showSelection([key])
        s.window.renameSelection(nil)
        let session = try XCTUnwrap(s.window.renameSession, "no field for \(key)", file: file, line: line)
        session.settleLimitForTests = 600
        return session
    }

    private func inode(_ url: URL) -> UInt64? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? UInt64(info.st_ino) : nil
    }

    /// Moves a hit out of the tree and puts another file under its key, as another program would.
    private func replace(_ key: String, in s: Setup, keepingOriginalAt aside: URL) throws -> UInt64 {
        try FileManager.default.moveItem(at: s.url(key), to: aside)
        try Data(count: 5).write(to: s.url(key))
        return try XCTUnwrap(inode(s.url(key)))
    }

    // MARK: - Step 1: every command on exactly the chosen hit

    func testTrashTakesExactlyTheChosenHitAndUndoBringsItsRowBack() throws {
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup()
        s.list.showSelection(["b/x.txt"])
        s.window.moveToTrash(nil)
        waitUntil { s.services.isSettled && !s.exists("b/x.txt") }
        XCTAssertEqual(s.trashed, ["x.txt"])
        XCTAssertTrue(s.exists("a/x.txt") && s.exists("x.txt"), "the other hits of that name stay")
        waitUntil { s.keys == ["x.txt", "a/x.txt"] }

        s.window.undoOperation(nil)
        waitUntil { s.exists("b/x.txt") && s.services.isSettled }
        XCTAssertEqual(s.trashed, [])
        // The row comes back, selected where ⌘Z was pressed.
        waitUntil { s.keys == ["x.txt", "a/x.txt", "b/x.txt"] && s.model.selection == ["b/x.txt"] }
        XCTAssertEqual(s.list.selectedItems.map(\.key), ["b/x.txt"])
        XCTAssertNotNil(s.model.searchState, "still searching")
    }

    func testTheRenameFieldLiesOverTheChosenHitAndRenamesItInItsOwnFolder() throws {
        let s = try setup()
        let session = try startRename("b/x.txt", in: s)
        let row = try XCTUnwrap(s.row("b/x.txt"))
        let cell = s.list.table.frameOfCell(atColumn: 0, row: row)
        XCTAssertTrue(cell.insetBy(dx: 0, dy: -1).contains(session.field.frame), "\(session.field.frame) not over \(cell)")
        XCTAssertEqual(session.field.stringValue, "x.txt")
        type("z.txt", in: session)
        enter(session)
        waitUntil { s.exists("b/z.txt") }
        XCTAssertFalse(s.exists("b/x.txt"))
        XCTAssertTrue(s.exists("a/x.txt") && s.exists("x.txt"), "the other hits of that name stay")
        XCTAssertFalse(s.exists("z.txt"), "not renamed into the start folder")
        // Still a hit ("txt"): its row is selected under the new key.
        waitUntil { s.keys.contains("b/z.txt") && s.model.selection == ["b/z.txt"] }
        XCTAssertFalse(s.keys.contains("b/x.txt"))
        XCTAssertFalse(s.model.hasSelectionWish)
    }

    func testCopyWritesTheHitsAddressAndCopyPathItsFullPath() throws {
        let s = try setup()
        let pasteboard = s.services.clipboard.pasteboard
        s.list.showSelection(["b/x.txt"])
        s.window.copy(nil)
        let written = try XCTUnwrap(pasteboard.pasteboardItems?.compactMap { $0.string(forType: .fileURL) })
        XCTAssertEqual(written.compactMap { URL(string: $0)?.path }, [s.url("b/x.txt").path])
        s.window.copyPath(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), s.start.standardizedFileURL.path + "/b/x.txt")
    }

    func testQuickLookGetsTheHitsAddress() throws {
        let s = try setup()
        let panel = FakePanel()
        s.window.preview.panel = panel
        s.list.showSelection(["b/x.txt"])
        s.window.togglePreview(nil)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(s.window.preview.previewItemURLs.map(\.path), [s.url("b/x.txt").path])
    }

    func testDraggingAHitWritesItsAddress() throws {
        let s = try setup()
        let row = try XCTUnwrap(s.row("b/x.txt"))
        let written = try XCTUnwrap(s.list.tableView(s.list.table, pasteboardWriterForRow: row) as? NSURL)
        XCTAssertEqual((written as URL).path, s.url("b/x.txt").path)
    }

    func testOnlyTheRowOfTheCutHitIsPale() throws {
        let s = try setup()
        s.list.showSelection(["b/x.txt"])
        s.window.cut(nil)
        XCTAssertEqual(s.list.cutKeys, ["b/x.txt"])
        for key in Self.tree {
            let row = try XCTUnwrap(s.row(key))
            let cell = try XCTUnwrap(s.list.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NameCellView)
            XCTAssertEqual(cell.dimmed, key == "b/x.txt", key)
        }
    }

    func testDoubleClickOpensTheClickedHit() throws {
        let s = try setup()
        s.list.openClicked(row: try XCTUnwrap(s.row("b/x.txt")), newWindow: false)
        XCTAssertEqual(s.opened.urls.map(\.path), [s.url("b/x.txt").path])
        XCTAssertNotNil(s.model.searchState, "a file opens without ending the search")
    }

    // MARK: - Renaming with Tab, and a hit that leaves

    func testTabGoesOnFromARenamedHitWhetherItStaysOrLeavesWithoutWaitingForTime() throws {
        let s = try setup(files: ["a/x.txt", "b/x.txt", "c/x.txt"])
        XCTAssertEqual(s.keys, ["a/x.txt", "b/x.txt", "c/x.txt"])
        let first = try startRename("a/x.txt", in: s)
        type("x1.txt", in: first)
        tab(first)
        // The limit is 600 s: only the read of the hit's folder lets the field go on.
        waitUntil { s.window.renameSession?.item.key == "b/x.txt" && s.window.renameSession?.phase == .editing }
        XCTAssertTrue(s.exists("a/x1.txt"))
        XCTAssertTrue(s.keys.contains("a/x1.txt"), "still a hit, and shown when the next field opens")
        XCTAssertEqual(s.list.selectedItems.map(\.key), ["b/x.txt"])
        // Nothing of the rename selects anything after Tab chose b.
        waitUntil { !s.model.hasSelectionWish }
        drainMainQueue()
        XCTAssertEqual(s.list.selectedItems.map(\.key), ["b/x.txt"], "only what Tab chose")

        let second = try XCTUnwrap(s.window.renameSession)
        second.settleLimitForTests = 600
        type("anders.md", in: second)
        tab(second)
        // No longer a hit: it leaves the list, and Tab goes on from where it was.
        waitUntil { s.window.renameSession?.item.key == "c/x.txt" && s.window.renameSession?.phase == .editing }
        XCTAssertTrue(s.exists("b/anders.md"))
        XCTAssertEqual(Set(s.keys), ["a/x1.txt", "c/x.txt"])
        waitUntil { !s.model.hasSelectionWish }
        drainMainQueue()
        XCTAssertEqual(s.model.selection, ["c/x.txt"], "only what Tab chose")
        escape(try XCTUnwrap(s.window.renameSession))
        XCTAssertNil(s.window.renameSession)
    }

    func testAHitThatNoLongerMatchesItsNewNameLeavesAndNothingIsSelected() throws {
        let s = try setup()
        // Fix round 3: the order a loaded machine produced, made certain. The rename is done on disk and the list has
        // read the hit's folder again before the operation's end reaches the main thread: the old key is gone, and in
        // a search no wish exists yet (the answer makes it), while the field still waits for the answer.
        let lane = LaneHold()
        s.services.operations.hooks.afterRun = { _ in lane.hold() }
        let session = try startRename("b/x.txt", in: s)
        type("anders.md", in: session)
        enter(session)
        waitUntil { lane.isHolding }
        XCTAssertTrue(s.exists("b/anders.md"))
        s.model.searchFoldersChanged([s.url("b")])
        waitUntil { !s.keys.contains("b/x.txt") }
        XCTAssertEqual(session.phase, .waiting, "the answer is not in yet")
        XCTAssertFalse(s.model.hasSelectionWish, "nor the wish it makes")
        lane.release()
        // What the test is about: the rename's end. Its wish is made with the answer, before the end; it is given up
        // once the hit's folder is read again.
        waitUntil { session.phase == .ended }
        XCTAssertEqual(session.ending, .renamed(to: "anders.md"))
        waitUntil { !s.model.hasSelectionWish }
        XCTAssertEqual(s.keys, ["x.txt", "a/x.txt"])
        XCTAssertEqual(s.model.selection, [])
        XCTAssertEqual(s.list.selectedItems.map(\.key), [])
    }

    /// Minor 6: in a search no wish is made before the answer, so a rename that fails withdraws none, also not
    /// another one that waits (undo's selection, for example).
    func testAFailedRenameOfAHitLeavesAnotherWish() throws {
        let hold = FolderHold()
        let s = try setup(hold: hold)
        try s.scratch.file("s/a/taken.txt", size: 3)
        let session = try startRename("a/x.txt", in: s)
        hold.arm("b")
        s.model.select(whenShown: ["b/x.txt"])
        waitUntil { hold.isHolding }
        type("taken.txt", in: session)
        enter(session)
        waitUntil { session.phase == .editing && session.bubbleText != nil }
        XCTAssertEqual(session.bubbleText, "„taken.txt“ gibt es hier schon.")
        XCTAssertTrue(s.model.hasSelectionWish, "the other wish still waits")
        hold.release()
        waitUntil { !s.model.hasSelectionWish }
        XCTAssertEqual(s.model.selection, ["b/x.txt"])
        escape(session)
    }

    func testOwnChangesReadOnlyTheirFoldersAndNeverSearchAgain() throws {
        let s = try setup()
        let scans = s.model.scansStartedForTests
        let requests = s.model.lastSearchRequest
        // The folder above the start folder, and a look-alike next to it whose path only begins with the start
        // folder's ("…/s2" against "…/s"): no part of the search.
        let sibling = try s.scratch.folder("s2")
        try s.scratch.file("s2/x.txt", size: 3)
        try s.scratch.file("z.txt", size: 3)
        var renamed: Result<URL, FileFailure>?
        Task { renamed = await s.services.operations.rename(sibling.appendingPathComponent("x.txt"), to: "y.txt") }
        waitUntil { renamed != nil && s.services.isSettled }
        renamed = nil
        Task { renamed = await s.services.operations.rename(s.scratch.url.appendingPathComponent("z.txt"), to: "w.txt") }
        waitUntil { renamed != nil && s.services.isSettled }
        drainMainQueue()
        XCTAssertEqual(s.model.lastSearchRequest, requests, "nothing outside the start folder is read")

        renamed = nil
        Task { renamed = await s.services.operations.rename(s.url("x.txt"), to: "y.txt") }
        waitUntil { renamed != nil }
        waitUntil { s.keys.contains("y.txt") && !s.keys.contains("x.txt") }
        renamed = nil
        Task { renamed = await s.services.operations.rename(s.url("b/x.txt"), to: "w.txt") }
        waitUntil { renamed != nil }
        waitUntil { s.keys.contains("b/w.txt") && !s.keys.contains("b/x.txt") }
        XCTAssertEqual(s.model.scansStartedForTests, scans, "the start folder and a folder below it are only read again")
        XCTAssertNotNil(s.model.searchState)
    }

    // MARK: - Step 2: a hit that changed meanwhile (Review Focus 5)

    /// The field is bound to the hit's key and identity, as in a folder: once the list shows that another file took
    /// the key, a commit renames nothing and says the old one is gone.
    func testRenameOnAStaleHitRenamesNothingElse() throws {
        let s = try setup()
        let session = try startRename("b/x.txt", in: s)
        type("y.txt", in: session)
        let aside = s.scratch.url.appendingPathComponent("aside.txt")
        // Enter in the very turn the list shows the newcomer, while the field is still open.
        var pressed = false
        var newcomer: UInt64 = 0
        let shown = s.list.onModelChange
        s.list.onModelChange = { change in
            shown?(change)
            guard !pressed, session.phase == .editing, s.item("b/x.txt")?.fileID == newcomer else { return }
            pressed = true
            self.enter(session)
        }
        newcomer = try replace("b/x.txt", in: s, keepingOriginalAt: aside)
        s.model.searchFoldersChanged([s.url("b")])
        waitUntil { session.phase == .ended && s.services.isSettled }
        XCTAssertTrue(pressed, "the commit came while the field was open")
        XCTAssertFalse(s.exists("b/y.txt"), "the newcomer is not renamed")
        XCTAssertEqual(try Data(contentsOf: s.url("b/x.txt")).count, 5)
        XCTAssertEqual(try Data(contentsOf: aside).count, 3, "the original is untouched")
        XCTAssertTrue(s.exists("a/x.txt") && s.exists("x.txt"))
        XCTAssertEqual(s.list.statusBar.messageText, "„x.txt“ gibt es nicht mehr.")
        XCTAssertNil(s.services.operations.undoAction, "nothing was renamed")
    }

    /// The Trash binds what lies at the address when ⌘⌫ starts it, as in a folder: another file took the selected
    /// hit's key and the list shows it; ⌘⌫ takes that file, never the original elsewhere nor a hit of the same name.
    func testTrashOfAReplacedHitTakesWhatLiesAtItsAddress() throws {
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup()
        s.list.showSelection(["b/x.txt"])
        let aside = s.scratch.url.appendingPathComponent("aside.txt")
        let newcomer = try replace("b/x.txt", in: s, keepingOriginalAt: aside)
        s.model.searchFoldersChanged([s.url("b")])
        waitUntil { s.item("b/x.txt")?.fileID == newcomer }
        XCTAssertEqual(s.model.selection, ["b/x.txt"], "the key stays selected")
        s.window.moveToTrash(nil)
        waitUntil { s.services.isSettled && !s.exists("b/x.txt") }
        XCTAssertEqual(s.trashed, ["x.txt"])
        let trash = s.scratch.url.appendingPathComponent("trash")
        XCTAssertEqual(inode(trash.appendingPathComponent("x.txt")), newcomer)
        XCTAssertEqual(try Data(contentsOf: aside).count, 3, "the original is untouched")
        XCTAssertTrue(s.exists("a/x.txt") && s.exists("x.txt"), "no hit of the same name goes")
        waitUntil { s.keys == ["x.txt", "a/x.txt"] }
    }
}
