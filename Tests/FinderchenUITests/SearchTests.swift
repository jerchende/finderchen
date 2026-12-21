import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Reads folders for the window: can hold the next read of a folder of a given name until the test lets it go, and
/// can fail the reads of a folder by name.
private final class ScriptedReader: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var armed: String?
    private var held = false
    private var failures: [String: ReadError] = [:]

    var isHolding: Bool { lock.lock(); defer { lock.unlock() }; return held }

    /// The next read of a folder of this name waits.
    func arm(_ name: String) {
        lock.lock()
        armed = name
        held = false
        lock.unlock()
    }

    func release() { gate.signal() }

    func fail(_ name: String, with error: ReadError?) {
        lock.lock()
        failures[name] = error
        lock.unlock()
    }

    func read(_ url: URL) throws -> [FileItem] {
        lock.lock()
        let name = url.lastPathComponent
        let failure = failures[name]
        let hit = armed == name
        if hit {
            armed = nil
            held = true
        }
        lock.unlock()
        if let failure { throw failure }
        if hit, gate.wait(timeout: .now() + 30) == .timedOut { XCTFail("a held read was never let go") }
        return try DirectoryReader.read(url)
    }
}

/// The search in the window: the field, the column "Ort", the texts, the commands that stay off and every way a search
/// ends. Real folders in a throwaway folder, the test's own pasteboard, the fake Trash and a recording opener; the
/// window is never shown and nothing makes a sound.
@MainActor
final class SearchTests: XCTestCase {
    private final class Beeps {
        var count = 0
    }

    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let start: URL
        let opened: OpenerLog
        let reader: ScriptedReader
        let beeps: Beeps

        var model: FolderModel { window.model }
        var list: FileListController { window.list }
        var field: SearchField { window.pathBar.searchField }
        func url(_ path: String) -> URL { start.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
        var keys: [String] { model.rows.map(\.key) }
        func row(_ key: String) -> Int? { list.items.firstIndex { $0.key == key } }
        var firstResponder: NSResponder? { window.window?.firstResponder }
    }

    /// "rech" finds four of them (the hidden one only with hidden files shown); the folder "d/recherche" is a hit and
    /// holds a file that is not.
    private nonisolated static let tree = [
        "rechnung.txt", "a/b/rechnung2.txt", "a/rechts.txt", "c/other.txt", "d/recherche/inner.txt",
        "a/.rechnung-hidden.txt",
    ]
    private nonisolated static let hits: Set<String> = ["rechnung.txt", "a/b/rechnung2.txt", "a/rechts.txt", "d/recherche"]
    private nonisolated static let folderRows = ["a", "c", "d", "rechnung.txt"]

    private func setup(files: [String] = tree, folders: [String] = [], startName: String? = nil) throws -> Setup {
        let scratch = try Scratch()
        let start = try scratch.folder("s")
        for path in files { try scratch.file("s/" + path, size: 3) }
        for path in folders { try scratch.folder("s/" + path) }
        let opened = OpenerLog()
        var services = try testServices(scratch, opened: opened)
        let reader = ScriptedReader()
        services.folderReader = { try reader.read($0) }
        if let startName {
            services.names = DisplayNames(fetch: { $0.lastPathComponent == "s" ? startName : $0.lastPathComponent })
        }
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: start)
        let beeps = Beeps()
        window.beep = { beeps.count += 1 }
        window.waitForRows(of: start)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in
            // No scan or watcher outlives the test.
            window.model.endSearch()
            waitUntil { window.model.liveScansForTests == 0 && window.model.liveWatchersForTests == 0 }
        }
        return Setup(
            scratch: scratch, services: services, manager: manager, window: window, start: start, opened: opened,
            reader: reader, beeps: beeps)
    }

    // MARK: - Helpers

    private func editor(_ s: Setup, file: StaticString = #filePath, line: UInt = #line) throws -> NSTextView {
        try XCTUnwrap(s.field.currentEditor() as? NSTextView, "the search field is not being edited", file: file, line: line)
    }

    /// ⌘F, then the text typed into the field as a user types it.
    private func search(_ text: String, in s: Setup, file: StaticString = #filePath, line: UInt = #line) throws {
        s.window.find(nil)
        try typeIntoField(text, in: s, file: file, line: line)
    }

    private func typeIntoField(_ text: String, in s: Setup, file: StaticString = #filePath, line: UInt = #line) throws {
        let editor = try editor(s, file: file, line: line)
        editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
        editor.insertText(text, replacementRange: editor.selectedRange)
    }

    /// The command a key of the field's editor makes, as the field's delegate sees it.
    private func fieldCommand(_ selector: Selector, in s: Setup) throws {
        // The field's delegate does not look at the text view; the focus may be elsewhere by now.
        _ = s.field.control(s.field, textView: (s.field.currentEditor() as? NSTextView) ?? NSTextView(), doCommandBy: selector)
    }

    private func press(_ characters: String, code: UInt16, in s: Setup) throws {
        let window = try XCTUnwrap(s.window.window)
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        s.list.table.keyDown(with: event)
    }

    private func window_makeFieldFirst(_ s: Setup) { s.window.window?.makeFirstResponder(s.field) }

    private func focusList(_ s: Setup) { s.window.window?.makeFirstResponder(s.list.table) }

    /// The hits of `text` are all shown and the scan has ended.
    private func waitForHits(
        _ keys: Set<String>, of text: String, in s: Setup, file: StaticString = #filePath, line: UInt = #line
    ) {
        waitUntil(file: file, line: line) {
            s.model.searchState?.text == text && s.model.searchState?.phase == .finished && Set(s.keys) == keys
        }
    }

    /// ⌘↑ the way the app gets it: through the main menu's key equivalents, whose items ask the window.
    @discardableResult
    private func commandUp(_ s: Setup, focusingList: Bool = true) throws -> Bool {
        if focusingList { focusList(s) }
        let menu = MainMenu.build()
        func target(_ menu: NSMenu) {
            for item in menu.items {
                if item.action != nil { item.target = s.window }
                if let sub = item.submenu { target(sub) }
            }
        }
        target(menu)
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .numericPad, .function], timestamp: 0,
            windowNumber: s.window.window?.windowNumber ?? 0, context: nil, characters: up, charactersIgnoringModifiers: up,
            isARepeat: false, keyCode: 126))
        return menu.performKeyEquivalent(with: event)
    }

    private func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenuItem(title: "x", action: action, keyEquivalent: "")
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }

    private func settled(_ s: Setup) { waitUntil { s.services.isSettled } }

    /// Every scan and watcher of the window's search has stopped.
    private func waitForNothingRunning(_ s: Setup) {
        waitUntil { s.model.liveScansForTests == 0 && s.model.liveWatchersForTests == 0 }
    }

    private func statusText(_ s: Setup) -> String { s.list.statusBar.countText }

    // MARK: - Step 1: starting, typing and Esc

    func testFindOpensTheFieldWithFocusAndTheTextShowsOnlyHitsWithTheirPlace() throws {
        let s = try setup()
        XCTAssertFalse(s.window.pathBar.isSearchShown)
        XCTAssertEqual(s.list.table.tableColumns.map(\.identifier.rawValue), ["name", "modified", "size", "kind"])
        s.window.find(nil)
        XCTAssertTrue(s.window.pathBar.isSearchShown)
        XCTAssertTrue(s.firstResponder === s.field.currentEditor(), "the field has the focus")
        XCTAssertNil(s.model.searchState, "no text, no search")

        try typeIntoField("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        XCTAssertEqual(s.list.table.tableColumns.map(\.identifier.rawValue), ["name", "location", "modified", "size", "kind"])
        XCTAssertEqual(s.list.table.tableColumns[1].title, "Ort")
        func place(_ key: String) throws -> String {
            let row = try XCTUnwrap(s.row(key))
            let column = try XCTUnwrap(s.list.table.tableColumns.firstIndex { $0.identifier.rawValue == "location" })
            return try XCTUnwrap(s.list.table.view(atColumn: column, row: row, makeIfNecessary: true) as? TextCellView).text
        }
        XCTAssertEqual(try place("a/b/rechnung2.txt"), "a › b")
        XCTAssertEqual(try place("a/rechts.txt"), "a")
        XCTAssertEqual(try place("d/recherche"), "d")
        XCTAssertEqual(try place("rechnung.txt"), "s", "directly in the start folder: its name")
        XCTAssertEqual(statusText(s), "4 Treffer")
        XCTAssertEqual(s.list.statusBar.chipText, nil, "no filter chip")
        waitUntil { s.window.window?.title == "Suche „rech“ in s" }
    }

    func testTypingInTheListGoesToTheFieldAndTheFocusWithIt_BackspaceShortens() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        focusList(s)
        try press("n", code: 45, in: s)
        XCTAssertEqual(s.field.stringValue, "rechn")
        XCTAssertTrue(s.firstResponder === s.field.currentEditor(), "the focus moved to the field")
        XCTAssertEqual(s.model.filter, "", "no filter runs beside the search")
        waitForHits(["rechnung.txt", "a/b/rechnung2.txt"], of: "rechn", in: s)
        XCTAssertEqual(statusText(s), "2 Treffer")

        focusList(s)
        try press("\u{7F}", code: 51, in: s)
        XCTAssertEqual(s.field.stringValue, "rech")
        XCTAssertTrue(s.firstResponder === s.list.table, "the Rücktaste leaves the focus where it is")
        waitForHits(Self.hits, of: "rech", in: s)
    }

    func testDownAndReturnInTheFieldChooseTheFirstHitAndOpenNothing() throws {
        let s = try setup()
        try search("rechn", in: s)
        // Files only: what a wrong Return would open is recorded.
        waitForHits(["rechnung.txt", "a/b/rechnung2.txt"], of: "rechn", in: s)
        let first = try XCTUnwrap(s.list.items.first).key
        try fieldCommand(#selector(NSResponder.moveDown(_:)), in: s)
        XCTAssertEqual(s.list.selectedItems.map(\.key), [first])
        XCTAssertTrue(s.firstResponder === s.list.table)

        s.list.showSelection([])
        s.window.find(nil)
        try fieldCommand(#selector(NSResponder.insertNewline(_:)), in: s)
        XCTAssertEqual(s.list.selectedItems.map(\.key), [first])
        XCTAssertTrue(s.firstResponder === s.list.table)
        XCTAssertTrue(s.opened.urls.isEmpty, "nothing opens")
        XCTAssertNotNil(s.model.searchState, "the search goes on")
        XCTAssertEqual(s.beeps.count, 0)
    }

    func testEscInTheFieldAndInTheListShowTheFolderWithTheSelectionFromBefore() throws {
        let s = try setup()
        for (round, fromField) in [true, false].enumerated() {
            s.list.showSelection(["c"])
            try search("rech", in: s)
            waitForHits(Self.hits, of: "rech", in: s)
            waitUntil { s.window.window?.title == "Suche „rech“ in s" }
            if fromField {
                try fieldCommand(#selector(NSResponder.cancelOperation(_:)), in: s)
            } else {
                focusList(s)
                try press("\u{1B}", code: 53, in: s)
            }
            XCTAssertNil(s.model.searchState, "round \(round)")
            XCTAssertFalse(s.window.pathBar.isSearchShown)
            XCTAssertEqual(s.list.table.tableColumns.map(\.identifier.rawValue), ["name", "modified", "size", "kind"])
            XCTAssertEqual(s.keys, Self.folderRows)
            XCTAssertEqual(s.list.selectedItems.map(\.key), ["c"], "the selection from before")
            XCTAssertTrue(s.firstResponder === s.list.table)
            waitForNothingRunning(s)
            waitUntil { s.window.window?.title == "s" }
        }
    }

    func testEscRightAfterTheTypingNeverStartsASearch() throws {
        let s = try setup()
        let scans = s.model.scansStartedForTests
        let turns = s.model.searchStartTurnsForTests
        try search("rech", in: s)
        XCTAssertNotNil(s.model.searchState)
        try fieldCommand(#selector(NSResponder.cancelOperation(_:)), in: s)
        XCTAssertNil(s.model.searchState)
        // The model's pause after the typing has run its course: its turn came, and started nothing.
        waitUntil { s.model.searchStartTurnsForTests == turns + 1 }
        XCTAssertNil(s.model.searchState)
        XCTAssertEqual(s.model.scansStartedForTests, scans, "no scan started after Esc")
        XCTAssertEqual(s.model.liveScansForTests, 0)
        XCTAssertEqual(s.model.liveWatchersForTests, 0)
    }

    func testEmptyingTheTextEndsTheSearchAndKeepsTheField() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let editor = try editor(s)
        editor.selectAll(nil)
        editor.delete(nil)
        XCTAssertNil(s.model.searchState)
        XCTAssertTrue(s.window.pathBar.isSearchShown, "the field stays for the next text")
        XCTAssertEqual(s.keys, Self.folderRows)
    }

    func testTheStartFolderRowsAreCurrentAtOnceWhenTheSearchEnds() throws {
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        focusList(s)
        s.list.showSelection(["rechnung.txt"])
        s.window.moveToTrash(nil)
        waitUntil { s.services.isSettled && !s.exists("rechnung.txt") }
        waitUntil { !s.keys.contains("rechnung.txt") }
        let token = s.model.loadToken
        focusList(s)
        try press("\u{1B}", code: 53, in: s)
        XCTAssertNil(s.model.searchState)
        // At once, before the run loop turns: a read of the start folder began with the end of the search, or waits
        // for the one the folder's own watcher has running (it cannot start two). Not the watcher's read some time later.
        XCTAssertTrue(s.model.loadToken == token + 1 || s.model.reloadQueuedForTests, "the end of the search reads the start folder")
        waitUntil { s.model.state == .loaded && s.keys == ["a", "c", "d"] }
    }

    func testTheEndOfTheSearchQueuesItsReadWhileAnotherReadOfTheStartFolderRuns() throws {
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        focusList(s)
        s.list.showSelection(["rechnung.txt"])
        s.window.moveToTrash(nil)
        waitUntil { s.services.isSettled && !s.exists("rechnung.txt") }
        waitUntil { !s.keys.contains("rechnung.txt") }
        // The search is finished: the only read of "s" now is the load this starts, and it holds.
        waitUntil { s.model.searchState?.phase == .finished }
        s.reader.arm("s")
        s.model.startLoadForTests()
        waitUntil { s.reader.isHolding }
        let token = s.model.loadToken
        focusList(s)
        try press("\u{1B}", code: 53, in: s)
        XCTAssertNil(s.model.searchState)
        XCTAssertTrue(s.model.loadToken == token + 1 || s.model.reloadQueuedForTests, "the end of the search reads the start folder")
        s.reader.release()
        waitUntil { s.model.state == .loaded && s.keys == ["a", "c", "d"] }
    }

    // MARK: - Step 2: every way a search ends

    private func assertEnded(_ s: Setup, at folder: URL, file: StaticString = #filePath, line: UInt = #line) {
        s.window.waitForRows(of: folder, file: file, line: line)
        XCTAssertNil(s.model.searchState, file: file, line: line)
        XCTAssertFalse(s.window.pathBar.isSearchShown, file: file, line: line)
        XCTAssertEqual(s.list.table.tableColumns.map(\.identifier.rawValue), ["name", "modified", "size", "kind"], file: file, line: line)
        waitForNothingRunning(s)
    }

    func testAnotherFolderFromTheSidebarEndsTheSearch() throws {
        let s = try setup()
        let target = try s.scratch.folder("elsewhere")
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.window.openFromSidebar(target, newWindow: false)
        assertEnded(s, at: target)
    }

    func testAnotherFolderFromThePathBarEndsTheSearch() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let segments = PathSegments.folders(for: s.start)
        s.window.pathBar.clickSegment(at: segments.count - 2)
        assertEnded(s, at: s.start.deletingLastPathComponent())
    }

    func testCommandUpInAFolderWindowGoesUp() throws {
        let s = try setup()
        XCTAssertTrue(try commandUp(s))
        s.window.waitForRows(of: s.start.deletingLastPathComponent())
        XCTAssertEqual(s.list.selectedItems.map(\.key), ["s"], "the folder it came from is chosen")
    }

    func testCommandUpInASearchWithNoHitChosenEndsItAndGoesUp() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        XCTAssertEqual(s.list.selectedItems.count, 0)
        XCTAssertTrue(try commandUp(s))
        assertEnded(s, at: s.start.deletingLastPathComponent())
    }

    func testCommandUpInASearchWithTwoHitsChosenEndsItAndGoesUp() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.list.showSelection(["a/rechts.txt", "rechnung.txt"])
        XCTAssertTrue(try commandUp(s))
        assertEnded(s, at: s.start.deletingLastPathComponent())
    }

    func testOpeningAFolderHitLeavesTheSearchAndBackReturnsToTheStartFolderWithoutOne() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let scans = s.model.scansStartedForTests
        s.list.openClicked(row: try XCTUnwrap(s.row("d/recherche")), newWindow: false)
        let inside = s.url("d/recherche")
        assertEnded(s, at: inside)
        XCTAssertEqual(s.keys, ["inner.txt"])
        s.window.goBack(nil)
        assertEnded(s, at: s.start)
        waitUntil { s.keys == Self.folderRows }
        XCTAssertEqual(s.model.scansStartedForTests, scans, "no search came back with Back")
    }

    func testClosingTheWindowStopsTheScanAndTheWatcher() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        waitUntil { s.model.liveWatchersForTests == 1 }
        s.window.window?.close()
        waitForNothingRunning(s)
        XCTAssertNil(s.model.searchState)
    }

    func testTwoWindowsSearchOnTheirOwnAndOneEndingLeavesTheOther() throws {
        let first = try setup()
        let second = first.manager.newWindow(at: first.start)
        second.waitForRows(of: first.start)
        try search("rech", in: first)
        waitForHits(Self.hits, of: "rech", in: first)
        second.find(nil)
        let editor = try XCTUnwrap(second.pathBar.searchField.currentEditor() as? NSTextView)
        editor.insertText("rechn", replacementRange: editor.selectedRange)
        waitUntil {
            second.model.searchState?.text == "rechn" && second.model.searchState?.phase == .finished
                && Set(second.model.rows.map(\.key)) == ["rechnung.txt", "a/b/rechnung2.txt"]
        }
        waitUntil { first.model.liveWatchersForTests == 1 && second.model.liveWatchersForTests == 1 }
        try fieldCommand(#selector(NSResponder.cancelOperation(_:)), in: first)
        XCTAssertNil(first.model.searchState)
        waitUntil { first.model.liveWatchersForTests == 0 && first.model.liveScansForTests == 0 }
        XCTAssertEqual(second.model.searchState?.text, "rechn", "the other window goes on")
        XCTAssertEqual(second.model.liveWatchersForTests, 1)
        XCTAssertEqual(second.model.rows.count, 2)
        second.model.endSearch()
        waitUntil { second.model.liveWatchersForTests == 0 && second.model.liveScansForTests == 0 }
    }

    func testNewWindowFromASearchingWindowOpensTheStartFolderWithoutASearch() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.window.newBrowserWindow(nil)
        waitUntil { s.manager.controllers.count == 2 }
        let opened = try XCTUnwrap(s.manager.controllers.last)
        XCTAssertFalse(opened === s.window)
        opened.waitForRows(of: s.start)
        XCTAssertNil(opened.model.searchState)
        XCTAssertFalse(opened.pathBar.isSearchShown)
        XCTAssertEqual(opened.model.rows.map(\.key), Self.folderRows)
        XCTAssertNotNil(s.model.searchState, "the first window searches on")
    }

    // MARK: - Step 3: commands

    func testPasteMoveHereAndNewFolderAreOffWhileSearching() throws {
        let s = try setup()
        let source = try s.scratch.file("outside.txt", size: 3)
        s.services.clipboard.copy([source])
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        focusList(s)
        let paste = menuItem(#selector(NSText.paste(_:)))
        let moveHere = menuItem(#selector(BrowserActions.moveItemsHere(_:)))
        let newFolder = menuItem(#selector(BrowserActions.newFolder(_:)))
        XCTAssertFalse(s.window.validateMenuItem(paste))
        XCTAssertFalse(s.window.validateMenuItem(moveHere))
        XCTAssertFalse(s.window.validateMenuItem(newFolder))

        s.window.paste(nil)
        s.window.moveItemsHere(nil)
        s.window.newFolder(nil)
        XCTAssertEqual(s.beeps.count, 3, "each key goes to the one place that refuses")
        XCTAssertTrue(s.services.operations.jobs.isEmpty)
        drainMainQueue()
        XCTAssertFalse(s.exists("outside.txt") || s.exists("Neuer Ordner"), "nothing was made")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        // The same commands are on in the folder: the offs above are the search's.
        try fieldCommand(#selector(NSResponder.cancelOperation(_:)), in: s)
        XCTAssertTrue(s.window.validateMenuItem(paste))
        XCTAssertTrue(s.window.validateMenuItem(moveHere))
        XCTAssertTrue(s.window.validateMenuItem(newFolder))
    }

    func testTheContextMenuHasNoPasteAndNoNewFolderWhileSearching() throws {
        let s = try setup()
        s.services.clipboard.copy([try s.scratch.file("outside.txt", size: 3)])
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let free = s.list.contextMenu(forRow: -1)
        for item in free.items where item.title == "Einfügen" || item.title == "Neuer Ordner" {
            XCTAssertFalse(item.isEnabled, item.title)
        }
        let hit = s.list.contextMenu(forRow: try XCTUnwrap(s.row("a/rechts.txt")))
        for item in hit.items where item.title == "Einfügen" || item.title == "Neuer Ordner" {
            XCTAssertFalse(item.isEnabled, item.title)
        }
        XCTAssertTrue(hit.items.contains { $0.title == "In den Papierkorb" && $0.isEnabled }, "a hit can still go to the Trash")
    }

    func testADropOnTheFreeAreaTakesNothingAndOnAFolderHitGoesIntoThatFolder() throws {
        let s = try setup()
        let outside = try s.scratch.file("outside/m.txt", size: 3)
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let drag = FakeDrag([outside], on: s.scratch.pasteboard())
        // Asked as AppKit does while the mouse moves, until the background has spoken: an answer before that is
        // empty for every target, so it would prove nothing.
        var hovered: NSDragOperation = .move
        let deadline = Date().addingTimeInterval(30)
        repeat {
            hovered = s.list.tableView(s.list.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on)
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        } while s.window.drops.isAskingAny(drag) && Date() < deadline
        XCTAssertFalse(s.window.drops.isAskingAny(drag), "timed out")
        hovered = s.list.tableView(s.list.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on)
        XCTAssertEqual(hovered, [])
        XCTAssertFalse(s.list.tableView(s.list.table, acceptDrop: drag, row: -1, dropOperation: .on))
        XCTAssertTrue(s.services.operations.jobs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertFalse(s.exists("m.txt"))

        let row = try XCTUnwrap(s.row("d/recherche"))
        var offered: NSDragOperation = []
        waitUntil {
            offered = s.list.tableView(s.list.table, validateDrop: drag, proposedRow: row, proposedDropOperation: .on)
            return offered == .move
        }
        XCTAssertTrue(s.list.tableView(s.list.table, acceptDrop: drag, row: row, dropOperation: .on))
        waitUntil { s.exists("d/recherche/m.txt") && s.services.isSettled }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path), "moved")
        XCTAssertFalse(s.exists("m.txt"), "not into the start folder")
    }

    func testTheFreeAreaTakesADropAgainInTheFolder() throws {
        let s = try setup()
        let outside = try s.scratch.file("outside/m.txt", size: 3)
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        try fieldCommand(#selector(NSResponder.cancelOperation(_:)), in: s)
        let drag = FakeDrag([outside], on: s.scratch.pasteboard())
        waitUntil {
            s.list.tableView(s.list.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on) == .move
        }
        XCTAssertTrue(s.list.tableView(s.list.table, acceptDrop: drag, row: -1, dropOperation: .on))
        waitUntil { s.exists("m.txt") && s.services.isSettled }
    }

    func testShowInFolderInTheContextMenuOnlyWithExactlyOneHit() throws {
        let s = try setup()
        XCTAssertFalse(titles(s.list.contextMenu(forRow: try XCTUnwrap(s.row("a")))).contains("Im Ordner zeigen"), "not in a folder")
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.list.table.selectRowIndexes(
            IndexSet([try XCTUnwrap(s.row("a/rechts.txt")), try XCTUnwrap(s.row("rechnung.txt"))]), byExtendingSelection: false)
        let two = s.list.contextMenu(forRow: try XCTUnwrap(s.row("a/rechts.txt")))
        XCTAssertFalse(titles(two).contains("Im Ordner zeigen"), "two hits chosen")
        s.list.table.selectRowIndexes([], byExtendingSelection: false)
        let one = s.list.contextMenu(forRow: try XCTUnwrap(s.row("a/b/rechnung2.txt")))
        let index = try XCTUnwrap(titles(one).firstIndex(of: "Im Ordner zeigen"))
        one.fire(at: index)
        s.window.waitForRows(of: s.url("a/b"))
        XCTAssertNil(s.model.searchState, "the search ended")
        XCTAssertFalse(s.window.pathBar.isSearchShown)
        waitUntil { s.model.selection == ["rechnung2.txt"] && s.list.selectedItems.map(\.key) == ["rechnung2.txt"] }
        waitForNothingRunning(s)
    }

    func testShowInFolderOfAHitInTheStartFolderShowsTheStartFolder() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.list.showSelection(["rechnung.txt"])
        let item = menuItem(#selector(BrowserActions.showInFolder(_:)))
        XCTAssertTrue(s.window.validateMenuItem(item))
        s.window.showInFolder(nil)
        XCTAssertNil(s.model.searchState)
        XCTAssertEqual(s.model.folder.standardizedFileURL, s.start.standardizedFileURL)
        XCTAssertEqual(s.list.selectedItems.map(\.key), ["rechnung.txt"])
        XCTAssertFalse(s.window.pathBar.isSearchShown)
        waitForNothingRunning(s)
    }

    func testCommandUpInTheSearchFieldGoesUpAndEndsTheSearchWithNoHitChosen() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        XCTAssertNotNil(s.field.currentEditor(), "the cursor is in the search field")
        XCTAssertTrue(try commandUp(s, focusingList: false))
        assertEnded(s, at: s.start.deletingLastPathComponent())
    }

    func testCommandUpInTheSearchFieldWithOneHitChosenShowsItsFolder() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.list.showSelection(["a/rechts.txt"])
        window_makeFieldFirst(s)
        XCTAssertNotNil(s.field.currentEditor(), "the cursor is in the search field")
        XCTAssertTrue(try commandUp(s, focusingList: false))
        s.window.waitForRows(of: s.url("a"))
        XCTAssertNil(s.model.searchState)
        waitUntil { s.list.selectedItems.map(\.key) == ["rechts.txt"] }
        waitForNothingRunning(s)
    }

    func testCommandUpInTheRenameFieldStaysInTheText() throws {
        let s = try setup()
        focusList(s)
        s.list.showSelection(["a"])
        s.window.renameSelection(nil)
        let session = try XCTUnwrap(s.window.renameSession)
        XCTAssertNotNil(session.field.currentEditor())
        _ = try commandUp(s, focusingList: false)
        drainMainQueue()
        XCTAssertEqual(s.model.requestedFolder.standardizedFileURL, s.start.standardizedFileURL, "the text keeps the key")
        XCTAssertNotNil(s.window.renameSession)
    }

    func testCommandUpWithOneHitChosenShowsItsFolder() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let show = menuItem(#selector(BrowserActions.showInFolder(_:)))
        XCTAssertFalse(s.window.validateMenuItem(show), "no hit chosen")
        s.list.showSelection(["a/rechts.txt", "rechnung.txt"])
        XCTAssertFalse(s.window.validateMenuItem(show), "two hits chosen")
        s.list.showSelection(["a/rechts.txt"])
        XCTAssertTrue(s.window.validateMenuItem(show))
        XCTAssertTrue(try commandUp(s))
        s.window.waitForRows(of: s.url("a"))
        XCTAssertNil(s.model.searchState)
        waitUntil { s.list.selectedItems.map(\.key) == ["rechts.txt"] }
        XCTAssertFalse(s.window.validateMenuItem(show), "not in a folder")
        waitForNothingRunning(s)
    }

    func testAHeaderClickSortsTheHitsAndKeepsTheStartFoldersOrder() throws {
        let s = try setup()
        var told = 0
        s.window.onSortChange = { _, _ in told += 1 }
        // The folder's own, remembered order.
        s.window.headerClicked(.size)
        let remembered = s.services.sorts.value.order(for: s.start)
        XCTAssertEqual(remembered.key, .size)
        XCTAssertEqual(told, 1)

        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.window.headerClicked(.location)
        XCTAssertEqual(s.model.sort, SortOrder(key: .location, ascending: true))
        // Folders first, then by the folder the hit is in.
        waitUntil { s.keys == ["d/recherche", "rechnung.txt", "a/rechts.txt", "a/b/rechnung2.txt"] }
        XCTAssertEqual(s.services.sorts.value.order(for: s.start), remembered, "not remembered for the start folder")
        XCTAssertEqual(told, 1, "no other window is told")

        focusList(s)
        try press("\u{1B}", code: 53, in: s)
        XCTAssertEqual(s.model.sort, remembered, "the folder shows its own order again")
        waitUntil { s.model.state == .loaded && Set(s.keys) == Set(Self.folderRows) }
        XCTAssertEqual(s.services.sorts.value.order(for: s.start), remembered)
        XCTAssertEqual(told, 1)
    }

    // MARK: - Step 4: the status bar

    func testStatusWhileTheScanHasNotAnsweredIsNeverNoneFound() throws {
        let s = try setup()
        let scans = s.model.scansStartedForTests
        s.reader.arm("s")
        try search("zzz", in: s)
        waitUntil { s.reader.isHolding }
        // The held read is the scan's: it had started, and it has not answered.
        XCTAssertEqual(s.model.scansStartedForTests, scans + 1)
        XCTAssertEqual(s.model.searchState?.phase, .starting)
        XCTAssertEqual(statusText(s), "Es wird gesucht …")
        XCTAssertNil(s.list.messageText, "nothing is said in the list before the first answer")
        s.reader.release()
        waitUntil { s.model.searchState?.phase == .finished }
        XCTAssertEqual(statusText(s), "Keiner gefunden")
        XCTAssertEqual(s.list.messageText, "Nichts gefunden. Esc beendet die Suche.")
    }

    func testANewTextNeverShowsTheOldTextsHitCountAsItsOwn() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.list.showSelection(["rechnung.txt"])
        s.reader.arm("a")
        try typeIntoField("ts", in: s)
        // The new scan waits in "a": nothing delivered yet, the old rows still stand.
        waitUntil {
            s.reader.isHolding && s.model.searchState?.text == "rechts"
        }
        let state = try XCTUnwrap(s.model.searchState)
        XCTAssertEqual(state.hits, 4, "the rows are still the old text's")
        XCTAssertNotEqual(state.phase, .finished)
        XCTAssertFalse(statusText(s).contains("Treffer"), statusText(s))
        XCTAssertFalse(statusText(s).contains("ausgewählt"), statusText(s))
        XCTAssertNil(s.list.messageText)
        XCTAssertEqual(s.window.window?.title, "Suche „rechts“ in s")
        s.reader.release()
        waitForHits(["a/rechts.txt"], of: "rechts", in: s)
        XCTAssertEqual(statusText(s), "1 Treffer")
    }

    func testStatusWhileSearchingNamesTheFoldersRead() throws {
        let s = try setup()
        s.reader.arm("a")
        try search("rech", in: s)
        waitUntil { s.reader.isHolding && s.model.searchState?.phase == .searching }
        let state = try XCTUnwrap(s.model.searchState)
        XCTAssertGreaterThanOrEqual(state.foldersRead, 1)
        let hits = state.hits == 1 ? "1 Treffer" : "\(state.hits) Treffer"
        let folders = state.foldersRead == 1 ? "1 Ordner gelesen" : "\(state.foldersRead) Ordner gelesen"
        XCTAssertEqual(statusText(s), state.hits == 0 ? "Es wird gesucht … \(folders)" : "Es wird gesucht … \(hits), \(folders)")
        s.reader.release()
        waitForHits(Self.hits, of: "rech", in: s)
        XCTAssertEqual(statusText(s), "4 Treffer")
        s.list.showSelection(["rechnung.txt"])
        XCTAssertEqual(statusText(s), "1 von 4 ausgewählt")
    }

    func testStatusNamesFoldersThatCouldNotBeRead() throws {
        let s = try setup()
        s.reader.fail("c", with: .noPermission)
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        XCTAssertEqual(statusText(s), "4 Treffer (1 Ordner nicht lesbar)")
        XCTAssertEqual(s.model.searchState?.unreadable, 1)
    }

    func testStatusSaysTheSearchWasStoppedAtTheLimit() throws {
        let s = try setup()
        s.model.searchLimit = 2
        try search("rech", in: s)
        waitUntil { s.model.searchState?.phase == .capped }
        XCTAssertEqual(statusText(s), "Bei 2 Treffern angehalten. Ein genauerer Suchtext zeigt weniger.")
        XCTAssertEqual(s.model.rows.count, 2)
        // The real limit, as it reads.
        XCTAssertEqual(Strings.grouped(100_000), "100.000")
        let state = SearchState(text: "x", phase: .capped, hits: 100_000, foldersRead: 9, unreadable: 0)
        XCTAssertEqual(Strings.searchStatus(state, selected: 0), "Bei 100.000 Treffern angehalten. Ein genauerer Suchtext zeigt weniger.")
    }

    /// Hits that go after the search was stopped do not change what it stopped at.
    func testTheLimitInTheStatusIsNotTheNumberOfHitsLeft() throws {
        let s = try setup(files: ["recha.txt", "rechb.txt", "rechc.txt"])
        s.model.searchLimit = 2
        try search("rech", in: s)
        waitUntil { s.model.searchState?.phase == .capped }
        for name in ["recha.txt", "rechb.txt"] { try FileManager.default.removeItem(at: s.start.appendingPathComponent(name)) }
        s.model.searchFoldersChanged([s.start])
        waitUntil { s.keys == ["rechc.txt"] }
        XCTAssertEqual(statusText(s), "Bei 2 Treffern angehalten. Ein genauerer Suchtext zeigt weniger.")
    }

    func testStatusSaysWhenTheStartFolderIsGone() throws {
        let s = try setup()
        s.reader.fail("s", with: .notFound)
        try search("rech", in: s)
        waitUntil { s.model.searchState?.phase == .failed(.notFound) }
        XCTAssertEqual(statusText(s), "Der Ordner, in dem gesucht wird, existiert nicht mehr.")
        XCTAssertNil(s.list.messageText)
        s.reader.fail("s", with: nil)
    }

    func testEveryStatusTextOfEveryFailureAndCount() {
        func text(_ phase: SearchState.Phase, hits: Int = 0, folders: Int = 0, unreadable: Int = 0, selected: Int = 0) -> String {
            Strings.searchStatus(
                SearchState(text: "x", phase: phase, hits: hits, foldersRead: folders, unreadable: unreadable), selected: selected)
        }
        XCTAssertEqual(text(.starting), "Es wird gesucht …")
        XCTAssertEqual(text(.starting, hits: 2), "Es wird gesucht … 2 Treffer", "a search again keeps its hits")
        XCTAssertEqual(text(.searching, hits: 1, folders: 1), "Es wird gesucht … 1 Treffer, 1 Ordner gelesen")
        XCTAssertEqual(text(.searching, folders: 5, unreadable: 2), "Es wird gesucht … 5 Ordner gelesen (2 Ordner nicht lesbar)")
        XCTAssertEqual(text(.searching, hits: 12_345, folders: 6_789), "Es wird gesucht … 12.345 Treffer, 6.789 Ordner gelesen")
        XCTAssertEqual(text(.finished, hits: 1), "1 Treffer")
        XCTAssertEqual(text(.finished, hits: 12_345), "12.345 Treffer")
        XCTAssertEqual(text(.finished, hits: 0, unreadable: 1), "Keiner gefunden (1 Ordner nicht lesbar)")
        XCTAssertEqual(text(.finished, hits: 5, selected: 2), "2 von 5 ausgewählt")
        XCTAssertEqual(text(.failed(.noPermission)), "Kein Zugriff auf den Ordner, in dem gesucht wird.")
        XCTAssertEqual(text(.failed(.notAFolder)), "Der Ordner, in dem gesucht wird, ist kein Ordner.")
        XCTAssertEqual(text(.failed(.other(5))), "Der Ordner, in dem gesucht wird, konnte nicht gelesen werden.")
    }

    // MARK: - Step 5: a read that hangs, and hidden files

    func testAHangingFolderNeverBlocks() throws {
        let s = try setup(files: Self.tree + ["slow/rechnung3.txt"])
        let allHits = Self.hits.union(["slow/rechnung3.txt"])
        s.reader.arm("slow")
        try search("rech", in: s)
        waitUntil { s.reader.isHolding }
        XCTAssertNotEqual(s.model.searchState?.phase, .finished, "the scan hangs in that folder")

        // More typing is processed in the same pass: the new text's scan reads on while the old one hangs.
        try typeIntoField("n", in: s)
        waitForHits(["rechnung.txt", "a/b/rechnung2.txt", "slow/rechnung3.txt"], of: "rechn", in: s)
        let rows = s.keys
        let scans = s.model.scansStartedForTests
        XCTAssertGreaterThanOrEqual(scans, 2)

        // The held read of the old text is let go: it ends and nothing of it reaches the rows.
        s.reader.release()
        waitUntil { s.model.liveScansForTests == 0 }
        drainMainQueue()
        XCTAssertEqual(s.keys, rows, "no row changes after the release")
        XCTAssertEqual(s.model.searchState?.text, "rechn")
        XCTAssertEqual(s.model.searchState?.phase, .finished)
        XCTAssertNotEqual(Set(rows), allHits)

        // Esc ends at once, while a read hangs.
        s.reader.arm("slow")
        try typeIntoField("x", in: s)
        waitUntil { s.reader.isHolding }
        let before = s.model.scansStartedForTests
        try fieldCommand(#selector(NSResponder.cancelOperation(_:)), in: s)
        XCTAssertNil(s.model.searchState, "ended without waiting for the read")
        XCTAssertEqual(s.keys, ["a", "c", "d", "slow", "rechnung.txt"])
        s.reader.release()
        waitUntil { s.model.liveScansForTests == 0 && s.model.liveWatchersForTests == 0 }
        drainMainQueue()
        XCTAssertNil(s.model.searchState)
        XCTAssertEqual(s.model.scansStartedForTests, before, "nothing started again")
        waitUntil { s.keys == ["a", "c", "d", "slow", "rechnung.txt"] && s.model.state == .loaded }
    }

    func testShiftCommandDotSearchesAgainAndShowsAHiddenHit() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let scans = s.model.scansStartedForTests
        s.window.toggleHiddenFiles(nil)
        let hidden = "a/.rechnung-hidden.txt"
        waitUntil { s.model.scansStartedForTests == scans + 1 && s.model.searchState?.phase == .finished && s.keys.contains(hidden) }
        XCTAssertEqual(Set(s.keys), Self.hits.union([hidden]))
        s.window.toggleHiddenFiles(nil)
        waitUntil { s.model.scansStartedForTests == scans + 2 && s.model.searchState?.phase == .finished && !s.keys.contains(hidden) }
        XCTAssertEqual(Set(s.keys), Self.hits)
    }

    // MARK: - A hit that leaves after the user's own rename

    private func rename(_ key: String, to name: String, in s: Setup) throws -> RenameSession {
        focusList(s)
        s.list.showSelection([key])
        s.window.renameSelection(nil)
        let session = try XCTUnwrap(s.window.renameSession)
        session.settleLimitForTests = 600
        let editor = try XCTUnwrap(session.field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(name, replacementRange: editor.selectedRange)
        _ = session.control(session.field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        return session
    }

    func testTheStatusBarSaysWhenARenamedHitNoLongerMatchesAndLeaves() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let session = try rename("a/rechts.txt", to: "anders.md", in: s)
        waitUntil { session.phase == .ended && s.exists("a/anders.md") }
        waitUntil { s.list.statusBar.messageText == "„anders.md“ passt nicht mehr zur Suche." && !s.keys.contains("a/rechts.txt") }
        XCTAssertFalse(s.keys.contains("a/anders.md"))
    }

    func testNothingIsSaidWhenTheRenamedHitStaysInTheList() throws {
        let s = try setup()
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let session = try rename("a/rechts.txt", to: "rechts neu.txt", in: s)
        waitUntil { session.phase == .ended && s.keys.contains("a/rechts neu.txt") && !s.keys.contains("a/rechts.txt") }
        waitUntil { !s.model.hasSelectionWish }
        drainMainQueue()
        XCTAssertNil(s.list.statusBar.messageText, "it is still a hit")
        XCTAssertEqual(s.model.selection, ["a/rechts neu.txt"])
    }

    // MARK: - Fix round 1

    func testOrtNamesTheStartFolderAsTheTitleAndThePathBarDo() throws {
        let s = try setup(startName: "Schreibtisch")
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        waitUntil { s.window.window?.title == "Suche „rech“ in Schreibtisch" }
        let column = try XCTUnwrap(s.list.table.tableColumns.firstIndex { $0.identifier.rawValue == "location" })
        let row = try XCTUnwrap(s.row("rechnung.txt"))
        func place() -> String? { (s.list.table.view(atColumn: column, row: row, makeIfNecessary: true) as? TextCellView)?.text }
        waitUntil { place() == "Schreibtisch" }
        // The parts below the start folder are the folders' names on disk.
        let deep = try XCTUnwrap(s.row("a/b/rechnung2.txt"))
        XCTAssertEqual((s.list.table.view(atColumn: column, row: deep, makeIfNecessary: true) as? TextCellView)?.text, "a › b")
    }

    func testWithTheFieldOpenAndEmptyTheListKeepsItsFilterKeys() throws {
        let s = try setup()
        focusList(s)
        try press("r", code: 15, in: s)
        try press("e", code: 14, in: s)
        XCTAssertEqual(s.model.filter, "re")
        s.window.find(nil)
        XCTAssertNil(s.model.searchState, "an empty field is no search")
        focusList(s)
        try press("\u{7F}", code: 51, in: s)
        XCTAssertEqual(s.model.filter, "r", "the Rücktaste shortens the filter")
        try press("\u{1B}", code: 53, in: s)
        XCTAssertEqual(s.model.filter, "", "Esc clears the filter, and only that")
        XCTAssertTrue(s.window.pathBar.isSearchShown)
        try press("\u{1B}", code: 53, in: s)
        XCTAssertFalse(s.window.pathBar.isSearchShown, "Esc with no filter left closes the field")
        XCTAssertNil(s.model.searchState)
    }

    func testARowOfAHitTellsVoiceOverWhereItIs() throws {
        let s = try setup()
        func label(_ key: String) throws -> String {
            let row = try XCTUnwrap(s.row(key))
            return try XCTUnwrap((s.list.table.rowView(atRow: row, makeIfNecessary: true) as? FileRowView)?.accessibilityLabel())
        }
        XCTAssertFalse(try label("rechnung.txt").contains(", in "), "a row of a folder says no place")
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        let deep = try label("a/b/rechnung2.txt")
        let direct = try label("rechnung.txt")
        XCTAssertTrue(deep.hasSuffix(", in a › b"), deep)
        XCTAssertTrue(direct.hasSuffix(", in s"), direct)
    }

    func testAFolderThatMovesWhileSearchingKeepsTheFoldersOwnSelection() throws {
        let s = try setup()
        s.list.showSelection(["c"])
        try search("rech", in: s)
        waitForHits(Self.hits, of: "rech", in: s)
        s.list.showSelection(["a/rechts.txt"])
        let moved = s.start.deletingLastPathComponent().appendingPathComponent("s2")
        try FileManager.default.moveItem(at: s.start, to: moved)
        s.window.follow(from: s.start, to: moved)
        s.window.waitForRows(of: moved)
        XCTAssertNil(s.model.searchState)
        waitUntil { s.list.selectedItems.map(\.key) == ["c"] }
        waitForNothingRunning(s)
    }

    func testNoStatusTextCountsRowsOfAnotherTextOnceTheScanHasEnded() {
        func text(_ phase: SearchState.Phase, ofText: Bool, hits: Int = 4, selected: Int = 0) -> String {
            Strings.searchStatus(
                SearchState(text: "x", phase: phase, hits: hits, foldersRead: 0, unreadable: 0, showsHitsOfText: ofText),
                selected: selected)
        }
        // The scan ended, the rows wait for their re-sort: they are the text before's.
        XCTAssertEqual(text(.finished, ofText: false), "Es wird gesucht …")
        XCTAssertEqual(text(.finished, ofText: false, selected: 2), "Es wird gesucht …")
        XCTAssertEqual(text(.capped, ofText: false), "Es wird gesucht …")
        XCTAssertEqual(text(.finished, ofText: true), "4 Treffer")
        XCTAssertEqual(text(.finished, ofText: false, hits: 0), "Es wird gesucht …")
    }
}
