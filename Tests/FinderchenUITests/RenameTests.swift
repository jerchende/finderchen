import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Renaming in the list: the field over a row, its keys, and what happens to it when the folder changes.
@MainActor
final class RenameTests: XCTestCase {
    private final class Hold: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 0)
        func release() { semaphore.signal() }
    }

    private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let folder: URL

        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
    }

    private func setup(files: [String] = [], folders: [String] = [], windows: Int = 1) throws -> Setup {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        for name in files { try scratch.file("a/" + name, size: 3) }
        for name in folders { try scratch.folder("a/" + name) }
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        for _ in 1..<max(windows, 1) { manager.newWindow(at: folder).waitForRows(of: folder) }
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return Setup(scratch: scratch, services: services, manager: manager, window: window, folder: folder)
    }

    /// Selects the row and starts the field the way ⇧⌘R does.
    @discardableResult
    private func startRename(_ name: String, in window: BrowserWindowController, file: StaticString = #filePath, line: UInt = #line) throws -> RenameSession {
        window.list.showSelection([name])
        window.renameSelection(nil)
        return try XCTUnwrap(window.renameSession, "no field for \(name)", file: file, line: line)
    }

    private func editor(_ session: RenameSession) -> NSTextView {
        (session.field.currentEditor() as? NSTextView) ?? NSTextView()
    }

    /// Types like the user: replaces what is selected.
    private func type(_ text: String, in session: RenameSession) {
        let editor = editor(session)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange)
    }

    @discardableResult
    private func command(_ selector: Selector, in session: RenameSession) -> Bool {
        session.control(session.field, textView: editor(session), doCommandBy: selector)
    }

    private func enter(_ session: RenameSession) { command(#selector(NSResponder.insertNewline(_:)), in: session) }
    private func tab(_ session: RenameSession) { command(#selector(NSResponder.insertTab(_:)), in: session) }
    private func backtab(_ session: RenameSession) { command(#selector(NSResponder.insertBacktab(_:)), in: session) }
    private func escape(_ session: RenameSession) { command(#selector(NSResponder.cancelOperation(_:)), in: session) }

    /// A key press to whatever is first responder.
    private func press(_ characters: String, code: UInt16, in window: NSWindow) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        window.firstResponder?.keyDown(with: event)
    }

    private func isMenuEnabled(_ window: BrowserWindowController) -> Bool {
        let item = NSMenuItem(title: "Umbenennen", action: #selector(BrowserActions.renameSelection(_:)), keyEquivalent: "")
        return window.validateMenuItem(item)
    }

    // MARK: - Opening the field

    func testRenameSelectsTheNameWithoutTheExtensionForFilesAndEverythingForFolders() throws {
        let s = try setup(files: ["Bericht.pdf", "README"], folders: ["Version 1.0"])
        let file = try startRename("Bericht.pdf", in: s.window)
        XCTAssertEqual(file.field.stringValue, "Bericht.pdf")
        XCTAssertEqual(editor(file).selectedRange, NSRange(location: 0, length: 7))
        escape(file)
        let folder = try startRename("Version 1.0", in: s.window)
        XCTAssertEqual(editor(folder).selectedRange, NSRange(location: 0, length: 11))
        escape(folder)
        let plain = try startRename("README", in: s.window)
        XCTAssertEqual(editor(plain).selectedRange, NSRange(location: 0, length: 6))
    }

    func testTheMenuItemExistsWithShiftCommandR() {
        let items = NSMenu.flattened(MainMenu.build())
        let item = items.first { $0.title == "Umbenennen" }
        XCTAssertEqual(item?.keyEquivalent, "r")
        XCTAssertEqual(item?.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertEqual(item?.action, #selector(BrowserActions.renameSelection(_:)))
    }

    func testTheCommandIsOffForNoRowSeveralRowsAndAnOpeningFolder() throws {
        let s = try setup(files: ["a.txt", "b.txt"], folders: ["sub"])
        s.window.list.showSelection([])
        XCTAssertFalse(isMenuEnabled(s.window))
        s.window.list.showSelection(["a.txt", "b.txt"])
        XCTAssertFalse(isMenuEnabled(s.window))
        s.window.list.showSelection(["a.txt"])
        XCTAssertTrue(isMenuEnabled(s.window))
        // While another folder is opening, the rows on screen are about to go.
        s.window.go(to: s.folder.appendingPathComponent("sub", isDirectory: true))
        XCTAssertFalse(s.window.model.requestedFolder.isSamePlace(as: s.window.model.folder))
        XCTAssertFalse(isMenuEnabled(s.window))
    }

    func testTheCommandIsOffInATextField() throws {
        let s = try setup(files: ["a.txt"])
        s.window.list.showSelection(["a.txt"])
        s.window.enterPath(nil)
        XCTAssertFalse(isMenuEnabled(s.window))
        s.window.pathBar.cancelEditing()
        XCTAssertTrue(isMenuEnabled(s.window))
        let session = try startRename("a.txt", in: s.window)
        XCTAssertFalse(isMenuEnabled(s.window), "also in its own field")
        escape(session)
    }

    // MARK: - Enter, Esc, a click elsewhere

    func testEnterRenamesAndTheRowStaysSelectedAndVisible() throws {
        let names = (0..<80).map { String(format: "file %02d.txt", $0) }
        let s = try setup(files: names)
        let session = try startRename("file 40.txt", in: s.window)
        type("zebra.txt", in: session)
        enter(session)
        // The session ends on the main actor after the rename's answer, a turn after the job is gone: waited for.
        waitUntil { s.exists("zebra.txt") && s.window.model.rows.last?.name == "zebra.txt" && s.window.renameSession == nil }
        XCTAssertFalse(s.exists("file 40.txt"))
        waitUntil { s.window.list.selectedItems.map(\.name) == ["zebra.txt"] }
        let row = try XCTUnwrap(s.window.model.rows.firstIndex { $0.name == "zebra.txt" })
        let table = s.window.list.table
        XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: row)), "scrolled into view")
        XCTAssertTrue(s.window.window?.firstResponder === table)
    }

    /// The rule of the spec: a changed extension is taken without a question, and ⌘Z brings the old name back.
    func testAChangedExtensionIsTakenWithoutAQuestion() throws {
        let s = try setup(files: ["notiz.txt"])
        let session = try startRename("notiz.txt", in: s.window)
        type("notiz.md", in: session)
        enter(session)
        // The field is closed, nothing waits for an answer. The session ends on the main actor after the rename's
        // answer, a turn after the job is gone: waited for, not asserted at once.
        waitUntil { s.exists("notiz.md") && s.services.isSettled && s.window.renameSession == nil }
        XCTAssertFalse(s.exists("notiz.txt"))
        XCTAssertEqual(s.services.recorded.shown.count, 0, "no question")
        XCTAssertEqual(s.services.operations.undoAction, .rename)
    }

    func testEscapeChangesNothing() throws {
        let s = try setup(files: ["a.txt"])
        let center = s.services.operations
        let session = try startRename("a.txt", in: s.window)
        type("changed.txt", in: session)
        escape(session)
        XCTAssertNil(s.window.renameSession)
        XCTAssertTrue(center.jobs.isEmpty)
        XCTAssertNil(center.undoAction)
        XCTAssertTrue(s.exists("a.txt"))
        XCTAssertEqual(s.window.list.selectedItems.map(\.name), ["a.txt"])
    }

    func testAClickElsewhereCommitsAndStillSelectsTheClickedRow() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("new.txt", in: session)
        // What a click on another row does: the table takes the focus, then selects.
        XCTAssertEqual(s.window.window?.makeFirstResponder(s.window.list.table), true)
        s.window.list.table.selectRowIndexes([s.window.model.rows.firstIndex { $0.name == "b.txt" }!], byExtendingSelection: false)
        XCTAssertNil(s.window.renameSession, "the field is gone at once")
        waitUntil { s.exists("new.txt") }
        waitUntil { s.window.model.rows.map(\.name) == ["b.txt", "new.txt"] }
        XCTAssertEqual(s.window.list.selectedItems.map(\.name), ["b.txt"], "the click wins over the rename")
    }

    func testUnchangedTextIsNoOperation() throws {
        let s = try setup(files: ["a.txt"])
        var reloads = 0
        let forward = s.services.operations.onFoldersChanged
        s.services.operations.onFoldersChanged = { reloads += 1; forward?($0) }
        let session = try startRename("a.txt", in: s.window)
        enter(session)
        XCTAssertNil(s.window.renameSession)
        XCTAssertTrue(s.services.operations.jobs.isEmpty)
        XCTAssertNil(s.services.operations.undoAction)
        // A job would be started by the Return itself, which is over; one more turn shows nothing came after it.
        drainMainQueue()
        XCTAssertEqual(reloads, 0)
    }

    func testTypingInTheFieldNeverFiltersTheList() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("zzz", in: session)
        press("q", code: 12, in: s.window.window!)
        XCTAssertEqual(s.window.model.filter, "")
        XCTAssertEqual(s.window.model.rows.count, 2)
        escape(session)
    }

    func testANameWithASlashIsShownAndStoredLikeInTheFinder() throws {
        let s = try setup(files: ["x:y.txt"])
        let cell = s.window.list.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NameCellView
        XCTAssertEqual(cell?.text, "x/y.txt")
        let session = try startRename("x:y.txt", in: s.window)
        XCTAssertEqual(session.field.stringValue, "x/y.txt")
        enter(session)
        XCTAssertTrue(s.exists("x:y.txt"), "unchanged: nothing happens")
        let again = try startRename("x:y.txt", in: s.window)
        type("p/q.txt", in: again)
        enter(again)
        waitUntil { s.exists("p:q.txt") }
        XCTAssertFalse(s.exists("x:y.txt"))
    }

    func testTheFieldNamesTheFileForVoiceOver() throws {
        let s = try setup(files: ["Bericht.pdf"])
        let session = try startRename("Bericht.pdf", in: s.window)
        XCTAssertTrue(try XCTUnwrap(session.field.accessibilityLabel()).contains("Bericht.pdf"))
        escape(session)
    }

    // MARK: - Tab

    func testTabGoesThroughTheRowsAsTheyWereEvenThoughTheRenamedOneMoves() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        let first = try startRename("a.txt", in: s.window)
        type("z.txt", in: first)
        tab(first)
        waitUntil { s.window.renameSession?.item.name == "b.txt" && s.window.renameSession?.phase == .editing }
        XCTAssertEqual(s.window.model.rows.map(\.name), ["b.txt", "c.txt", "z.txt"], "the list is new when the next field opens")
        XCTAssertTrue(s.exists("z.txt"))
        let second = try XCTUnwrap(s.window.renameSession)
        XCTAssertEqual(second.field.stringValue, "b.txt")
        XCTAssertEqual(s.window.list.selectedItems.map(\.name), ["b.txt"])
        tab(second)
        waitUntil { s.window.renameSession?.item.name == "c.txt" }
        let third = try XCTUnwrap(s.window.renameSession)
        XCTAssertEqual(third.field.stringValue, "c.txt")
        // At the end of the chain Tab closes the field.
        tab(third)
        XCTAssertNil(s.window.renameSession)
        XCTAssertTrue(s.window.window?.firstResponder === s.window.list.table)
    }

    func testShiftTabGoesBackToTheRowThatWasRenamed() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        let first = try startRename("a.txt", in: s.window)
        type("z.txt", in: first)
        tab(first)
        waitUntil { s.window.renameSession?.item.name == "b.txt" }
        backtab(try XCTUnwrap(s.window.renameSession))
        waitUntil { s.window.renameSession?.item.name == "z.txt" }
        XCTAssertEqual(s.window.renameSession?.field.stringValue, "z.txt")
        // The first row of the chain: nothing before it.
        backtab(try XCTUnwrap(s.window.renameSession))
        XCTAssertNil(s.window.renameSession)
    }

    func testTabWithUnchangedTextGoesOnWithoutAnOperation() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let first = try startRename("a.txt", in: s.window)
        tab(first)
        XCTAssertEqual(s.window.renameSession?.item.name, "b.txt", "in the same turn")
        XCTAssertTrue(s.services.operations.jobs.isEmpty)
        XCTAssertNil(s.services.operations.undoAction)
        escape(try XCTUnwrap(s.window.renameSession))
    }

    func testTabPassesOverARowThatIsGone() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        let first = try startRename("a.txt", in: s.window)
        try FileManager.default.removeItem(at: s.url("b.txt"))
        s.window.model.reload()
        waitUntil { s.window.model.rows.map(\.name) == ["a.txt", "c.txt"] }
        tab(first)
        XCTAssertEqual(s.window.renameSession?.item.name, "c.txt")
        escape(try XCTUnwrap(s.window.renameSession))
    }

    // MARK: - Failures and changes from outside

    /// A bubble that could not be shown (the window is minimized or hidden): the status bar says it instead.
    /// A bubble that cannot show closes the one shown before: an old reason never stays next to the new one, which
    /// goes to the status bar.
    func testABubbleThatCannotShowClosesTheOneBefore() {
        let bubble = PopoverBubble()
        bubble.popover = NSPopover()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        window.contentView?.addSubview(field)
        XCTAssertFalse(bubble.show("neu", at: field), "the window is not on screen")
        XCTAssertNil(bubble.popover, "the earlier bubble is closed")
    }

    func testARefusalTheBubbleCannotShowGoesToTheStatusBar() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("a.txt", in: s.window)
        let bubble = try XCTUnwrap(session.bubble as? RecordingBubble)
        bubble.canShow = false
        type("b.txt", in: session)
        enter(session)
        waitUntil { s.window.list.statusBar.messageText == "„b.txt“ gibt es hier schon." }
        XCTAssertEqual(session.phase, .editing, "the field stays open")
        type("a:b", in: session)
        enter(session)
        waitUntil { s.window.list.statusBar.messageText == Strings.message(for: .colon, typed: "a:b") }
        XCTAssertNil(session.bubbleText)
    }

    func testATakenNameKeepsTheFieldOpenWithTheTypedTextAndSaysSo() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        editor(session).setSelectedRange(NSRange(location: 1, length: 2))
        enter(session)
        waitUntil { session.phase == .editing && session.bubbleText != nil }
        XCTAssertEqual(session.bubbleText, "„b.txt“ gibt es hier schon.", "said at the field")
        XCTAssertNil(s.window.list.statusBar.messageText, "and not in the status bar")
        XCTAssertTrue(s.window.renameSession === session)
        XCTAssertEqual(session.field.stringValue, "b.txt")
        XCTAssertEqual(editor(session).selectedRange, NSRange(location: 1, length: 2))
        XCTAssertTrue(editor(session).isEditable)
        XCTAssertTrue(s.exists("a.txt"))
        // It can be edited and committed again.
        type("c.txt", in: session)
        enter(session)
        waitUntil { s.exists("c.txt") }
    }

    func testNameProblemsKeepTheFieldOpen() throws {
        let s = try setup(files: ["a.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("a:b", in: session)
        enter(session)
        XCTAssertEqual(session.phase, .editing)
        XCTAssertEqual(session.bubbleText, Strings.message(for: .colon, typed: "a:b"))
        type("   ", in: session)
        XCTAssertNil(session.bubbleText, "typing on answers the bubble")
        enter(session)
        XCTAssertEqual(session.phase, .editing)
        XCTAssertEqual(session.bubbleText, Strings.message(for: .empty, typed: "   "))
        XCTAssertNil(s.window.list.statusBar.messageText)
        XCTAssertTrue(s.services.operations.jobs.isEmpty)
        escape(session)
    }

    func testANewFileFromOutsideLeavesFieldTextSelectionAndPositionAlone() throws {
        let names = (0..<120).map { String(format: "file %03d.txt", $0) }
        let s = try setup(files: names)
        let list = s.window.list
        list.showSelection(["file 030.txt"])
        list.scrollY = 600
        let session = try startRename("file 030.txt", in: s.window)
        type("partly typed", in: session)
        editor(session).setSelectedRange(NSRange(location: 3, length: 4))
        let before = list.table.convert(session.field.frame, to: nil)
        let scrolled = list.scrollY
        try Data(count: 1).write(to: s.url("aaa.txt"))
        s.window.model.reload()
        waitUntil { s.window.model.rows.first?.name == "aaa.txt" }
        XCTAssertTrue(s.window.renameSession === session)
        XCTAssertEqual(session.field.stringValue, "partly typed")
        XCTAssertEqual(editor(session).selectedRange, NSRange(location: 3, length: 4))
        XCTAssertTrue(s.window.window?.firstResponder === editor(session))
        XCTAssertTrue(session.field.superview === list.table, "reloading the table does not take it away")
        // Still over its row, and that row is where it was on screen.
        let row = try XCTUnwrap(s.window.model.rows.firstIndex { $0.name == "file 030.txt" })
        XCTAssertEqual(session.field.frame.midY, list.table.rect(ofRow: row).midY, accuracy: 1)
        let after = list.table.convert(session.field.frame, to: nil)
        XCTAssertEqual(after.minY, before.minY, accuracy: 1.5)
        XCTAssertEqual(list.scrollY, scrolled + ListMetrics.rowHeight, accuracy: 1.5, "the first visible file stays")
        escape(session)
    }

    /// Rows that come between the first visible one and the field push its row down: a field in sight stays in sight.
    func testManyNewRowsDoNotPushTheFieldOutOfSight() throws {
        let s = try setup(files: (0..<120).map { String(format: "file %03d.txt", $0) })
        let list = s.window.list
        list.showSelection(["file 030.txt"])
        list.scrollY = 600
        let session = try startRename("file 030.txt", in: s.window)
        XCTAssertTrue(list.table.visibleRect.intersects(session.field.frame))
        for index in 0..<100 { try Data().write(to: s.url(String(format: "file 029 %03d.txt", index))) }
        s.window.model.reload()
        waitUntil { s.window.model.rows.count == 220 }
        XCTAssertTrue(s.window.renameSession === session)
        XCTAssertTrue(list.table.visibleRect.intersects(session.field.frame))
        escape(session)
    }

    func testAFileThatGoesAwayClosesTheFieldWithAMessage() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("b.txt", in: s.window)
        type("typed", in: session)
        try FileManager.default.removeItem(at: s.url("b.txt"))
        s.window.model.reload()
        waitUntil { s.window.renameSession == nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "„b.txt“ gibt es nicht mehr.")
        XCTAssertTrue(s.window.window?.firstResponder === s.window.list.table)
    }

    func testTheFieldStaysOnTheItemItWasOpenedOnWhenAnotherTakesItsName() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("a.txt", in: s.window)
        let original = session.item.fileID
        // The original goes by another name, and a different file takes "a.txt".
        try FileManager.default.moveItem(at: s.url("a.txt"), to: s.url("old.txt"))
        try Data(count: 5).write(to: s.url("a.txt"))
        s.window.model.reload()
        waitUntil { s.window.model.rows.map(\.name) == ["a.txt", "b.txt", "old.txt"] }
        XCTAssertEqual(session.item.name, "old.txt")
        XCTAssertEqual(session.item.fileID, original)
        type("kept.txt", in: session)
        enter(session)
        waitUntil { s.exists("kept.txt") }
        XCTAssertFalse(s.exists("old.txt"))
        XCTAssertEqual(try Data(contentsOf: s.url("a.txt")).count, 5, "the newcomer is untouched")
    }

    func testTheFieldClosesWhenOnlyAnotherItemIsLeftUnderItsName() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("a.txt", in: s.window)
        try FileManager.default.removeItem(at: s.url("a.txt"))
        try Data(count: 5).write(to: s.url("a.txt"))
        s.window.model.reload()
        waitUntil { s.window.renameSession == nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "„a.txt“ gibt es nicht mehr.")
        XCTAssertEqual(try Data(contentsOf: s.url("a.txt")).count, 5)
        XCTAssertEqual(session.phase, .ended)
    }

    // MARK: - Window and folder

    func testSwitchingWindowsLeavesTheFieldOpen() throws {
        let s = try setup(files: ["a.txt"], windows: 2)
        let session = try startRename("a.txt", in: s.window)
        type("typed.txt", in: session)
        let editor = editor(session)
        XCTAssertTrue(s.window.window?.firstResponder === editor)
        s.window.window?.resignKey()
        XCTAssertTrue(s.window.window?.firstResponder === editor, "the focus stays in the field")
        XCTAssertTrue(s.window.renameSession === session)
        XCTAssertEqual(session.field.stringValue, "typed.txt")
        XCTAssertEqual(session.phase, .editing)
        escape(session)
    }

    func testChangingTheFolderCommits() throws {
        let s = try setup(files: ["a.txt"], folders: ["sub"])
        let session = try startRename("a.txt", in: s.window)
        type("moved-on.txt", in: session)
        let sub = s.folder.appendingPathComponent("sub", isDirectory: true)
        s.window.go(to: sub)
        XCTAssertNil(s.window.renameSession)
        waitUntil { s.exists("moved-on.txt") }
        s.window.waitForRows(of: sub)
        XCTAssertTrue(s.window.window?.firstResponder === s.window.list.table)
    }

    func testClosingTheWindowCommitsAndShowsAFailureInAnotherWindow() throws {
        let s = try setup(files: ["a.txt", "b.txt"], windows: 2)
        let other = s.manager.controllers[1]
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        s.window.window?.close()
        waitUntil { other.list.statusBar.messageText == "„b.txt“ gibt es hier schon." }
        XCTAssertTrue(s.exists("a.txt"))
    }

    func testClosingTheWindowCommitsASuccessfulRename() throws {
        let s = try setup(files: ["a.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("fresh.txt", in: session)
        s.window.window?.close()
        waitUntil { s.exists("fresh.txt") }
        XCTAssertFalse(s.exists("a.txt"))
    }

    func testAFailureWithoutAnyWindowIsNotLost() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        s.window.window?.close()
        waitUntil { s.manager.lostMessages == ["„b.txt“ gibt es hier schon."] }
    }

    func testOpeningSomethingElseCommitsFirst() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("new.txt", in: session)
        let other = try XCTUnwrap(s.window.model.rows.first { $0.name == "b.txt" })
        s.window.open([other], newWindow: false)
        XCTAssertNil(s.window.renameSession)
        waitUntil { s.exists("new.txt") }
    }

    // MARK: - While the answer is awaited

    func testNothingTypedWhileTheAnswerIsAwaitedReachesTheTableOrTheFilter() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let hold = Hold()
        s.services.operations.hooks.beforeRun = { _ in hold.semaphore.wait() }
        addTeardownBlock { hold.release() }
        let session = try startRename("a.txt", in: s.window)
        type("c.txt", in: session)
        enter(session)
        XCTAssertEqual(session.phase, .waiting)
        let window = try XCTUnwrap(s.window.window)
        XCTAssertTrue(editor(session) is FieldEditor, "the window's own field editor, which beeps through Sound")
        // The typed "x" and space are refused with one beep each, counted here; Delete, Return, Tab and Esc are
        // commands the waiting session takes without a sound.
        let beeps = ExpectedBeeps(self)
        for (characters, code) in [("x", UInt16(7)), ("\u{7F}", 51), (" ", 49), ("\r", 36), ("\t", 48), ("\u{1B}", 53)] {
            press(characters, code: code, in: window)
        }
        XCTAssertEqual(beeps.count, 2)
        enter(session)
        tab(session)
        escape(session)
        XCTAssertEqual(s.window.model.filter, "")
        XCTAssertEqual(session.field.stringValue, "c.txt")
        XCTAssertEqual(session.phase, .waiting)
        XCTAssertTrue(window.firstResponder === editor(session), "still the first responder")
        XCTAssertEqual(window.makeFirstResponder(s.window.list.table), false, "the focus cannot leave")
        XCTAssertTrue(s.window.renameSession === session)
        hold.release()
        waitUntil { s.window.renameSession == nil }
        XCTAssertTrue(s.exists("c.txt"))
        XCTAssertEqual(s.window.model.filter, "")
    }

    func testAFailureAfterTheWaitGivesTextAndSelectionBack() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let hold = Hold()
        s.services.operations.hooks.beforeRun = { _ in hold.semaphore.wait() }
        addTeardownBlock { hold.release() }
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        editor(session).setSelectedRange(NSRange(location: 2, length: 1))
        enter(session)
        XCTAssertEqual(session.phase, .waiting)
        XCTAssertFalse(editor(session).isEditable)
        hold.release()
        waitUntil { session.phase == .editing }
        XCTAssertEqual(session.field.stringValue, "b.txt")
        XCTAssertEqual(editor(session).selectedRange, NSRange(location: 2, length: 1))
        XCTAssertTrue(editor(session).isEditable)
        XCTAssertTrue(s.window.window?.firstResponder === editor(session))
        escape(session)
    }

    // MARK: - Context menu and cleanup

    func testTheContextMenuEntryRenamesTheItemItWasBuiltFor() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        var asked: [[String]] = []
        var actions = ContextMenu.Actions()
        actions.rename = { _, items in asked.append(items.map(\.name)) }
        let one = ContextMenu.menu(for: [s.window.model.rows[0]], in: s.folder, actions: actions)
        XCTAssertTrue(one.items.map(\.title).contains("Umbenennen"))
        one.fire(at: one.items.firstIndex { $0.title == "Umbenennen" }!)
        XCTAssertEqual(asked, [["a.txt"]])
        let two = ContextMenu.menu(for: s.window.model.rows, in: s.folder, actions: actions)
        XCTAssertFalse(two.items.map(\.title).contains("Umbenennen"))
        XCTAssertFalse(ContextMenu.menu(for: [s.window.model.rows[0]]).items.map(\.title).contains("Umbenennen"))
        // What the window does for that entry.
        s.window.renameFromMenu([s.window.model.rows[0]], in: s.folder)
        XCTAssertEqual(s.window.renameSession?.item.name, "a.txt")
        escape(try XCTUnwrap(s.window.renameSession))
        s.window.renameFromMenu([], in: s.folder)
        XCTAssertNil(s.window.renameSession)
    }

    func testNoRetainCycleBetweenSessionListAndWindow() throws {
        let s = try setup(files: ["a.txt"])
        weak var weakSession: RenameSession?
        try autoreleasepool {
            let session = try startRename("a.txt", in: s.window)
            weakSession = session
            type("b.txt", in: session)
            enter(session)
        }
        waitUntil { s.exists("b.txt") && s.window.renameSession == nil }
        waitUntil { weakSession == nil }
    }
}

/// What the status bar says after a rename, and the texts of every failure.
extension RenameTests {
    private func rename(_ name: String, to newName: String, in s: Setup) throws {
        let session = try startRename(name, in: s.window)
        type(newName, in: session)
        enter(session)
        waitUntil { s.exists(newName) && s.window.renameSession == nil }
    }

    func testAFilterThatHidesTheNewNameIsNamedAndLeavesNoSelection() throws {
        let s = try setup(files: ["a1.txt", "a2.txt", "b.txt"])
        s.window.model.filter = "a"
        s.window.list.showSelection(["a1.txt"])
        try rename("a1.txt", to: "x.txt", in: s)
        XCTAssertEqual(s.window.list.statusBar.messageText, "„x.txt“ ist vom Filter verdeckt.")
        waitUntil { s.window.model.rows.map(\.name) == ["a2.txt"] }
        XCTAssertTrue(s.window.list.selectedItems.isEmpty)
    }

    func testANewNameThatTheFilterShowsIsNotMentionedAndSelected() throws {
        let s = try setup(files: ["a1.txt", "a2.txt"])
        s.window.model.filter = "a"
        s.window.list.showSelection(["a1.txt"])
        try rename("a1.txt", to: "a9.txt", in: s)
        XCTAssertNil(s.window.list.statusBar.messageText)
        waitUntil { s.window.list.selectedItems.map(\.name) == ["a9.txt"] }
    }

    func testADotNameIsNamedAsHiddenAndWinsOverTheFilter() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        try rename("a.txt", to: ".x", in: s)
        XCTAssertEqual(s.window.list.statusBar.messageText, "„.x“ ist jetzt versteckt. ⇧⌘. zeigt es.")
        s.window.list.statusBar.clearMessage()
        s.window.model.filter = "b"
        s.window.list.showSelection(["b.txt"])
        try rename("b.txt", to: ".y", in: s)
        XCTAssertEqual(s.window.list.statusBar.messageText, "„.y“ ist jetzt versteckt. ⇧⌘. zeigt es.", "both at once: the dot wins")
    }

    func testADotNameIsNotMentionedWhileHiddenFilesAreShown() throws {
        let s = try setup(files: ["a.txt"])
        s.services.view.value.showHidden = true
        s.window.applyViewSettings()
        waitUntil { s.window.model.showHidden }
        try rename("a.txt", to: ".x", in: s)
        XCTAssertNil(s.window.list.statusBar.messageText)
        waitUntil { s.window.list.selectedItems.map(\.name) == [".x"] }
    }

    func testEveryFailureNamesTheFileAndSaysWhyInPlainGerman() {
        let url = URL(fileURLWithPath: "/tmp/demo/Bericht.pdf")
        let reasons: [FileFailure.Reason] = [
            .taken, .gone, .noPermission, .locked, .readOnlyVolume, .volumeFull, .tooLargeForVolume, .nameTooLong,
            .invalidName, .intoItself, .containsSource, .changed, .noTrash, .unsupportedKind, .other(0),
        ] + [EIO, EBUSY, ETIMEDOUT, ENOTSUP, EOPNOTSUPP, ENOTCONN, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, ESTALE, ENXIO,
            ENODEV, EMFILE, ENFILE, ELOOP, EINTR, EAGAIN, ENOTDIR, EISDIR, 78].map { FileFailure.Reason.other($0) }
        var seen: Set<String> = []
        for reason in reasons {
            let text = Strings.message(for: FileFailure(url: url, reason: reason))
            XCTAssertTrue(text.contains("„Bericht.pdf“"), "\(reason): \(text)")
            XCTAssertTrue(text.hasSuffix("."), "\(reason): \(text)")
            for word in ["errno", "Volume", "Inode", "Error", "Fehlercode", "POSIX", "operation", "couldn"] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(word), "\(reason): \(text)")
            }
            // Codes of one kind (a drive that is gone) share a sentence; everything else has its own.
            if reason == .other(0) || reason == .other(78) || !"\(reason)".hasPrefix("other") {
                XCTAssertTrue(seen.insert(text).inserted, "\(reason) has its own text")
            }
        }
        XCTAssertEqual(Strings.message(for: FileFailure(url: url, reason: .taken)), "„Bericht.pdf“ gibt es hier schon.")
        XCTAssertEqual(
            Strings.message(for: FileFailure(url: url, reason: .noPermission)), "Dir fehlen die Rechte, um „Bericht.pdf“ zu ändern.")
        XCTAssertEqual(Strings.message(for: FileFailure(url: url, reason: .other(0))), "Mit „Bericht.pdf“ ist etwas schiefgegangen.")
        // Never a text of the system, whatever its language: the same code gives the same German sentence, and a
        // code without words of its own gives the number.
        XCTAssertEqual(
            Strings.message(for: FileFailure(url: url, reason: .other(78))), "Mit „Bericht.pdf“ ist etwas schiefgegangen (Fehler 78).")
        let system = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)).localizedDescription
        XCTAssertFalse(Strings.message(for: FileFailure(url: url, reason: .other(EIO))).contains(system))
    }

    func testAFailureThatKeepsTheOldItemSaysWhereItLies() {
        let locked = URL(fileURLWithPath: "/tmp/demo/Fotos 2/Bild.jpg")
        let held = URL(fileURLWithPath: "/tmp/demo/Fotos 2")
        XCTAssertEqual(
            Strings.message(for: FileFailure(url: locked, reason: .locked, heldAs: held)),
            "„Bild.jpg“ ist gesperrt und lässt sich nicht ändern. Das alte Objekt bleibt darum als „Fotos 2“ neben dem neuen liegen.")
        XCTAssertEqual(
            Strings.message(for: FileFailure(url: URL(fileURLWithPath: "/tmp/demo/Fotos 2/Stick"), reason: .mountedVolume)),
            "„Stick“ ist ein eingebundenes Laufwerk und wird nicht mitgelöscht. Wirf es aus und versuch es noch einmal.")
    }

    func testAColonInAFailureNameReadsAsASlash() {
        let url = URL(fileURLWithPath: "/tmp/demo/a:b.txt")
        XCTAssertEqual(Strings.message(for: FileFailure(url: url, reason: .taken)), "„a/b.txt“ gibt es hier schon.")
    }

    func testNameProblemsHaveTextsOfTheirOwn() {
        XCTAssertEqual(Strings.message(for: .empty, typed: ""), "Der Name darf nicht leer sein.")
        XCTAssertEqual(Strings.message(for: .colon, typed: "a:b"), "Der Name darf keinen Doppelpunkt enthalten.")
        XCTAssertEqual(Strings.message(for: .reserved, typed: ".."), "„..“ ist als Name nicht erlaubt.")
    }

    func testARealFailureShowsItsOwnTextInTheStatusBar() throws {
        let s = try setup(files: ["a.txt"])
        let locked = try s.scratch.folder("a/ro")
        try Data(count: 1).write(to: locked.appendingPathComponent("f.txt"))
        // Taking the write right away from the folder is a failure no name can fix.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        s.window.model.reload()
        waitUntil { s.window.model.rows.map(\.name) == ["ro", "a.txt"] }
        let inside = BrowserWindowController(folder: locked, select: [], services: s.services)
        inside.waitForRows(of: locked)
        let session = try startRename("f.txt", in: inside)
        type("g.txt", in: session)
        enter(session)
        waitUntil { session.phase == .editing && session.bubbleText != nil }
        XCTAssertEqual(session.bubbleText, "Dir fehlen die Rechte, um „f.txt“ zu ändern.")
        XCTAssertNil(inside.list.statusBar.messageText)
        escape(session)
        XCTAssertNil(session.bubbleText, "the field ended")
    }
}

/// Fix round 1.
extension RenameTests {
    private func isMenuEnabled(_ action: Selector, in window: BrowserWindowController) -> Bool {
        window.validateMenuItem(NSMenuItem(title: "x", action: action, keyEquivalent: ""))
    }

    func testTheFieldSurvivesItsFolderBeingRenamed() throws {
        let scratch = try Scratch()
        let sub = try scratch.folder("a/sub")
        try scratch.file("a/sub/f.txt", size: 3)
        try scratch.file("a/sub/other.txt", size: 3)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: sub)
        window.waitForRows(of: sub)
        let session = try startRename("f.txt", in: window)
        type("typed text", in: session)
        editor(session).setSelectedRange(NSRange(location: 2, length: 3))
        let renamed = scratch.url.appendingPathComponent("a/renamed", isDirectory: true)
        try FileManager.default.moveItem(at: sub, to: renamed)
        services.operations.onMoved?(sub, renamed)
        window.waitForRows(of: renamed)
        XCTAssertTrue(window.renameSession === session)
        XCTAssertEqual(session.field.stringValue, "typed text")
        XCTAssertEqual(editor(session).selectedRange, NSRange(location: 2, length: 3))
        XCTAssertTrue(window.window?.firstResponder === editor(session))
        XCTAssertNil(window.list.statusBar.messageText)
        type("g.txt", in: session)
        enter(session)
        waitUntil { FileManager.default.fileExists(atPath: renamed.appendingPathComponent("g.txt").path) }
    }

    func testACommitOnItsWayWhenTheFolderIsMovedIsSentAgainToTheNewPlace() throws {
        let scratch = try Scratch()
        let sub = try scratch.folder("a/sub")
        try scratch.file("a/sub/f.txt", size: 3)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: sub)
        window.waitForRows(of: sub)
        let hold = Hold()
        services.operations.hooks.beforeRun = { _ in hold.semaphore.wait() }
        addTeardownBlock { hold.release() }
        let session = try startRename("f.txt", in: window)
        type("g.txt", in: session)
        enter(session)
        XCTAssertEqual(session.phase, .waiting)
        let renamed = scratch.url.appendingPathComponent("a/renamed", isDirectory: true)
        try FileManager.default.moveItem(at: sub, to: renamed)
        services.operations.onMoved?(sub, renamed)
        services.operations.hooks.beforeRun = nil
        hold.release()
        waitUntil { FileManager.default.fileExists(atPath: renamed.appendingPathComponent("g.txt").path) }
        waitUntil { window.renameSession == nil }
        XCTAssertNil(window.list.statusBar.messageText)
    }

    func testCommandArrowsAndOtherTextKeysBelongToTheFieldWhileItHasTheFocus() throws {
        let s = try setup(files: ["a.txt"], folders: ["sub"])
        s.window.list.showSelection(["a.txt"])
        // Every item of the real main menu that goes to this window, with its key.
        let items = NSMenu.flattened(MainMenu.build()).filter {
            guard let action = $0.action else { return false }
            return s.window.responds(to: action) && !$0.keyEquivalent.isEmpty
        }
        let arrows = [NSUpArrowFunctionKey, NSDownArrowFunctionKey, NSLeftArrowFunctionKey, NSRightArrowFunctionKey]
        let isArrow: (NSMenuItem) -> Bool = { item in
            item.keyEquivalent.unicodeScalars.first.map { scalar in arrows.contains { Int(scalar.value) == $0 } } ?? false
        }
        XCTAssertTrue(items.contains(where: isArrow), "the menu has the arrow commands")
        let before = items.filter(isArrow).map { s.window.validateMenuItem($0) }
        XCTAssertTrue(before.contains(true), "outside a text they work")
        let session = try startRename("a.txt", in: s.window)
        for item in items.filter(isArrow) {
            XCTAssertFalse(s.window.validateMenuItem(item), item.title)
        }
        // These keep working with the field open.
        for key in ["[", "]", "r", "n"] {
            for item in items where item.keyEquivalent == key && item.action != #selector(BrowserActions.renameSelection(_:)) {
                if item.action == #selector(BrowserActions.goBack(_:)) || item.action == #selector(BrowserActions.goForward(_:)) { continue }
                XCTAssertTrue(s.window.validateMenuItem(item), item.title)
            }
        }
        XCTAssertTrue(isMenuEnabled(#selector(BrowserActions.toggleHiddenFiles(_:)), in: s.window))
        escape(session)
        for item in items.filter(isArrow) where item.action == #selector(BrowserActions.openSelection(_:)) {
            XCTAssertTrue(s.window.validateMenuItem(item))
        }
    }

    func testANameProblemReportedWhileLeavingTheFolderStaysInTheStatusBar() throws {
        let s = try setup(files: ["a.txt"], folders: ["sub"])
        let session = try startRename("a.txt", in: s.window)
        type("a:b", in: session)
        s.window.go(to: s.folder.appendingPathComponent("sub", isDirectory: true))
        XCTAssertEqual(s.window.list.statusBar.messageText, Strings.message(for: .colon, typed: "a:b"))
        XCTAssertTrue(s.exists("a.txt"))
        XCTAssertEqual(session.phase, .ended)
    }

    func testOpeningTheItemBeingRenamedWaitsForTheAnswerAndOpensTheNewName() throws {
        let log = OpenerLog()
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        try scratch.file("a/a.txt", size: 3)
        let manager = WindowManager(services: try testServices(scratch, opened: log), showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        let session = try startRename("a.txt", in: window)
        type("new.txt", in: session)
        window.open([window.model.rows[0]], newWindow: false)
        XCTAssertTrue(log.urls.isEmpty, "not before the rename is answered")
        waitUntil { log.urls == [folder.appendingPathComponent("new.txt")] }
    }

    func testAFailedRenameDoesNotOpenAndShowsTheFailure() throws {
        let log = OpenerLog()
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        try scratch.file("a/a.txt", size: 3)
        try scratch.file("a/b.txt", size: 3)
        let manager = WindowManager(services: try testServices(scratch, opened: log), showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        let session = try startRename("a.txt", in: window)
        type("b.txt", in: session)
        window.open([window.model.rows[0]], newWindow: false)
        waitUntil { window.list.statusBar.messageText == "„b.txt“ gibt es hier schon." }
        // The failure is on screen; the open, if it came at all, would be decided in the same answer or one turn later.
        drainMainQueue()
        XCTAssertTrue(log.urls.isEmpty)
    }

    func testOpeningWhileTheAnswerIsAwaitedWaitsAndOpeningOtherRowsDoesNot() throws {
        let log = OpenerLog()
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        try scratch.file("a/a.txt", size: 3)
        try scratch.file("a/b.txt", size: 3)
        let services = try testServices(scratch, opened: log)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        let hold = Hold()
        services.operations.hooks.beforeRun = { _ in hold.semaphore.wait() }
        addTeardownBlock { hold.release() }
        let session = try startRename("a.txt", in: window)
        type("c.txt", in: session)
        enter(session)
        XCTAssertEqual(session.phase, .waiting)
        window.open([window.model.rows[1]], newWindow: false)
        XCTAssertEqual(log.urls, [folder.appendingPathComponent("b.txt")], "another row at once")
        window.open([window.model.rows[0]], newWindow: false)
        XCTAssertEqual(log.urls.count, 1)
        hold.release()
        waitUntil { log.urls.count == 2 }
        XCTAssertEqual(log.urls[1], folder.appendingPathComponent("c.txt"))
    }

    func testARowThatIsOnlyHiddenIsNotGone() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        try scratch.file("a/.x", size: 3)
        let services = try testServices(scratch)
        services.view.value.showHidden = true
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        let session = try startRename(".x", in: window)
        type("y.txt", in: session)
        window.toggleHiddenFiles(nil)
        waitUntil { FileManager.default.fileExists(atPath: folder.appendingPathComponent("y.txt").path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".x").path))
        XCTAssertNotEqual(window.list.statusBar.messageText, "„.x“ gibt es nicht mehr.")
    }

    func testTheFieldNeverJumpsToAHardLinkOfItsItem() throws {
        let s = try setup(files: ["a.txt"])
        try FileManager.default.linkItem(at: s.url("a.txt"), to: s.url("h.txt"))
        s.window.model.reload()
        waitUntil { s.window.model.rows.count == 2 }
        let session = try startRename("a.txt", in: s.window)
        try FileManager.default.removeItem(at: s.url("a.txt"))
        s.window.model.reload()
        waitUntil { s.window.renameSession == nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "„a.txt“ gibt es nicht mehr.")
        XCTAssertTrue(s.exists("h.txt"))
        XCTAssertEqual(session.phase, .ended)
    }

    func testEnterPathDoesNothingWhileTheAnswerIsAwaited() throws {
        let s = try setup(files: ["a.txt"])
        let hold = Hold()
        s.services.operations.hooks.beforeRun = { _ in hold.semaphore.wait() }
        addTeardownBlock { hold.release() }
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        enter(session)
        XCTAssertEqual(session.phase, .waiting)
        XCTAssertFalse(isMenuEnabled(#selector(BrowserActions.enterPath(_:)), in: s.window))
        hold.release()
        waitUntil { s.window.renameSession == nil }
        XCTAssertTrue(isMenuEnabled(#selector(BrowserActions.enterPath(_:)), in: s.window))
    }

    func testTabWithANameTheFilterHidesGoesOnAtOnce() throws {
        let s = try setup(files: ["a1.txt", "a2.txt"])
        s.window.model.filter = "a"
        let session = try startRename("a1.txt", in: s.window)
        // Out of reach for a test run: the Tab must go on by the load, not by the limit running out.
        session.settleLimitForTests = 3600
        type("x.txt", in: session)
        tab(session)
        waitUntil { s.window.renameSession?.item.name == "a2.txt" }
        escape(try XCTUnwrap(s.window.renameSession))
    }

    func testTheContextMenuOfTheWindowHasRenameForOneItemAfterPreview() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        s.window.list.showSelection(["a.txt"])
        let one = s.window.list.contextMenu(forRow: 0)
        let titles = one.items.map(\.title)
        XCTAssertEqual(
            titles,
            ["Öffnen", "Öffnen mit", "", "Vorschau", "Umbenennen", "", "Kopieren", "Ausschneiden", "Einfügen", "Pfad kopieren", "Als ZIP packen", "", "In den Papierkorb", "",
             "Neuer Ordner"])
        one.fire(at: try XCTUnwrap(titles.firstIndex(of: "Umbenennen")))
        XCTAssertEqual(s.window.renameSession?.item.name, "a.txt")
        escape(try XCTUnwrap(s.window.renameSession))
        s.window.list.showSelection(["a.txt", "b.txt"])
        XCTAssertFalse(s.window.list.contextMenu(forRow: 0).items.map(\.title).contains("Umbenennen"))
    }

    func testAClickIntoThePathBarEndsWithThePathBarAsFirstResponder() throws {
        let s = try setup(files: ["a.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        s.window.pathBar.beginEditing(text: "/tmp")
        let responder = s.window.window?.firstResponder
        XCTAssertTrue(responder is NSText, "\(String(describing: responder))")
        XCTAssertFalse(responder === s.window.list.table)
        XCTAssertTrue(s.window.pathBar.isEditing)
        waitUntil { s.exists("b.txt") }
        s.window.pathBar.cancelEditing()
    }

    func testAClickIntoTheSidebarEndsWithTheSidebarAsFirstResponder() throws {
        let s = try setup(files: ["a.txt"])
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        let table = s.window.sidebar.table
        XCTAssertEqual(s.window.window?.makeFirstResponder(table), true)
        XCTAssertTrue(s.window.window?.firstResponder === table)
        waitUntil { s.exists("b.txt") }
    }

    func testTheFieldStaysTheTopmostViewWhenRowsComeAndGo() throws {
        let names = (0..<150).map { String(format: "file %03d.txt", $0) }
        let s = try setup(files: names)
        let list = s.window.list
        list.showSelection(["file 010.txt"])
        let session = try startRename("file 010.txt", in: s.window)
        func isOnTop() -> Bool {
            guard let frame = session.field.superview.map({ _ in session.field.convert(session.field.bounds, to: nil) }),
                let theme = s.window.window?.contentView?.superview
            else { return false }
            let hit = theme.hitTest(theme.convert(NSPoint(x: frame.midX, y: frame.midY), from: nil))
            return hit === session.field || hit?.isDescendant(of: session.field) == true
        }
        XCTAssertTrue(isOnTop())
        // Scrolled out and back in: the table makes row views again.
        list.scrollY = 3000
        list.view.layoutSubtreeIfNeeded()
        list.scrollY = 0
        list.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(isOnTop())
        // Rows are added.
        for number in 0..<5 { try Data(count: 1).write(to: s.url(String(format: "aaa %d.txt", number))) }
        s.window.model.reload()
        waitUntil { s.window.model.rows.count == 155 }
        list.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(isOnTop())
        XCTAssertTrue(session.field.superview?.subviews.last === session.field)
        escape(session)
    }
}

/// Fix round 2.
extension RenameTests {
    /// Holds the first job only; the others run.
    private final class HoldFirst: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var taken = false
        func wait() {
            lock.lock()
            let mine = !taken
            taken = true
            lock.unlock()
            if mine { semaphore.wait() }
        }
        func release() { semaphore.signal() }
    }

    func testACommitBehindARenameOfItsFolderFindsItAfterItsWindowIsClosed() throws {
        let scratch = try Scratch()
        let sub = try scratch.folder("a/sub")
        try scratch.file("a/sub/f.txt", size: 3)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: sub)
        window.waitForRows(of: sub)
        let hold = HoldFirst()
        services.operations.hooks.beforeRun = { _ in hold.wait() }
        addTeardownBlock { hold.release() }
        let renamed = scratch.url.appendingPathComponent("a/renamed", isDirectory: true)
        let folderRename = Task { @MainActor in await services.operations.rename(sub, to: "renamed") }
        let session = try startRename("f.txt", in: window)
        type("g.txt", in: session)
        enter(session)
        XCTAssertEqual(session.phase, .waiting)
        window.window?.close()
        hold.release()
        waitUntil { FileManager.default.fileExists(atPath: renamed.appendingPathComponent("g.txt").path) }
        _ = folderRename
        XCTAssertEqual(manager.lostMessages, [])
    }

    func testACommitFindsItsFolderRenamedTwiceWhileItWaits() throws {
        let scratch = try Scratch()
        let sub = try scratch.folder("a/sub")
        try scratch.file("a/sub/f.txt", size: 3)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: sub)
        window.waitForRows(of: sub)
        let hold = HoldFirst()
        services.operations.hooks.beforeRun = { _ in hold.wait() }
        addTeardownBlock { hold.release() }
        let one = scratch.url.appendingPathComponent("a/one", isDirectory: true)
        let two = scratch.url.appendingPathComponent("a/two", isDirectory: true)
        let first = Task { @MainActor in await services.operations.rename(sub, to: "one") }
        let session = try startRename("f.txt", in: window)
        type("g.txt", in: session)
        enter(session)
        let second = Task { @MainActor in await services.operations.rename(one, to: "two") }
        hold.release()
        waitUntil { FileManager.default.fileExists(atPath: two.appendingPathComponent("g.txt").path) }
        _ = (first, second)
        XCTAssertEqual(manager.lostMessages, [])
        XCTAssertNil(window.list.statusBar.messageText)
    }

    private func leavingWithAnInvalidName(_ leave: (Setup) throws -> Void) throws {
        let s = try setup(files: ["a.txt"], folders: ["sub"])
        let session = try startRename("a.txt", in: s.window)
        type("a:b", in: session)
        s.window.window?.makeFirstResponder(s.window.list.table)
        try leave(s)
        waitUntil { s.window.model.folder.lastPathComponent == "sub" }
        XCTAssertEqual(s.window.list.statusBar.messageText, Strings.message(for: .colon, typed: "a:b"))
    }

    func testAFailureAnsweredAfterLeavingIsNotKeptThroughTheNextChangeOfFolder() throws {
        let s = try setup(files: ["a.txt", "b.txt"], folders: ["sub"])
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        s.window.go(to: s.folder.appendingPathComponent("sub", isDirectory: true))
        s.window.waitForRows(of: s.folder.appendingPathComponent("sub", isDirectory: true))
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "„b.txt“ gibt es hier schon.")
        s.window.goBack(nil)
        s.window.waitForRows(of: s.folder)
        XCTAssertNil(s.window.list.statusBar.messageText)
    }

    func testAFieldClosedBecauseItsRowWasHiddenIsNoLeaving() throws {
        let s = try setup(files: ["a.txt", "b.txt"], folders: ["sub"])
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        // Hidden from outside: the row goes while the file stays.
        XCTAssertEqual(chflags(s.url("a.txt").path, UInt32(UF_HIDDEN)), 0)
        s.window.model.reload()
        waitUntil { s.window.list.statusBar.messageText == "„b.txt“ gibt es hier schon." }
        s.window.go(to: s.folder.appendingPathComponent("sub", isDirectory: true))
        s.window.waitForRows(of: s.folder.appendingPathComponent("sub", isDirectory: true))
        XCTAssertNil(s.window.list.statusBar.messageText)
    }

    func testTheBubbleOfAFieldThatIsStillOpenGoesWithTheField() throws {
        let s = try setup(files: ["a.txt", "b.txt"], folders: ["sub"])
        let session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        enter(session)
        waitUntil { session.bubbleText == "„b.txt“ gibt es hier schon." }
        XCTAssertTrue((session.bubble as? RecordingBubble)?.anchor === session.field, "it points at the field")
        XCTAssertTrue(s.window.window?.firstResponder === session.field.currentEditor(), "the field keeps the focus")
        escape(session)
        XCTAssertNil(session.bubbleText)
        XCTAssertNil(s.window.list.statusBar.messageText)
        s.window.go(to: s.url("sub"))
        waitUntil { s.window.model.folder.lastPathComponent == "sub" }
        XCTAssertNil(s.window.list.statusBar.messageText)
    }

    func testTheBubbleGoesWhenTheFolderChangesOrTheWindowCloses() throws {
        let s = try setup(files: ["a.txt", "b.txt"], folders: ["sub"])
        var session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        enter(session)
        waitUntil { session.bubbleText != nil }
        s.window.go(to: s.url("sub"))
        XCTAssertNil(session.bubbleText, "a change of folder ends the field")
        s.window.waitForRows(of: s.url("sub"))
        // The commit of leaving fails again: no field is open now, so that goes to the status bar.
        waitUntil { s.window.list.statusBar.messageText == "„b.txt“ gibt es hier schon." }

        s.window.goBack(nil)
        s.window.waitForRows(of: s.folder)
        session = try startRename("a.txt", in: s.window)
        type("b.txt", in: session)
        enter(session)
        waitUntil { session.bubbleText != nil }
        s.window.window?.close()
        XCTAssertNil(session.bubbleText, "closing the window")
    }

    func testTheBubbleGoesWhenTheRowScrollsOutOfSight() throws {
        let names = (0..<200).map { String(format: "file %03d.txt", $0) }
        let s = try setup(files: names)
        s.window.window?.setContentSize(NSSize(width: 800, height: 400))
        s.window.window?.contentView?.layoutSubtreeIfNeeded()
        let session = try startRename("file 000.txt", in: s.window)
        type("file 001.txt", in: session)
        enter(session)
        waitUntil { session.bubbleText != nil }
        let table = s.window.list.table
        // A little: the row is still in sight.
        table.scroll(NSPoint(x: 0, y: 4))
        XCTAssertNotNil(session.bubbleText)
        table.scrollRowToVisible(190)
        XCTAssertNil(session.bubbleText)
        XCTAssertTrue(s.window.renameSession === session, "the field itself stays")
        escape(session)
    }

    func testAMessageOfACommitSurvivesGoingToAnotherFolder() throws {
        try leavingWithAnInvalidName { s in s.window.go(to: s.url("sub")) }
    }

    func testAMessageOfACommitSurvivesADoubleClickOnAFolder() throws {
        try leavingWithAnInvalidName { s in
            s.window.open([try XCTUnwrap(s.window.list.items.first { $0.name == "sub" })], newWindow: false)
        }
    }

    func testAMessageOfACommitSurvivesOpeningAFolderFromTheContextMenu() throws {
        try leavingWithAnInvalidName { s in
            s.window.list.showSelection(["sub"])
            let menu = s.window.list.contextMenu(forRow: 0)
            menu.fire(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Öffnen" }))
        }
    }

    func testAnActionWhileTabSettlesRunsAtOnceOnTheNewNameAndNothingIsLeftBehind() throws {
        let log = OpenerLog()
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        try scratch.file("a/a1.txt", size: 3)
        try scratch.file("a/a2.txt", size: 3)
        let services = try testServices(scratch, opened: log)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        let panel = FakePanel()
        window.preview.panel = panel
        window.bringToFront = {}
        let stale = try XCTUnwrap(window.list.items.first { $0.name == "a1.txt" })
        weak var weakSession: RenameSession?
        var openedWhileSettling: [URL] = []
        var previewed: [String] = []
        try autoreleasepool {
            let session = try startRename("a1.txt", in: window)
            weakSession = session
            session.didSettle = {
                window.open([stale], newWindow: false)
                openedWhileSettling = log.urls
                window.contextActions().preview(folder, [stale])
                previewed = window.preview.previewItemURLs.map(\.lastPathComponent)
            }
            type("x.txt", in: session)
            tab(session)
            waitUntil { window.renameSession?.item.name == "a2.txt" }
            escape(try XCTUnwrap(window.renameSession))
        }
        XCTAssertEqual(openedWhileSettling, [folder.appendingPathComponent("x.txt")])
        XCTAssertEqual(previewed, ["x.txt"])
        waitUntil { weakSession == nil }
        XCTAssertNil(weakSession)
    }
}

extension NSMenu {
    static func flattened(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(flattened) ?? []) }
    }
}
