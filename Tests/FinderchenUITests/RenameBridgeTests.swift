import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The bridge between the answer of a rename and the list showing it: actions on the renamed row go by its new
/// name, and only until then.
@MainActor
final class RenameBridgeTests: XCTestCase {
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

    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let folder: URL

        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
        var shown: [String] { window.model.rows.map(\.name) }
        func row(_ name: String) -> FileItem? { window.model.rows.first { $0.name == name } }
        var trashed: [String] {
            let trash = scratch.url.appendingPathComponent("trash")
            return ((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []).sorted()
        }
    }

    private func setup(files: [String]) throws -> Setup {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        for name in files { try scratch.file("a/" + name, size: 3) }
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return Setup(scratch: scratch, services: services, manager: manager, window: window, folder: folder)
    }

    private func editor(_ session: RenameSession) -> NSTextView {
        (session.field.currentEditor() as? NSTextView) ?? NSTextView()
    }

    /// Opens the field on `name` the way ⇧⌘R does, types `newName` and presses Return.
    @discardableResult
    private func rename(_ name: String, to newName: String, in s: Setup) throws -> RenameSession {
        s.window.list.showSelection([name])
        s.window.renameSelection(nil)
        let session = try XCTUnwrap(s.window.renameSession)
        let editor = editor(session)
        editor.selectAll(nil)
        editor.insertText(newName, replacementRange: editor.selectedRange)
        _ = session.control(session.field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        return session
    }

    private func renameOutside(_ name: String, to newName: String, in s: Setup) {
        XCTAssertEqual(Darwin.rename(s.url(name).path, s.url(newName).path), 0)
    }

    /// a.txt renamed to b.txt in the field and the list showed it, ⌘Z took it back, then another program renamed
    /// c.txt to b.txt. The list shows a.txt and b.txt.
    private func renamedUndoneAndNameTakenAgain() throws -> Setup {
        let s = try setup(files: ["a.txt", "c.txt"])
        try rename("a.txt", to: "b.txt", in: s)
        waitUntil { s.window.renameSession == nil && s.shown == ["b.txt", "c.txt"] }
        s.window.undoOperation(nil)
        waitUntil { s.services.isSettled && s.shown == ["a.txt", "c.txt"] }
        renameOutside("c.txt", to: "b.txt", in: s)
        waitUntil { s.shown == ["a.txt", "b.txt"] }
        return s
    }

    func testTrashAfterAnUndoneRenameTrashesTheSelectedItem() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try renamedUndoneAndNameTakenAgain()
        s.window.list.showSelection(["a.txt"])
        s.window.moveToTrash(nil)
        waitUntil { s.services.isSettled && !s.exists("a.txt") }
        XCTAssertEqual(s.trashed, ["a.txt"])
        XCTAssertTrue(s.exists("b.txt"), "the other item stays")
    }

    func testCopyAndCutAfterAnUndoneRenameTakeTheSelectedItem() throws {
        let s = try renamedUndoneAndNameTakenAgain()
        s.window.list.showSelection(["a.txt"])
        s.window.copy(nil)
        XCTAssertEqual(s.services.clipboard.read(), [s.url("a.txt")])
        s.window.cut(nil)
        XCTAssertEqual(s.services.clipboard.read(), [s.url("a.txt")])
        XCTAssertTrue(s.services.clipboard.isCut(s.url("a.txt")))
        XCTAssertFalse(s.services.clipboard.isCut(s.url("b.txt")))
    }

    func testADragAfterAnUndoneRenameCarriesTheSelectedItem() throws {
        let s = try renamedUndoneAndNameTakenAgain()
        let a = try XCTUnwrap(s.row("a.txt"))
        XCTAssertEqual(s.window.dragURL(of: a, in: s.folder)?.lastPathComponent, "a.txt")
    }

    func testARenameTakenBackFromOutsideNoLongerRedirectsTheRow() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup(files: ["a.txt", "c.txt"])
        try rename("a.txt", to: "b.txt", in: s)
        waitUntil { s.window.renameSession == nil && s.shown == ["b.txt", "c.txt"] }
        // Another program names it back and gives the new name to another file.
        renameOutside("b.txt", to: "a.txt", in: s)
        renameOutside("c.txt", to: "b.txt", in: s)
        waitUntil { s.shown == ["a.txt", "b.txt"] }
        let a = try XCTUnwrap(s.row("a.txt"))
        XCTAssertEqual(s.window.dragURL(of: a, in: s.folder)?.lastPathComponent, "a.txt")
        s.window.list.showSelection(["a.txt"])
        s.window.moveToTrash(nil)
        waitUntil { s.services.isSettled && !s.exists("a.txt") }
        XCTAssertEqual(s.trashed, ["a.txt"])
        XCTAssertTrue(s.exists("b.txt"))
    }

    /// Until the list shows the new name, the row the caller holds goes by it.
    func testAnActionRightAfterTheAnswerGoesByTheNewName() throws {
        let s = try setup(files: ["a.txt", "c.txt"])
        let old = try XCTUnwrap(s.row("a.txt"))
        let session = try rename("a.txt", to: "b.txt", in: s)
        var dragged: URL?
        session.whenAnswered { _ in
            // The same turn as the answer: no load can have shown the new name yet.
            dragged = s.window.dragURL(of: old, in: s.folder)
            s.window.copyToClipboard([old], in: s.folder, cut: false)
        }
        waitUntil { dragged != nil }
        XCTAssertEqual(dragged?.lastPathComponent, "b.txt")
        XCTAssertEqual(s.services.clipboard.read(), [s.url("b.txt")])
    }

    /// An item whose file identity is not known (0) goes by folder and name.
    func testAnActionRightAfterTheAnswerGoesByTheNewNameWithoutAFileIdentity() throws {
        let s = try setup(files: ["a.txt", "c.txt"])
        var old = try XCTUnwrap(s.row("a.txt"))
        old.fileID = 0
        s.window.list.showSelection(["a.txt"])
        s.window.beginRename(of: old, chain: nil)
        let session = try XCTUnwrap(s.window.renameSession)
        let editor = editor(session)
        editor.selectAll(nil)
        editor.insertText("b.txt", replacementRange: editor.selectedRange)
        _ = session.control(session.field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        var dragged: URL?
        var other: URL?
        session.whenAnswered { _ in
            dragged = s.window.dragURL(of: old, in: s.folder)
            var c = old
            c.name = "c.txt"
            c.displayName = "c.txt"
            other = s.window.dragURL(of: c, in: s.folder)
            s.window.copyToClipboard([old], in: s.folder, cut: false)
        }
        waitUntil { dragged != nil }
        XCTAssertEqual(dragged?.lastPathComponent, "b.txt")
        XCTAssertEqual(other?.lastPathComponent, "c.txt", "another name of the folder is another item")
        XCTAssertEqual(s.services.clipboard.read(), [s.url("b.txt")])
    }

    /// Two hard links of one file in one folder: a rename of one says nothing about the other.
    func testAWaitingRenameOfOneHardLinkLeavesTheOtherAlone() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup(files: ["a.txt"])
        XCTAssertEqual(Darwin.link(s.url("a.txt").path, s.url("b.txt").path), 0)
        waitUntil { s.shown == ["a.txt", "b.txt"] }
        XCTAssertEqual(s.row("a.txt")?.fileID, s.row("b.txt")?.fileID)
        let hold = HoldFirst()
        s.services.operations.hooks.beforeRun = { _ in hold.wait() }
        addTeardownBlock { hold.release() }
        let session = try rename("a.txt", to: "c.txt", in: s)
        XCTAssertEqual(session.phase, .waiting)
        let b = try XCTUnwrap(s.row("b.txt"))
        XCTAssertEqual(s.window.dragURL(of: b, in: s.folder)?.lastPathComponent, "b.txt")
        // The field holds the focus while it waits: the context menu acts.
        s.window.trashFromMenu([b], in: s.folder)
        waitUntil { !s.exists("b.txt") }
        hold.release()
        waitUntil { s.services.isSettled && s.exists("c.txt") }
        XCTAssertEqual(s.trashed, ["b.txt"])
        XCTAssertTrue(s.exists("c.txt"), "the renamed link stays")
    }

    /// The same for a rename that was answered and that the list does not show yet.
    func testAnAnsweredRenameOfOneHardLinkLeavesTheOtherAlone() throws {
        let s = try setup(files: ["a.txt"])
        XCTAssertEqual(Darwin.link(s.url("a.txt").path, s.url("b.txt").path), 0)
        waitUntil { s.shown == ["a.txt", "b.txt"] }
        let b = try XCTUnwrap(s.row("b.txt"))
        let session = try rename("a.txt", to: "c.txt", in: s)
        var dragged: URL?
        session.whenAnswered { _ in dragged = s.window.dragURL(of: b, in: s.folder) }
        waitUntil { dragged != nil }
        XCTAssertEqual(dragged?.lastPathComponent, "b.txt")
    }
}
