import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// New folder, the Trash and undo from the menus, and what a window says after a job.
@MainActor
final class EditingTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let folder: URL
        let beeps: Beeps

        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
        var trashed: [String] {
            let trash = scratch.url.appendingPathComponent("trash")
            return ((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []).sorted()
        }
        var dialogs: RecordingPresenter { services.recorded }
    }

    final class Beeps {
        var count = 0
    }

    /// A volume without Trash.
    private struct NoTrash: Trasher {
        func trash(_ url: URL) throws -> URL { throw FileFailure(url: url, reason: .noTrash) }
    }

    private func setup(files: [String] = [], folders: [String] = [], noTrash: Bool = false) throws -> Setup {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        for name in files { try scratch.file("a/" + name, size: 3) }
        for name in folders { try scratch.folder("a/" + name) }
        var services = try testServices(scratch)
        if noTrash {
            let replaced = Services.make(
                supportDirectory: scratch.url.appendingPathComponent("support"), trasher: NoTrash(), finder: nil, apps: FakeApps(), viewer: FakeViewer(),
                pasteboard: scratch.pasteboard())
            services.operations = replaced.operations
        }
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        let beeps = Beeps()
        window.beep = { beeps.count += 1 }
        window.waitForRows(of: folder)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return Setup(scratch: scratch, services: services, manager: manager, window: window, folder: folder, beeps: beeps)
    }

    private func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenu.flattened(MainMenu.build()).first { $0.action == action } ?? NSMenuItem()
    }

    private var trashItem: NSMenuItem { menuItem(#selector(BrowserActions.moveToTrash(_:))) }
    private var undoItem: NSMenuItem { menuItem(#selector(BrowserActions.undoOperation(_:))) }
    private var newFolderItem: NSMenuItem { menuItem(#selector(BrowserActions.newFolder(_:))) }

    /// Sends the item's action the way AppKit does in the key window: to the first responder that answers it along
    /// the responder chain, after that one validated the item. False when nothing took it or it was off.
    @discardableResult
    private func perform(_ item: NSMenuItem, in controller: BrowserWindowController) -> Bool {
        guard let action = item.action, let window = controller.window else { return false }
        var chain: [NSResponder] = []
        var responder: NSResponder? = window.firstResponder ?? window
        while let current = responder {
            chain.append(current)
            responder = current.nextResponder
        }
        if let delegate = window.delegate as? NSResponder { chain.append(delegate) }
        guard let target = chain.first(where: { $0.responds(to: action) }) else { return false }
        if let validating = target as? NSMenuItemValidation, !validating.validateMenuItem(item) { return false }
        return NSApp.sendAction(action, to: target, from: item)
    }

    private func editor(of window: BrowserWindowController) -> NSTextView? {
        window.window?.firstResponder as? NSTextView
    }

    private func type(_ text: String, in session: RenameSession) {
        let editor = (session.field.currentEditor() as? NSTextView) ?? NSTextView()
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange)
    }

    private func command(_ selector: Selector, in session: RenameSession) {
        let editor = (session.field.currentEditor() as? NSTextView) ?? NSTextView()
        _ = session.control(session.field, textView: editor, doCommandBy: selector)
    }

    private func undo(in window: BrowserWindowController) {
        XCTAssertTrue(perform(undoItem, in: window), "⌘Z is on")
    }

    // MARK: - Review Focus 1

    func testTextFieldsKeepTheirKeys() throws {
        let s = try setup(files: ["Bericht.pdf", "b.txt"])
        XCTAssertEqual(trashItem.keyEquivalent, "\u{8}")
        XCTAssertEqual(trashItem.keyEquivalentModifierMask, [.command])
        XCTAssertEqual(undoItem.keyEquivalent, "z")
        XCTAssertEqual(undoItem.keyEquivalentModifierMask, [.command])
        // Something to undo, so a ⌘Z that reached the files would show.
        var renamed: Result<URL, FileFailure>?
        Task { renamed = await s.services.operations.rename(s.url("b.txt"), to: "c.txt") }
        waitUntil { renamed != nil }
        s.window.list.showSelection(["Bericht.pdf"])

        // The field of a rename.
        s.window.renameSelection(nil)
        let session = try XCTUnwrap(s.window.renameSession)
        let field = try XCTUnwrap(editor(of: s.window))
        field.setSelectedRange(NSRange(location: 7, length: 0))
        let item = undoItem
        XCTAssertFalse(s.window.validateMenuItem(item), "nothing typed yet")
        XCTAssertEqual(item.title, "Rückgängig", "while a text is edited")
        XCTAssertTrue(perform(trashItem, in: s.window))
        XCTAssertEqual(field.string, ".pdf")
        XCTAssertTrue(s.window.validateMenuItem(item))
        XCTAssertEqual(item.title, "Rückgängig")
        XCTAssertTrue(perform(undoItem, in: s.window))
        XCTAssertEqual(field.string, "Bericht.pdf")
        XCTAssertTrue(s.exists("Bericht.pdf") && s.exists("c.txt"))
        XCTAssertTrue(s.trashed.isEmpty)
        XCTAssertEqual(s.services.operations.undoAction, .rename, "the history is untouched")
        command(#selector(NSResponder.cancelOperation(_:)), in: session)

        // The path field.
        s.window.enterPath(nil)
        let path = try XCTUnwrap(editor(of: s.window))
        let text = path.string
        XCTAssertFalse(text.isEmpty)
        path.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        XCTAssertTrue(perform(trashItem, in: s.window))
        XCTAssertEqual(path.string, "")
        XCTAssertTrue(perform(undoItem, in: s.window))
        XCTAssertEqual(path.string, text)
        s.window.pathBar.cancelEditing()
        XCTAssertTrue(s.exists("Bericht.pdf") && s.exists("c.txt"))
        XCTAssertTrue(s.trashed.isEmpty)
        XCTAssertEqual(s.services.operations.undoAction, .rename)
        XCTAssertEqual(s.beeps.count, 0)
    }

    // MARK: - New folder

    func testNewFolderTakesTheFirstFreeNameClearsTheFilterAndOpensTheField() throws {
        let s = try setup(files: ["x.txt", "y.txt"])
        XCTAssertEqual(newFolderItem.keyEquivalent, "n")
        XCTAssertEqual(newFolderItem.keyEquivalentModifierMask, [.command, .shift])
        s.window.model.filter = "x"
        XCTAssertTrue(perform(newFolderItem, in: s.window))
        XCTAssertEqual(s.window.model.filter, "")
        waitUntil { s.window.renameSession != nil }
        XCTAssertTrue(s.exists("Neuer Ordner"))
        let session = try XCTUnwrap(s.window.renameSession)
        XCTAssertEqual(session.item.name, "Neuer Ordner")
        XCTAssertEqual(session.field.stringValue, "Neuer Ordner")
        XCTAssertEqual(s.window.model.selection, ["Neuer Ordner"])
        command(#selector(NSResponder.cancelOperation(_:)), in: session)
        XCTAssertTrue(perform(newFolderItem, in: s.window))
        waitUntil { s.window.renameSession?.item.name == "Neuer Ordner 2" }
        XCTAssertTrue(s.exists("Neuer Ordner 2"))
    }

    /// A volume that says "taken" to every name: after the last try the failure is shown, not nothing.
    func testANewFolderThatFindsNoFreeNameSaysSo() throws {
        let s = try setup(files: ["x.txt"])
        // Taken on disk before the list knows: the command starts with "Neuer Ordner" and tries the next ones.
        for number in 1...100 {
            try FileManager.default.createDirectory(
                at: s.url(number == 1 ? "Neuer Ordner" : "Neuer Ordner \(number)"), withIntermediateDirectories: false)
        }
        XCTAssertTrue(perform(newFolderItem, in: s.window))
        waitUntil { !s.dialogs.shown.isEmpty }
        XCTAssertEqual(s.dialogs.shown.map(\.content.title), ["Der neue Ordner wurde nicht angelegt."])
        XCTAssertEqual(s.dialogs.shown.first?.content.detail?.contains("„Neuer Ordner 100“ gibt es hier schon."), true)
        XCTAssertNil(s.window.renameSession)
    }

    /// The filter typed before the new folder is shown hides its row: the field is given up instead of opening
    /// whenever the filter is cleared; the folder is selected and shown then.
    func testANewFolderHiddenByTheFilterGetsNoFieldLater() throws {
        let s = try setup(files: ["x.txt", "y.txt"])
        XCTAssertTrue(perform(newFolderItem, in: s.window))
        s.window.model.filter = "x"
        // The first load that holds the folder shows no row for it: the field is given up there.
        waitUntil { s.window.pendingNewFolder?.opensField == false }
        XCTAssertEqual(s.window.model.totalCount, 3)
        XCTAssertNil(s.window.renameSession)
        s.window.model.filter = ""
        drainMainQueue()
        XCTAssertNil(s.window.renameSession, "no field minutes later")
        XCTAssertEqual(s.window.model.selection, ["Neuer Ordner"])
    }

    /// The user selects another row while the new folder is hidden by the filter: their choice stays when the
    /// filter is cleared.
    func testASelectionByTheUserDropsTheWishToSelectTheNewFolder() throws {
        let s = try setup(files: ["x.txt", "y.txt"])
        XCTAssertTrue(perform(newFolderItem, in: s.window))
        s.window.model.filter = "t"  // shows x.txt and y.txt, not the new folder
        waitUntil { s.window.pendingNewFolder?.opensField == false }
        let row = try XCTUnwrap(s.window.list.items.firstIndex { $0.name == "y.txt" })
        s.window.list.table.selectRowIndexes([row], byExtendingSelection: false)
        XCTAssertNil(s.window.pendingNewFolder, "the user chose")
        s.window.model.filter = ""
        drainMainQueue()
        XCTAssertEqual(s.window.model.selection, ["y.txt"])
        XCTAssertNil(s.window.renameSession)
    }

    func testANewFolderKeepsItsNameAfterEscAndUndoTakesBackTheNameFirst() throws {
        let s = try setup(files: ["x.txt"])
        s.window.newFolder(nil)
        waitUntil { s.window.renameSession != nil }
        var session = try XCTUnwrap(s.window.renameSession)
        type("Abc", in: session)
        command(#selector(NSResponder.cancelOperation(_:)), in: session)
        XCTAssertTrue(s.exists("Neuer Ordner"))
        XCTAssertFalse(s.exists("Abc"))

        s.window.newFolder(nil)
        waitUntil { s.window.renameSession?.item.name == "Neuer Ordner 2" }
        session = try XCTUnwrap(s.window.renameSession)
        type("Projekt", in: session)
        command(#selector(NSResponder.insertNewline(_:)), in: session)
        waitUntil { s.exists("Projekt") && s.window.renameSession == nil }
        let item = undoItem
        XCTAssertTrue(s.window.validateMenuItem(item))
        XCTAssertEqual(item.title, "Umbenennen rückgängig")
        undo(in: s.window)
        waitUntil { s.exists("Neuer Ordner 2") && !s.exists("Projekt") }
        XCTAssertTrue(s.window.validateMenuItem(item))
        XCTAssertEqual(item.title, "Neuer Ordner rückgängig")
        undo(in: s.window)
        waitUntil { !s.exists("Neuer Ordner 2") }
        XCTAssertEqual(s.trashed, ["Neuer Ordner 2"])
    }

    func testANameTakenMeanwhileMakesTheNewFolderTakeTheNext() throws {
        let s = try setup(files: ["x.txt"])
        // Made from outside just now: the list may not know it yet.
        try FileManager.default.createDirectory(at: s.url("Neuer Ordner"), withIntermediateDirectories: false)
        s.window.newFolder(nil)
        waitUntil { s.window.renameSession?.item.name == "Neuer Ordner 2" }
        XCTAssertTrue(s.exists("Neuer Ordner 2"))
    }

    // MARK: - Trash

    func testTrashTakesTheSelectionWithoutAQuestionSaysSoAndSelectsTheNextRow() throws {
        // The Finder's sound at the end of each trash job, expected here: 2 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash, .movedToTrash])
        let s = try setup(files: ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"])
        s.window.list.showSelection(["b.txt", "c.txt", "d.txt"])
        XCTAssertTrue(perform(trashItem, in: s.window))
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "3 Objekte in den Papierkorb gelegt. ⌘Z holt sie zurück.")
        XCTAssertEqual(s.trashed, ["b.txt", "c.txt", "d.txt"])
        XCTAssertTrue(s.dialogs.shown.isEmpty, "no question")
        waitUntil { s.window.model.rows.map(\.name) == ["a.txt", "e.txt"] && s.window.model.selection == ["e.txt"] }
        XCTAssertEqual(s.window.list.selectedItems.map(\.name), ["e.txt"])
        // The last row: the one before it.
        XCTAssertTrue(perform(trashItem, in: s.window))
        waitUntil { s.window.model.rows.map(\.name) == ["a.txt"] && s.window.model.selection == ["a.txt"] }
        waitUntil { s.services.isSettled }
        XCTAssertEqual(s.window.list.statusBar.messageText, "„e.txt“ in den Papierkorb gelegt. ⌘Z holt es zurück.")
        XCTAssertEqual(s.beeps.count, 0)
    }

    private func selected(_ s: Setup) -> [String] { s.window.list.selectedItems.map(\.name) }

    func testTrashAgainAndAgainMovesTheSelectionAtOnceAndNeverTrashesTwice() throws {
        // The Finder's sound at the end of each trash job, expected here: 3 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash, .movedToTrash, .movedToTrash])
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        s.window.list.showSelection(["a.txt"])
        s.window.moveToTrash(nil)
        XCTAssertEqual(selected(s), ["b.txt"], "at the key press")
        s.window.moveToTrash(nil)
        XCTAssertEqual(selected(s), ["c.txt"])
        s.window.moveToTrash(nil)
        XCTAssertEqual(selected(s), [], "nothing left that is not on its way")
        s.window.moveToTrash(nil)
        XCTAssertEqual(s.beeps.count, 1)
        waitUntil { s.trashed == ["a.txt", "b.txt", "c.txt"] && s.services.isSettled }
        waitUntil { s.window.model.rows.isEmpty }
        XCTAssertTrue(s.dialogs.shown.isEmpty, "no question")
        // Three jobs, three messages; which one ends last is not fixed.
        XCTAssertTrue(s.window.list.statusBar.messageText?.hasSuffix("in den Papierkorb gelegt. ⌘Z holt es zurück.") == true)
    }

    func testWhatATrashLeftBehindIsSelectedAgainUnlessTheUserChoseOther() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        let locked = s.url("a.txt").path
        XCTAssertEqual(lchflags(locked, UInt32(UF_IMMUTABLE)), 0)
        defer { lchflags(locked, 0) }
        s.window.list.showSelection(["a.txt"])
        s.window.moveToTrash(nil)
        XCTAssertEqual(selected(s), ["b.txt"])
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.skip)
        waitUntil { s.services.isSettled && s.window.list.statusBar.messageText != nil }
        waitUntil { self.selected(s) == ["a.txt"] }

        s.window.list.statusBar.clearMessage()
        s.window.moveToTrash(nil)
        waitUntil { s.dialogs.open.count == 1 }
        s.window.list.showSelection(["c.txt"])
        s.dialogs.open[0].press(.skip)
        waitUntil { s.services.isSettled && s.window.list.statusBar.messageText != nil }
        s.window.model.reload()
        waitUntil { s.window.model.state == .loaded }
        XCTAssertEqual(selected(s), ["c.txt"], "the user chose another row meanwhile")
        XCTAssertTrue(s.exists("a.txt"))
    }

    func testAnItemGoneBeforeTheTrashIsNoQuestion() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        s.window.list.showSelection(["b.txt"])
        // In the same turn of the main thread: the list does not know yet.
        try FileManager.default.removeItem(at: s.url("b.txt"))
        s.window.moveToTrash(nil)
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "„b.txt“ gibt es nicht mehr.")
        XCTAssertTrue(s.dialogs.shown.isEmpty)
    }

    func testTrashWithoutASelectionBeeps() throws {
        let s = try setup(files: ["a.txt"])
        s.window.list.showSelection([])
        XCTAssertFalse(s.window.validateMenuItem(trashItem))
        s.window.moveToTrash(nil)
        XCTAssertEqual(s.beeps.count, 1)
        XCTAssertTrue(s.exists("a.txt"))
    }

    func testWithoutATrashItAsksBeforeDeletingForGoodWithCancelAsDefault() throws {
        // The Finder's sound at the end of each trash job, expected here: one deletion.
        _ = ExpectedEffects(self, expecting: [.deleted])
        let s = try setup(files: ["a.txt", "b.txt"], noTrash: true)
        s.window.list.showSelection(["a.txt"])
        s.window.moveToTrash(nil)
        waitUntil { s.dialogs.open.count == 1 }
        let question = s.dialogs.open[0]
        XCTAssertTrue(question.window === s.window.window)
        XCTAssertEqual(question.content.title, "„a.txt“ endgültig löschen?")
        XCTAssertTrue(question.content.detail?.hasSuffix("Das lässt sich nicht rückgängig machen.") == true)
        XCTAssertEqual(question.content.defaultButton?.choice, .cancel)
        question.press(.cancel)
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertTrue(s.exists("a.txt"))
        XCTAssertEqual(s.window.list.statusBar.messageText, Strings.skipped([s.url("a.txt")]))
        XCTAssertEqual(s.window.model.selection, ["a.txt"], "what stayed stays selected")

        s.window.list.statusBar.clearMessage()
        s.window.moveToTrash(nil)
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.delete)
        waitUntil { !s.exists("a.txt") && s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "1 Objekt endgültig gelöscht.")
        XCTAssertNil(s.services.operations.undoAction, "nothing to take back")
    }

    // MARK: - Undo

    func testTheUndoItemNamesWhatItTakesBack() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt", "d.txt"], folders: ["sub"])
        let center = s.services.operations
        let item = undoItem
        XCTAssertFalse(s.window.validateMenuItem(item))
        XCTAssertEqual(item.title, "Rückgängig")
        func check(_ title: String, line: UInt = #line) {
            XCTAssertTrue(s.window.validateMenuItem(item), line: line)
            XCTAssertEqual(item.title, title, line: line)
        }
        let dialogs = OperationDialogs(window: { nil }, kind: .transfer(.move), queue: s.services.dialogs)
        var done = false
        Task {
            _ = await center.rename(s.url("a.txt"), to: "z.txt")
            done = true
        }
        waitUntil { done }
        check("Umbenennen rückgängig")
        done = false
        Task {
            let sources = ["b.txt", "c.txt", "d.txt"].map { s.url($0) }
            _ = await center.transfer(TransferRequest(kind: .move, sources: sources, folder: s.url("sub")), decider: dialogs) {}
            done = true
        }
        waitUntil { done }
        check("Verschieben von 3 Objekten rückgängig")
        done = false
        Task {
            let sources = ["b.txt", "c.txt", "d.txt"].map { s.url("sub/" + $0) }
            _ = await center.transfer(TransferRequest(kind: .copy, sources: sources, folder: s.folder), decider: dialogs) {}
            done = true
        }
        waitUntil { done }
        check("Kopieren von 3 Objekten rückgängig")
        done = false
        Task {
            _ = await center.trash([s.url("z.txt")], decider: dialogs)
            done = true
        }
        waitUntil { done }
        check("Papierkorb: 1 Objekt zurückholen")
        s.window.newFolder(nil)
        waitUntil { s.window.renameSession != nil }
        XCTAssertFalse(s.window.validateMenuItem(item), "the field has nothing to undo")
        XCTAssertEqual(item.title, "Rückgängig")
        command(#selector(NSResponder.cancelOperation(_:)), in: try XCTUnwrap(s.window.renameSession))
        check("Neuer Ordner rückgängig")
    }

    func testUndoWorksInEveryWindowAndSelectsWhatCameBackWhereItWasPressed() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        let other = s.manager.newWindow(at: s.folder)
        other.waitForRows(of: s.folder)
        s.window.list.showSelection(["a.txt", "b.txt"])
        s.window.moveToTrash(nil)
        waitUntil { !s.exists("a.txt") && !s.exists("b.txt") }
        waitUntil { other.model.rows.map(\.name) == ["c.txt"] }
        let item = undoItem
        XCTAssertTrue(other.validateMenuItem(item))
        XCTAssertEqual(item.title, "Papierkorb: 2 Objekte zurückholen")
        undo(in: other)
        waitUntil { s.exists("a.txt") && s.exists("b.txt") }
        waitUntil { other.model.selection == ["a.txt", "b.txt"] && other.list.selectedItems.count == 2 }
        waitUntil { s.window.model.rows.count == 3 }
        XCTAssertFalse(s.window.model.selection.contains("a.txt"), "other windows only reload")
        XCTAssertEqual(other.list.statusBar.messageText, "2 Objekte aus dem Papierkorb zurückgeholt.")
        XCTAssertTrue(s.dialogs.shown.isEmpty)
        // Nothing left: beeps, each time.
        let beeps = Beeps()
        other.beep = { beeps.count += 1 }
        other.undoOperation(nil)
        other.undoOperation(nil)
        XCTAssertEqual(beeps.count, 2)
    }

    func testTheUndoMessageCountsWhatTheEntryHolds() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        let locked = s.url("c.txt").path
        XCTAssertEqual(lchflags(locked, UInt32(UF_IMMUTABLE)), 0)
        defer { lchflags(locked, 0) }
        s.window.list.showSelection(["a.txt", "b.txt", "c.txt"])
        s.window.moveToTrash(nil)
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.skip)
        waitUntil { s.services.isSettled && s.window.list.statusBar.messageText != nil }
        s.window.list.statusBar.clearMessage()
        undo(in: s.window)
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "2 Objekte aus dem Papierkorb zurückgeholt.")
    }

    func testAnUndoWhoseTrashLeftNothingSaysNothingAndKeepsTheTrashMessage() throws {
        let s = try setup(files: ["a.txt", "r.txt"])
        let center = s.services.operations
        var renamed = false
        Task { _ = await center.rename(s.url("r.txt"), to: "s.txt"); renamed = true }
        waitUntil { renamed }
        let gate = DispatchSemaphore(value: 0)
        center.hooks.beforeRun = { _ in
            if gate.wait(timeout: .now() + 30) == .timedOut { XCTFail("held trash was never released") }
        }
        s.window.list.showSelection(["a.txt"])
        s.window.moveToTrash(nil)
        waitUntil { center.jobs.first?.state == .running }
        try FileManager.default.removeItem(at: s.url("a.txt"))
        undo(in: s.window)
        center.hooks.beforeRun = nil
        gate.signal()
        waitUntil { center.jobs.isEmpty && s.window.list.statusBar.messageText != nil }
        // Give a wrong message the time it would need to arrive.
        let settled = expectation(description: "main queue drained")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 30)
        XCTAssertEqual(s.window.list.statusBar.messageText, "„a.txt“ gibt es nicht mehr.")
        XCTAssertTrue(s.exists("s.txt"), "the older rename stays")
        XCTAssertFalse(s.exists("r.txt"))
        XCTAssertTrue(s.dialogs.shown.isEmpty)
    }

    func testARefusedUndoSaysWhatAndWhyAndTheSecondGivesItUp() throws {
        let s = try setup(files: ["x.txt"])
        s.window.newFolder(nil)
        waitUntil { s.window.renameSession != nil }
        command(#selector(NSResponder.cancelOperation(_:)), in: try XCTUnwrap(s.window.renameSession))
        // Something lands in the new folder: taking it back would trash that too.
        try s.scratch.file("a/Neuer Ordner/inside.txt", size: 3)
        undo(in: s.window)
        waitUntil { s.dialogs.open.count == 1 }
        let first = s.dialogs.open[0]
        XCTAssertTrue(first.window === s.window.window)
        XCTAssertEqual(first.content.title, "Das Anlegen des neuen Ordners ließ sich nicht rückgängig machen.")
        let detail = first.content.detail ?? ""
        XCTAssertTrue(detail.contains("„"), "names the file: \(detail)")
        XCTAssertFalse(detail.contains(Strings.undoGivenUp))
        XCTAssertEqual(first.content.buttons.map(\.title), ["OK"])
        first.press(.ok)
        XCTAssertTrue(s.exists("Neuer Ordner/inside.txt"))
        let item = undoItem
        XCTAssertTrue(s.window.validateMenuItem(item))
        XCTAssertEqual(item.title, "Neuer Ordner rückgängig", "back in the history")
        undo(in: s.window)
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertTrue(s.dialogs.open[0].content.detail?.hasSuffix(Strings.undoGivenUp) == true)
        s.dialogs.open[0].press(.ok)
        XCTAssertFalse(s.window.validateMenuItem(item))
        XCTAssertTrue(s.exists("Neuer Ordner/inside.txt"))
        XCTAssertEqual(s.dialogs.shown.count, 2, "said once each time")
    }

    // MARK: - When the commands are off

    private func isOn(_ item: NSMenuItem, in window: BrowserWindowController) -> Bool { window.validateMenuItem(item) }

    private func contextTitles(on window: BrowserWindowController, items names: [String]) -> [(String, Bool)] {
        let items = window.model.rows.filter { names.contains($0.name) }
        let menu = ContextMenu.menu(for: items, in: window.model.folder, actions: window.list.contextActions)
        return menu.items.filter { !$0.isSeparatorItem }.map { ($0.title, $0.isEnabled) }
    }

    func testTheContextMenuHasTrashAndNewFolderAndBothAct() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup(files: ["a.txt", "b.txt"])
        let items = s.window.model.rows.filter { $0.name == "a.txt" }
        let menu = ContextMenu.menu(for: items, in: s.folder, actions: s.window.list.contextActions)
        let titles = menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        XCTAssertEqual(Array(titles.suffix(4)), ["-", "In den Papierkorb", "-", "Neuer Ordner"])
        let empty = ContextMenu.menu(for: [], in: s.folder, actions: s.window.list.contextActions)
        XCTAssertEqual(empty.items.map(\.title), ["Einfügen", "Neuer Ordner", "Pfad kopieren"])
        // The entry acts on the item it was built for, whatever is selected now.
        s.window.list.showSelection(["b.txt"])
        menu.fire(at: titles.firstIndex(of: "In den Papierkorb")!)
        waitUntil { !s.exists("a.txt") }
        XCTAssertTrue(s.exists("b.txt"))
        empty.fire(at: 1)
        waitUntil { s.window.renameSession?.item.name == "Neuer Ordner" }
    }

    func testChangingCommandsAreOffWhileAnotherFolderOpensAndWhenTheListShowsAnError() throws {
        let s = try setup(files: ["a.txt"], folders: ["sub", "closed"])
        s.window.list.showSelection(["a.txt"])
        XCTAssertTrue(isOn(trashItem, in: s.window))
        XCTAssertTrue(isOn(newFolderItem, in: s.window))
        XCTAssertTrue(contextTitles(on: s.window, items: ["a.txt"]).filter { ["In den Papierkorb", "Neuer Ordner"].contains($0.0) }.allSatisfy(\.1))

        s.window.go(to: s.url("sub"))
        XCTAssertFalse(isOn(trashItem, in: s.window))
        XCTAssertFalse(isOn(newFolderItem, in: s.window))
        let offWhileOpening = contextTitles(on: s.window, items: ["a.txt"])
        XCTAssertEqual(offWhileOpening.filter { ["In den Papierkorb", "Neuer Ordner"].contains($0.0) }.map(\.1), [false, false])
        // A command that comes all the same changes nothing.
        s.window.moveToTrash(nil)
        s.window.newFolder(nil)
        s.window.waitForRows(of: s.url("sub"))
        XCTAssertTrue(s.exists("a.txt"))
        XCTAssertFalse(s.exists("sub/Neuer Ordner"))
        XCTAssertEqual(s.beeps.count, 2)

        let closed = s.url("closed")
        XCTAssertEqual(chmod(closed.path, 0), 0)
        defer { chmod(closed.path, 0o755) }
        s.window.go(to: closed)
        waitUntil {
            if case .failed = s.window.model.state { return true }
            return false
        }
        XCTAssertFalse(isOn(newFolderItem, in: s.window))
        XCTAssertFalse(isOn(trashItem, in: s.window))
    }

    func testChangingCommandsAreOffWhileTheVolumeIsEjected() throws {
        let scratch = try Scratch()
        let volumeFolder = try scratch.folder("vol/Backup")
        try scratch.file("vol/Backup/a.txt", size: 3)
        var services = try testServices(scratch)
        let volume = Volume(
            url: volumeFolder, name: "Backup", isEjectable: true, isNetwork: false, freeBytes: 1, deviceID: "disk9",
            identity: "uuid:B")
        services.volumes = { [volume] }
        let gate = EjectGate()
        services.eject = { _ in await gate.wait() }
        // A window of its own: nothing sends it away from the volume.
        let window = BrowserWindowController(folder: volumeFolder, select: [], services: services)
        window.waitForRows(of: volumeFolder)
        window.list.showSelection(["a.txt"])
        XCTAssertTrue(window.validateMenuItem(trashItem))
        window.eject(volume)
        waitUntil { window.sidebarSource.isEjecting(volume) }
        XCTAssertFalse(window.validateMenuItem(trashItem))
        XCTAssertFalse(window.validateMenuItem(newFolderItem))
        gate.open()
        waitUntil { !window.sidebarSource.isEjecting(volume) }
    }

    // MARK: - After a job

    private func outcome(_ change: (inout OperationOutcome) -> Void) -> OperationOutcome {
        var outcome = OperationOutcome()
        change(&outcome)
        return outcome
    }

    func testWhatAJobLeftBehindIsAlwaysSaidOnce() {
        let urls = ["a.txt", "b.txt", "c.txt"].map { URL(fileURLWithPath: "/demo/" + $0) }
        let step = UndoStep.recreateFolder(urls[0], path: urls[0].path)
        let trash = JobEnd(.trash, requested: urls, outcome: outcome {
            $0.undo = [step, step, step]
            $0.trashed = urls
        })
        XCTAssertEqual(trash.status, "3 Objekte in den Papierkorb gelegt. ⌘Z holt sie zurück.")
        XCTAssertNil(trash.sheet)

        let skipped = JobEnd(.trash, requested: urls, outcome: outcome {
            $0.undo = [step]
            $0.trashed = [urls[0]]
            $0.skipped = [urls[1], urls[2]]
        })
        XCTAssertEqual(skipped.status, "„a.txt“ in den Papierkorb gelegt. ⌘Z holt es zurück. " + Strings.skipped([urls[1], urls[2]]))
        XCTAssertTrue(Strings.skipped([urls[1], urls[2]]).contains("„b.txt“ und „c.txt“"))

        let kept = JobEnd(.transfer(.move), requested: urls, outcome: outcome {
            $0.placed = urls.map { URL(fileURLWithPath: "/demo/target/" + $0.lastPathComponent) }
            $0.keptOriginals = urls
        })
        XCTAssertEqual(
            kept.status,
            "3 Objekte verschoben. 3 Originale sind geblieben, weil sich dort etwas geändert hat oder sie sich nicht entfernen ließen.")

        let cancelled = JobEnd(.transfer(.copy), requested: urls, outcome: outcome {
            $0.placed = [urls[0]]
            $0.isCancelled = true
        })
        XCTAssertEqual(cancelled.status, "Abgebrochen. Bis dahin: „a.txt“ kopiert.")
        let nothing = JobEnd(.transfer(.copy), requested: urls, outcome: outcome { $0.isCancelled = true })
        XCTAssertNil(nothing.status)
        XCTAssertNil(nothing.sheet)

        // A failure that was a question is not shown again; one that never was is a sheet.
        let failure = FileFailure(url: urls[0], reason: .locked)
        let asked = JobEnd(.trash, requested: urls, outcome: outcome {
            $0.failure = failure
            $0.isCancelled = true
        })
        XCTAssertNil(asked.sheet)
        let refused = JobEnd(.transfer(.copy), requested: urls, outcome: outcome { $0.failure = failure })
        XCTAssertEqual(refused.sheet?.title, Strings.message(for: failure))
        XCTAssertEqual(refused.sheet?.buttons.map(\.title), ["OK"])

        let givenUp = JobEnd(.undo, requested: [], outcome: outcome {
            $0.undone = .move(3)
            $0.failure = failure
            $0.undoGivenUp = true
        })
        XCTAssertEqual(givenUp.sheet?.title, "Das Verschieben von 3 Objekten ließ sich nicht rückgängig machen.")
        XCTAssertEqual(givenUp.sheet?.detail, Strings.message(for: failure) + " " + Strings.undoGivenUp)
        let partly = JobEnd(.undo, requested: [], outcome: outcome {
            $0.undone = .move(3)
            $0.failure = failure
            $0.moved = [(from: urls[0], to: urls[1])]
        })
        XCTAssertEqual(partly.sheet?.title, "Das Verschieben von 3 Objekten ließ sich nur zum Teil rückgängig machen.")
        let behind = JobEnd(.undo, requested: [], outcome: outcome { $0.isCancelled = true })
        XCTAssertNil(behind.status)
        XCTAssertNil(behind.sheet)
    }

    func testTheTrashSaysWhatWentWhereAlsoAfterACancel() {
        let urls = ["a.txt", "b.txt", "c.txt"].map { URL(fileURLWithPath: "/demo/" + $0) }
        let vanished = JobEnd(.trash, requested: [urls[1]], outcome: outcome { $0.vanished = [urls[1]] })
        XCTAssertEqual(vanished.status, "„b.txt“ gibt es nicht mehr.")
        let three = JobEnd(.trash, requested: urls, outcome: outcome { $0.vanished = urls })
        XCTAssertEqual(three.status, "3 Objekte gibt es nicht mehr.")

        let deleted = JobEnd(.trash, requested: urls, outcome: outcome {
            $0.deletedForGood = [urls[0]]
            $0.failure = FileFailure(url: urls[1], reason: .locked)
            $0.isCancelled = true
        })
        XCTAssertEqual(deleted.status, "Abgebrochen. Bis dahin: 1 Objekt endgültig gelöscht.")
        XCTAssertNil(deleted.sheet)
        let refused = JobEnd(.trash, requested: urls, outcome: outcome {
            $0.deletedForGood = [urls[0], urls[1]]
            $0.failure = FileFailure(url: urls[2], reason: .noPermission)
        })
        XCTAssertEqual(refused.status, "2 Objekte endgültig gelöscht.")

        // Trashed without a stamp: it went, but ⌘Z cannot bring it back.
        let unstamped = JobEnd(.trash, requested: urls, outcome: outcome { $0.trashed = [urls[0]] })
        XCTAssertEqual(unstamped.status, "„a.txt“ in den Papierkorb gelegt.")
    }

    func testASuccessfulUndoSaysSo() {
        let expected: [(UndoEntry.Action, String)] = [
            (.rename, "Umbenennen rückgängig gemacht."),
            (.move(3), "Verschieben von 3 Objekten rückgängig gemacht."),
            (.move(1), "Verschieben von 1 Objekt rückgängig gemacht."),
            (.copy(2), "Kopieren von 2 Objekten rückgängig gemacht."),
            (.copy(1), "Kopieren von 1 Objekt rückgängig gemacht."),
            (.trash(3), "3 Objekte aus dem Papierkorb zurückgeholt."),
            (.trash(1), "1 Objekt aus dem Papierkorb zurückgeholt."),
            (.newFolder, "Neuer Ordner rückgängig gemacht."),
        ]
        for (action, text) in expected {
            XCTAssertEqual(JobEnd(.undo, requested: [], outcome: outcome { $0.undone = action }).status, text)
        }
        XCTAssertNil(JobEnd(.undo, requested: [], outcome: outcome {
            $0.undone = .rename
            $0.isCancelled = true
        }).status)
        XCTAssertNil(JobEnd(.undo, requested: [], outcome: OperationOutcome()).status, "took back nothing")
    }
}

/// Holds an eject until the test opens it.
private final class EjectGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume()
    }
}
