import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// ⌘C, ⌘X, ⌘V and ⌥⌘V through the real menu items, the context menu, and what follows a paste. Every test works on a
/// pasteboard of its own.
@MainActor
final class PasteCommandTests: XCTestCase {
    final class Beeps {
        var count = 0
    }

    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        /// On "a" (several files), "b" (one file "y.txt") and "c" (empty).
        let a: BrowserWindowController
        let b: BrowserWindowController
        let c: BrowserWindowController
        let beeps: Beeps

        func url(_ path: String) -> URL { scratch.url.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
        func names(_ folder: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []).sorted()
        }
        var clipboard: FileClipboard { services.clipboard }
        var dialogs: RecordingPresenter { services.recorded }
        var center: OperationCenter { services.operations }

        /// Another window on `path` of the scratch folder.
        func window(at path: String) -> BrowserWindowController {
            let folder = url(path)
            let window = manager.newWindow(at: folder)
            let beeps = beeps
            window.beep = { beeps.count += 1 }
            window.waitForRows(of: folder)
            return window
        }
    }

    private func setup(
        files: [String] = ["x.txt", "z.txt"], folders: [String] = ["sub"], inB: [String] = ["y.txt"]
    ) throws -> Setup {
        let scratch = try Scratch()
        for name in files { try scratch.file("a/" + name, size: 3) }
        for name in folders { try scratch.folder("a/" + name) }
        for name in inB { try scratch.file("b/" + name, size: 3) }
        try scratch.folder("c")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let beeps = Beeps()
        func open(_ name: String) -> BrowserWindowController {
            let folder = scratch.url.appendingPathComponent(name, isDirectory: true)
            let window = manager.newWindow(at: folder)
            window.beep = { beeps.count += 1 }
            window.waitForRows(of: folder)
            window.window?.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        return Setup(scratch: scratch, services: services, manager: manager, a: open("a"), b: open("b"), c: open("c"), beeps: beeps)
    }

    // MARK: - Menu plumbing

    private func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenu.flattened(MainMenu.build()).first { $0.action == action } ?? NSMenuItem()
    }

    private var copyItem: NSMenuItem { menuItem(#selector(NSText.copy(_:))) }
    private var cutItem: NSMenuItem { menuItem(#selector(NSText.cut(_:))) }
    private var pasteItem: NSMenuItem { menuItem(#selector(NSText.paste(_:))) }
    private var moveHereItem: NSMenuItem { menuItem(#selector(BrowserActions.moveItemsHere(_:))) }
    private var undoItem: NSMenuItem { menuItem(#selector(BrowserActions.undoOperation(_:))) }

    private func chain(of controller: BrowserWindowController) -> [NSResponder] {
        var result: [NSResponder] = []
        var responder: NSResponder? = controller.window?.firstResponder ?? controller.window
        while let current = responder {
            result.append(current)
            responder = current.nextResponder
        }
        if let delegate = controller.window?.delegate as? NSResponder { result.append(delegate) }
        return result
    }

    /// The responder AppKit would send the item's action to in the key window.
    private func target(of item: NSMenuItem, in controller: BrowserWindowController) -> NSResponder? {
        guard let action = item.action else { return nil }
        return chain(of: controller).first { $0.responds(to: action) }
    }

    /// Sends the action to that responder after it validated the item; false when nothing took it or it was off.
    @discardableResult
    private func perform(_ item: NSMenuItem, in controller: BrowserWindowController) -> Bool {
        guard let action = item.action, let target = target(of: item, in: controller) else { return false }
        if let validating = target as? NSMenuItemValidation, !validating.validateMenuItem(item) { return false }
        return NSApp.sendAction(action, to: target, from: item)
    }

    private func select(_ names: Set<String>, in window: BrowserWindowController) {
        window.list.showSelection(names)
        XCTAssertEqual(Set(window.list.selectedItems.map(\.name)), names)
    }

    private func idle(_ s: Setup) { waitUntil { s.services.isSettled } }

    // MARK: - The menus

    func testTheEditMenuHasPasteAsEinfuegenAndMoveHere() {
        let items = NSMenu.flattened(MainMenu.build())
        XCTAssertNil(items.first { $0.title == "Einsetzen" })
        XCTAssertEqual(pasteItem.title, "Einfügen")
        XCTAssertEqual(pasteItem.keyEquivalent, "v")
        XCTAssertEqual(pasteItem.keyEquivalentModifierMask, [.command])
        XCTAssertEqual(moveHereItem.title, "Hierher verschieben")
        XCTAssertEqual(moveHereItem.keyEquivalent, "v")
        XCTAssertEqual(moveHereItem.keyEquivalentModifierMask, [.command, .option])
        for (item, key) in [(copyItem, "c"), (cutItem, "x")] {
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, [.command])
        }
        XCTAssertEqual(copyItem.action, NSSelectorFromString("copy:"))
        XCTAssertEqual(cutItem.action, NSSelectorFromString("cut:"))
        XCTAssertEqual(pasteItem.action, NSSelectorFromString("paste:"))
    }

    // MARK: - Copy and paste

    func testCopyThenPasteInAnotherFolderCopiesAndSelectsWhatCame() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        // With the focus in the list, as in use: the commands get through the list to the window.
        XCTAssertTrue(s.a.window?.makeFirstResponder(s.a.list.table) == true)
        for item in [copyItem, cutItem, pasteItem] {
            XCTAssertTrue(target(of: item, in: s.a) === s.a, item.title)
        }
        XCTAssertTrue(perform(copyItem, in: s.a))
        XCTAssertTrue(s.clipboard.hasFiles)
        XCTAssertFalse(s.clipboard.isCut)
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.exists("b/x.txt") }
        idle(s)
        XCTAssertTrue(s.exists("a/x.txt"), "a copy leaves the original")
        waitUntil { s.b.model.selection == ["x.txt"] && s.b.list.selectedItems.map(\.name) == ["x.txt"] }
        XCTAssertEqual(s.b.list.statusBar.messageText, Strings.copied([s.url("b/x.txt")]))
        XCTAssertTrue(s.clipboard.hasFiles, "a copy stays on the pasteboard")
        XCTAssertEqual(s.beeps.count, 0)
        // And again, into a third folder.
        XCTAssertTrue(perform(pasteItem, in: s.c))
        waitUntil { s.exists("c/x.txt") }
    }

    func testPastingIntoTheSameFolderMakesACopyName() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertTrue(perform(pasteItem, in: s.a))
        waitUntil { s.exists("a/x Kopie.txt") }
        waitUntil { s.a.list.selectedItems.map(\.name) == ["x Kopie.txt"] }
        perform(pasteItem, in: s.a)
        waitUntil { s.exists("a/x Kopie 2.txt") }
        idle(s)
        XCTAssertEqual(s.beeps.count, 0)
    }

    func testCutThenPasteMovesAndEmptiesThePasteboard() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        XCTAssertTrue(perform(cutItem, in: s.a))
        XCTAssertTrue(s.clipboard.isCut)
        XCTAssertEqual(s.a.list.cutKeys, ["x.txt"])
        XCTAssertTrue(s.exists("a/x.txt"), "cutting moves nothing")
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.exists("b/x.txt") && !s.exists("a/x.txt") }
        idle(s)
        XCTAssertFalse(s.clipboard.hasFiles, "taken when the job was prepared")
        XCTAssertEqual(s.a.list.cutKeys, [])
        XCTAssertEqual(s.b.list.statusBar.messageText, Strings.moved([s.url("b/x.txt")]))
        XCTAssertFalse(s.dialogs.shown.contains { $0.onWindow == false })
        // Nothing is left to paste.
        XCTAssertFalse(s.b.validateMenuItem(pasteItem))
        s.b.paste(nil)
        XCTAssertEqual(s.beeps.count, 1)
        XCTAssertEqual(s.names("b"), ["x.txt", "y.txt"])
    }

    func testMoveHereMovesCopiedItems() throws {
        let s = try setup()
        select(["x.txt", "z.txt"], in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertTrue(s.b.validateMenuItem(moveHereItem))
        XCTAssertTrue(perform(moveHereItem, in: s.b))
        waitUntil { s.exists("b/x.txt") && s.exists("b/z.txt") && !s.exists("a/x.txt") && !s.exists("a/z.txt") }
        idle(s)
        XCTAssertFalse(s.clipboard.hasFiles, "a move of copied items takes them off the pasteboard too")
        waitUntil { s.b.list.selectedItems.map(\.name) == ["x.txt", "z.txt"] }
    }

    func testFilesOfOtherProgramsPasteAlsoAsFileReferences() throws {
        let s = try setup()
        let board = s.services.pasteboard
        let reference = try XCTUnwrap((NSURL(fileURLWithPath: s.url("a/z.txt").path).fileReferenceURL() as NSURL?)?.absoluteString)
        board.clearContents()
        let plain = NSPasteboardItem()
        plain.setString(s.url("a/x.txt").absoluteString, forType: .fileURL)
        let referred = NSPasteboardItem()
        referred.setString(reference, forType: .fileURL)
        board.writeObjects([plain, referred])
        s.b.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertTrue(s.b.validateMenuItem(pasteItem))
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.exists("b/x.txt") && s.exists("b/z.txt") }
        idle(s)
        XCTAssertTrue(s.exists("a/x.txt") && s.exists("a/z.txt"), "no cut mark: copied")
        XCTAssertFalse(s.clipboard.isCut)
    }

    func testPlainTextSwitchesPastingOffInBothMenus() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertTrue(s.b.validateMenuItem(pasteItem))
        s.services.pasteboard.clearContents()
        s.services.pasteboard.setString("just text", forType: .string)
        for window in [s.a, s.b] {
            XCTAssertFalse(window.validateMenuItem(pasteItem))
            XCTAssertFalse(window.validateMenuItem(moveHereItem))
            let menu = ContextMenu.menu(for: [], in: window.model.folder, actions: window.list.contextActions)
            XCTAssertEqual(menu.items.first { $0.title == "Einfügen" }?.isEnabled, false)
        }
        s.b.paste(nil)
        s.b.moveItemsHere(nil)
        XCTAssertEqual(s.beeps.count, 2)
        XCTAssertEqual(s.names("b"), ["y.txt"])
        XCTAssertTrue(s.center.jobs.isEmpty)
    }

    func testCopyAndCutNeedASelectionAndBeepWithout() throws {
        let s = try setup()
        select([], in: s.a)
        let before = s.services.pasteboard.changeCount
        XCTAssertFalse(s.a.validateMenuItem(copyItem))
        XCTAssertFalse(s.a.validateMenuItem(cutItem))
        s.a.copy(nil)
        s.a.cut(nil)
        XCTAssertEqual(s.beeps.count, 2)
        XCTAssertEqual(s.services.pasteboard.changeCount, before, "the pasteboard is left alone")
    }

    func testCopyAndCutStayOnWhileAnotherFolderOpensAndActOnWhatIsOnScreen() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        s.a.go(to: s.url("a/sub"))
        XCTAssertNotEqual(s.a.model.requestedFolder.path, s.a.model.folder.path, "still opening")
        XCTAssertTrue(s.a.validateMenuItem(copyItem))
        XCTAssertTrue(s.a.validateMenuItem(cutItem))
        s.a.copy(nil)
        XCTAssertEqual(s.clipboard.read().map { $0.standardizedFileURL.path }, [s.url("a/x.txt").standardizedFileURL.path])
        s.a.waitForRows(of: s.url("a/sub"))
    }

    func testChangingCommandsAreOffWhileAnotherFolderOpensInBothMenus() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertTrue(s.b.validateMenuItem(pasteItem))
        s.b.go(to: s.url("c"))
        XCTAssertFalse(s.b.validateMenuItem(pasteItem))
        XCTAssertFalse(s.b.validateMenuItem(moveHereItem))
        let context = ContextMenu.menu(for: [], in: s.b.model.folder, actions: s.b.list.contextActions)
        XCTAssertEqual(context.items.first { $0.title == "Einfügen" }?.isEnabled, false)
        s.b.paste(nil)
        s.b.moveItemsHere(nil)
        XCTAssertEqual(s.beeps.count, 2)
        s.b.waitForRows(of: s.url("c"))
        XCTAssertEqual(s.names("c"), [])
        XCTAssertEqual(s.names("b"), ["y.txt"])
        XCTAssertTrue(s.b.validateMenuItem(pasteItem), "on again")
    }

    // MARK: - Text fields

    func testTextFieldsKeepCopyCutPasteAndMoveHereAndNothingReachesTheFiles() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(cutItem, in: s.a)
        let board = s.services.pasteboard
        let changes = board.changeCount
        func check(_ editor: NSTextView, _ what: String) {
            for item in [copyItem, cutItem, pasteItem] {
                XCTAssertTrue(target(of: item, in: s.a) === editor, "\(what): \(item.title) goes to the text")
                XCTAssertFalse(s.a.validateMenuItem(item), "\(what): the window refuses \(item.title)")
            }
            XCTAssertFalse(s.a.validateMenuItem(moveHereItem), what)
            XCTAssertFalse(perform(moveHereItem, in: s.a), what)
            s.a.moveItemsHere(nil)
            // The field itself decides about copy and cut: with a selection it does, without it refuses.
            editor.setSelectedRange(NSRange(location: 0, length: 1))
            XCTAssertTrue(editor.validateUserInterfaceItem(copyItem), what)
            XCTAssertTrue(editor.validateUserInterfaceItem(cutItem), what)
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            XCTAssertFalse(editor.validateUserInterfaceItem(copyItem), what)
            XCTAssertFalse(editor.validateUserInterfaceItem(cutItem), what)
            XCTAssertTrue(target(of: copyItem, in: s.a) === editor, "\(what): still the text, even if it refuses")
            XCTAssertTrue(target(of: pasteItem, in: s.a) === editor)
        }
        // The field of a rename.
        select(["z.txt"], in: s.a)
        s.a.renameSelection(nil)
        let session = try XCTUnwrap(s.a.renameSession)
        check(try XCTUnwrap(s.a.window?.firstResponder as? NSTextView), "rename field")
        session.commitAndDetach()
        waitUntil { s.a.renameSession == nil }
        // The path field.
        s.a.enterPath(nil)
        check(try XCTUnwrap(s.a.window?.firstResponder as? NSTextView), "path field")
        s.a.pathBar.cancelEditing()
        XCTAssertEqual(board.changeCount, changes, "the files' pasteboard was never touched")
        XCTAssertTrue(s.clipboard.isCut)
        XCTAssertTrue(s.exists("a/x.txt") && s.exists("a/z.txt"))
        XCTAssertTrue(s.center.jobs.isEmpty)
        XCTAssertEqual(s.beeps.count, 0)
        XCTAssertEqual(s.clipboard.contentReads, 0)
    }

    // MARK: - Moving once (Review Focus 4)

    private func startCutPaste(_ s: Setup, into window: BrowserWindowController, _ name: String = "x.txt") {
        select([name], in: s.a)
        perform(cutItem, in: s.a)
        XCTAssertTrue(perform(pasteItem, in: window))
    }

    func testSecondPasteOfCutItems() throws {
        // A name taken in the target keeps the first paste at its question.
        let s = try setup(inB: ["y.txt", "x.txt"])
        startCutPaste(s, into: s.b)
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertEqual(s.center.jobs.count, 1)
        // Every other way of a second press: same window, another window, the move command.
        s.b.paste(nil)
        s.b.moveItemsHere(nil)
        s.c.paste(nil)
        s.c.moveItemsHere(nil)
        XCTAssertEqual(s.beeps.count, 4)
        XCTAssertTrue(s.clipboard.isReserved)
        XCTAssertTrue(s.b.validateMenuItem(pasteItem), "the item follows the files on the pasteboard; a press beeps")
        XCTAssertEqual(s.center.jobs.count, 1, "no second job")
        XCTAssertEqual(s.dialogs.open.count, 1)
        XCTAssertTrue(s.clipboard.isCut)
        XCTAssertTrue(s.exists("a/x.txt"))

        // Cancel in the question: the items stay cut and pale, and can be pasted again.
        s.dialogs.open[0].press(.cancel)
        idle(s)
        XCTAssertTrue(s.clipboard.isCut)
        XCTAssertTrue(s.clipboard.hasFiles)
        XCTAssertEqual(s.a.list.cutKeys, ["x.txt"])
        XCTAssertFalse(s.clipboard.isReserved)
        XCTAssertTrue(s.exists("a/x.txt"))
        XCTAssertEqual(s.names("b"), ["x.txt", "y.txt"])
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.keepBoth)
        idle(s)
        XCTAssertFalse(s.exists("a/x.txt"))
        XCTAssertEqual(s.names("b"), ["x 2.txt", "x.txt", "y.txt"], "moved once")
        XCTAssertFalse(s.clipboard.hasFiles)
        let beeps = s.beeps.count
        s.c.paste(nil)
        s.b.moveItemsHere(nil)
        XCTAssertEqual(s.beeps.count, beeps + 2, "nothing left to move")
        XCTAssertEqual(s.names("b"), ["x 2.txt", "x.txt", "y.txt"])
        XCTAssertEqual(s.names("c"), [])
    }

    func testTwoPastesInTheSameTurnMoveOnce() throws {
        let s = try setup()
        startCutPaste(s, into: s.b)
        s.b.paste(nil)
        s.c.paste(nil)
        XCTAssertEqual(s.beeps.count, 2)
        idle(s)
        XCTAssertEqual(s.names("b"), ["x.txt", "y.txt"])
        XCTAssertEqual(s.names("c"), [])
        XCTAssertFalse(s.exists("a/x.txt"))
    }

    func testWhatTheUserCopiedMeanwhileIsNeverCleared() throws {
        let s = try setup(inB: ["y.txt", "x.txt"])
        startCutPaste(s, into: s.b)
        waitUntil { s.dialogs.open.count == 1 }
        // While the question is open the user copies another file.
        select(["z.txt"], in: s.a)
        XCTAssertTrue(perform(copyItem, in: s.a))
        XCTAssertFalse(s.clipboard.isReserved, "other contents are free")
        s.dialogs.open[0].press(.keepBoth)
        idle(s)
        XCTAssertFalse(s.exists("a/x.txt"), "the cut items were moved")
        XCTAssertTrue(s.clipboard.hasFiles, "the new copy is still there")
        XCTAssertEqual(s.clipboard.read().map(\.lastPathComponent), ["z.txt"])
        XCTAssertFalse(s.clipboard.isCut)
        XCTAssertTrue(perform(pasteItem, in: s.c))
        waitUntil { s.exists("c/z.txt") }
        XCTAssertTrue(s.exists("a/z.txt"))
    }

    func testARefusedMoveLeavesTheItemsCutAndEndsTheReservation() throws {
        let s = try setup()
        let inside = s.window(at: "a/sub")
        select(["sub"], in: s.a)
        perform(cutItem, in: s.a)
        inside.waitForRows(of: s.url("a/sub"))
        XCTAssertTrue(perform(pasteItem, in: inside), "a folder into itself")
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertEqual(s.dialogs.open[0].content.buttons.map(\.title), ["OK"])
        s.dialogs.open[0].press(.ok)
        idle(s)
        XCTAssertTrue(s.clipboard.isCut, "refused: still cut")
        XCTAssertFalse(s.clipboard.isReserved)
        XCTAssertEqual(s.a.list.cutKeys, ["sub"])
        XCTAssertTrue(perform(pasteItem, in: s.b), "and can go somewhere else")
        waitUntil { s.exists("b/sub") && !s.exists("a/sub") }
    }

    func testCuttingAndPastingIntoTheSameFolderDoesNothing() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(cutItem, in: s.a)
        XCTAssertTrue(perform(pasteItem, in: s.a))
        XCTAssertTrue(s.center.jobs.isEmpty)
        XCTAssertFalse(s.clipboard.isCut, "no longer cut")
        XCTAssertEqual(s.a.list.cutKeys, [])
        XCTAssertEqual(s.beeps.count, 0)
        XCTAssertNil(s.a.list.statusBar.messageText)
        XCTAssertTrue(s.dialogs.shown.isEmpty)
        XCTAssertEqual(s.names("a"), ["sub", "x.txt", "z.txt"])
    }

    func testMovingCopiedItemsIntoTheirOwnFolderKeepsThemOnThePasteboardAndBeeps() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertTrue(perform(moveHereItem, in: s.a))
        XCTAssertEqual(s.beeps.count, 1)
        XCTAssertTrue(s.center.jobs.isEmpty)
        XCTAssertTrue(s.clipboard.hasFiles, "the copy stays on the pasteboard")
        XCTAssertEqual(s.clipboard.read(), [s.url("a/x.txt")])
        XCTAssertEqual(s.names("a"), ["sub", "x.txt", "z.txt"])
    }

    // MARK: - After pasting

    func testTheFilterGoesAtThePrepareAndACancelBeforeLeavesIt() throws {
        let s = try setup(inB: ["y.txt", "x.txt"])
        s.b.model.filter = "x"
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertEqual(s.b.model.filter, "x", "not before the questions are answered")
        s.dialogs.open[0].press(.cancel)
        idle(s)
        XCTAssertEqual(s.b.model.filter, "x", "a cancel leaves it")
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.keepBoth)
        idle(s)
        XCTAssertEqual(s.b.model.filter, "")
        waitUntil { s.b.list.selectedItems.map(\.name) == ["x 2.txt"] }
    }

    func testAFilterOfAnotherWindowIsNotCleared() throws {
        let s = try setup()
        let other = s.window(at: "b")
        other.model.filter = "y"
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        perform(pasteItem, in: s.b)
        idle(s)
        XCTAssertEqual(other.model.filter, "y")
    }

    func testWhatTheUserSelectedMeanwhileIsNotReplaced() throws {
        let s = try setup(inB: ["y.txt", "x.txt"])
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        select(["y.txt"], in: s.b)
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.dialogs.open.count == 1 }
        select(["x.txt"], in: s.b)
        s.dialogs.open[0].press(.keepBoth)
        idle(s)
        waitUntil { s.exists("b/x 2.txt") }
        s.b.model.reload()
        waitUntil { s.b.model.rows.map(\.name).contains("x 2.txt") }
        XCTAssertEqual(s.b.list.selectedItems.map(\.name), ["x.txt"])
    }

    func testAWindowThatLeftTheFolderIsLeftAlone() throws {
        let s = try setup(inB: ["y.txt", "x.txt"])
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.dialogs.open.count == 1 }
        s.b.go(to: s.url("c"))
        s.b.waitForRows(of: s.url("c"))
        s.dialogs.open[0].press(.keepBoth)
        idle(s)
        XCTAssertEqual(s.b.list.selectedItems.map(\.name), [])
        XCTAssertFalse(s.b.model.hasSelectionWish)
    }

    func testAnItemThatStaysInvisibleLeavesNoWishBehind() throws {
        let s = try setup(files: [".hidden.txt", "x.txt"])
        XCTAssertFalse(s.b.model.showHidden)
        s.clipboard.copy([s.url("a/.hidden.txt")])
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.exists("b/.hidden.txt") }
        idle(s)
        s.b.model.reload()
        waitUntil { s.b.model.state == .loaded }
        XCTAssertFalse(s.b.model.hasSelectionWish)
        XCTAssertEqual(s.b.list.selectedItems.map(\.name), [])
        // Later, a visible file with such a name appearing changes nothing either.
        s.clipboard.copy([s.url("a/.hidden.txt"), s.url("a/x.txt")])
        XCTAssertTrue(perform(pasteItem, in: s.c))
        waitUntil { s.exists("c/x.txt") }
        waitUntil { s.c.list.selectedItems.map(\.name) == ["x.txt"] }
        XCTAssertFalse(s.c.model.hasSelectionWish)
    }

    func testUndoRightAfterPasteFindsThePasteJob() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertTrue(perform(pasteItem, in: s.b))
        XCTAssertEqual(s.center.undoAction, .copy(1), "the job exists in the turn of the key press")
        XCTAssertTrue(s.b.validateMenuItem(undoItem))
        XCTAssertTrue(perform(undoItem, in: s.b))
        waitUntil { s.services.isSettled }
        waitUntil { !s.exists("b/x.txt") }
        XCTAssertTrue(s.exists("a/x.txt"))
        XCTAssertEqual(s.beeps.count, 0)
        XCTAssertTrue(s.dialogs.shown.isEmpty)
    }

    // MARK: - Pale rows

    func testCutRowsAreBlassInEveryWindowUntilSomethingElseIsOnThePasteboard() throws {
        let s = try setup()
        let second = s.window(at: "a")
        func dimmed(_ window: BrowserWindowController, _ name: String) -> Bool? {
            guard let row = window.list.items.firstIndex(where: { $0.name == name }) else { return nil }
            return (window.list.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NameCellView)?.dimmed
        }
        select(["x.txt"], in: s.a)
        perform(cutItem, in: s.a)
        for window in [s.a, second] {
            XCTAssertEqual(window.list.cutKeys, ["x.txt"])
            XCTAssertEqual(dimmed(window, "x.txt"), true)
            XCTAssertEqual(dimmed(window, "z.txt"), false)
        }
        XCTAssertEqual(s.b.list.cutKeys, [])
        XCTAssertEqual(dimmed(s.b, "y.txt"), false)
        // Another folder: nothing there is pale; back again it is.
        s.a.go(to: s.url("a/sub"))
        s.a.waitForRows(of: s.url("a/sub"))
        XCTAssertEqual(s.a.list.cutKeys, [])
        s.a.goBack(nil)
        s.a.waitForRows(of: s.url("a"))
        XCTAssertEqual(s.a.list.cutKeys, ["x.txt"])
        XCTAssertEqual(dimmed(s.a, "x.txt"), true)

        // Someone else writes: no timer notices, a window coming to the front does.
        s.services.pasteboard.clearContents()
        s.services.pasteboard.setString("foreign", forType: .string)
        XCTAssertEqual(second.list.cutKeys, ["x.txt"])
        second.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        for window in [s.a, second] {
            XCTAssertEqual(window.list.cutKeys, [])
            XCTAssertEqual(dimmed(window, "x.txt"), false)
        }

        // Writing a path ends it at once, and so does copying.
        perform(cutItem, in: s.a)
        XCTAssertEqual(second.list.cutKeys, ["x.txt"])
        s.a.copyPath(nil)
        XCTAssertEqual(second.list.cutKeys, [])
        perform(cutItem, in: s.a)
        perform(copyItem, in: s.a)
        XCTAssertEqual(second.list.cutKeys, [])
    }

    func testRenamingACutItemKeepsItCutAndPastable() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(cutItem, in: s.a)
        var renamed = false
        Task {
            _ = await s.center.rename(s.url("a/x.txt"), to: "w.txt")
            renamed = true
        }
        waitUntil { renamed }
        XCTAssertEqual(s.a.list.cutKeys, ["w.txt"])
        XCTAssertTrue(s.clipboard.isCut)
        XCTAssertTrue(perform(pasteItem, in: s.b))
        waitUntil { s.exists("b/w.txt") && !s.exists("a/w.txt") }
    }

    func testOnlyAPasteReadsThePasteboardContents() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        for window in [s.a, s.b, s.c] {
            window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
            for item in [copyItem, cutItem, pasteItem, moveHereItem, undoItem] { _ = window.validateMenuItem(item) }
            _ = ContextMenu.menu(for: window.model.rows, in: window.model.folder, actions: window.list.contextActions)
            window.list.items.indices.forEach { _ = window.list.table.view(atColumn: 0, row: $0, makeIfNecessary: true) }
        }
        perform(copyItem, in: s.a)
        perform(cutItem, in: s.a)
        s.a.copyPath(nil)
        s.a.go(to: s.url("a/sub"))
        s.a.waitForRows(of: s.url("a/sub"))
        XCTAssertEqual(s.clipboard.contentReads, 0)
        select(["y.txt"], in: s.b)
        s.a.goBack(nil)
        s.a.waitForRows(of: s.url("a"))
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        perform(pasteItem, in: s.b)
        XCTAssertEqual(s.clipboard.contentReads, 1)
        idle(s)
        XCTAssertEqual(s.clipboard.contentReads, 1)
    }

    // MARK: - Context menu

    private func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }

    func testTheContextMenuHasTheClipboardCommandsInTheirPlace() throws {
        let s = try setup()
        let file = s.a.model.rows.filter { $0.name == "x.txt" }
        let menu = ContextMenu.menu(for: file, in: s.a.model.folder, actions: s.a.list.contextActions)
        XCTAssertEqual(
            titles(menu),
            ["Öffnen", "Öffnen mit", "Immer öffnen mit", "-", "Vorschau", "Umbenennen", "-", "Kopieren", "Ausschneiden", "Einfügen",
             "Pfad kopieren", "Als ZIP packen", "-", "In den Papierkorb", "-", "Neuer Ordner"])
        let folder = s.a.model.rows.filter { $0.name == "sub" }
        XCTAssertEqual(
            titles(ContextMenu.menu(for: folder, in: s.a.model.folder, actions: s.a.list.contextActions)),
            ["Öffnen", "In neuem Fenster öffnen", "-", "Vorschau", "Umbenennen", "-", "Kopieren", "Ausschneiden", "Einfügen",
             "Pfad kopieren", "Als ZIP packen", "-", "In den Papierkorb", "-", "Neuer Ordner"])
        let empty = ContextMenu.menu(for: [], in: s.a.model.folder, actions: s.a.list.contextActions)
        XCTAssertEqual(titles(empty), ["Einfügen", "Neuer Ordner", "Pfad kopieren"])
        XCTAssertEqual(menu.items.first { $0.title == "Einfügen" }?.isEnabled, false, "nothing to paste")
        XCTAssertEqual(menu.items.first { $0.title == "Kopieren" }?.isEnabled, true)
    }

    func testContextCopyAndCutActOnTheItemsTheMenuWasBuiltFor() throws {
        let s = try setup()
        let file = s.a.model.rows.filter { $0.name == "z.txt" }
        select(["x.txt"], in: s.a)
        let menu = ContextMenu.menu(for: file, in: s.a.model.folder, actions: s.a.list.contextActions)
        menu.fire(at: menu.items.firstIndex { $0.title == "Ausschneiden" }!)
        XCTAssertEqual(s.clipboard.cutKeys(below: s.a.model.folder), ["z.txt"])
        menu.fire(at: menu.items.firstIndex { $0.title == "Kopieren" }!)
        XCTAssertEqual(s.clipboard.cutKeys(below: s.a.model.folder), [])
        XCTAssertEqual(s.clipboard.read().map(\.lastPathComponent), ["z.txt"])
    }

    func testContextPasteGoesIntoTheFolderOnScreenAlsoWhenOpenedOnAFolder() throws {
        let s = try setup()
        select(["x.txt"], in: s.a)
        perform(copyItem, in: s.a)
        let folder = s.a.model.rows.filter { $0.name == "sub" }
        let menu = ContextMenu.menu(for: folder, in: s.a.model.folder, actions: s.a.list.contextActions)
        let paste = try XCTUnwrap(menu.items.first { $0.title == "Einfügen" })
        XCTAssertTrue(paste.isEnabled)
        menu.fire(at: menu.items.firstIndex(of: paste)!)
        waitUntil { s.exists("a/x Kopie.txt") }
        idle(s)
        XCTAssertEqual(s.names("a/sub"), [], "not into the folder the menu was opened on")
        // The empty area pastes there too.
        let empty = ContextMenu.menu(for: [], in: s.b.model.folder, actions: s.b.list.contextActions)
        empty.fire(at: 0)
        waitUntil { s.exists("b/x.txt") }
    }
}
