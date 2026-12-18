import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The Finder's sounds for deleting: once per job, at its end, for what our own Trash call or the deletion for
/// good did. Counted at the one place for sounds (`ExpectedEffects`); the real sound never plays.
@MainActor
final class SoundEffectTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let folder: URL
        let effects: ExpectedEffects

        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
        var dialogs: RecordingPresenter { services.recorded }
        var message: String? { window.list.statusBar.messageText }
    }

    /// A volume without Trash.
    private struct NoTrash: Trasher {
        func trash(_ url: URL) throws -> URL { throw FileFailure(url: url, reason: .noTrash) }
    }

    /// A window on folder "a" with `files`, and `closed` folders the user may not change (mode 0555), which only the
    /// (fake) Finder can trash. Opened again when the test ends.
    private func setup(
        files: [String] = [], closed: [String] = [], noTrash: Bool = false, finder: FakeFinder? = nil
    ) throws -> Setup {
        let effects = ExpectedEffects(self)
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        for name in files { try scratch.file("a/" + name, size: 3) }
        for name in closed {
            let item = try scratch.file("a/\(name)/Contents", size: 3).deletingLastPathComponent()
            XCTAssertEqual(chmod(item.path, 0o555), 0)
            addTeardownBlock { chmod(item.path, 0o755) }
        }
        var services = try testServices(scratch, finder: finder ?? FakeFinder())
        if noTrash {
            let replaced = Services.make(
                supportDirectory: scratch.url.appendingPathComponent("support"), trasher: NoTrash(), finder: nil, pasteboard: scratch.pasteboard())
            services.operations = replaced.operations
        }
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        return Setup(scratch: scratch, services: services, manager: manager, window: window, folder: folder, effects: effects)
    }

    /// Selects `names`, trashes them and waits until the job has ended with its message.
    private func trash(_ names: [String], _ s: Setup) {
        s.window.list.showSelection(Set(names))
        s.window.moveToTrash(nil)
    }

    private func finish(_ s: Setup) {
        waitUntil { s.services.isSettled && s.message != nil }
        drainMainQueue()
    }

    private func lock(_ path: URL) {
        XCTAssertEqual(lchflags(path.path, UInt32(UF_IMMUTABLE)), 0)
        addTeardownBlock { lchflags(path.path, 0) }
    }

    // MARK: Move to the Trash

    func testOneItemTrashedPlaysTheTrashSoundOnce() throws {
        let s = try setup(files: ["a.txt"])
        trash(["a.txt"], s)
        finish(s)
        XCTAssertFalse(s.exists("a.txt"))
        XCTAssertEqual(s.effects.played, [.movedToTrash])
    }

    func testManyItemsTrashedPlayItOnceAtTheEndNotPerItem() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        trash(["a.txt", "b.txt", "c.txt"], s)
        XCTAssertTrue(s.effects.played.isEmpty, "nothing at the key press")
        finish(s)
        XCTAssertEqual(s.effects.played, [.movedToTrash])
    }

    func testAllRefusedPlaysNothing() throws {
        let s = try setup(files: ["a.txt"])
        lock(s.url("a.txt"))
        trash(["a.txt"], s)
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.skip)
        finish(s)
        XCTAssertTrue(s.exists("a.txt"))
        XCTAssertTrue(s.effects.played.isEmpty)
    }

    func testCancelledBeforeTheFirstItemPlaysNothing() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        lock(s.url("a.txt"))
        trash(["a.txt", "b.txt"], s)
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.cancel)
        // A job that did nothing says nothing.
        waitUntil { s.services.isSettled }
        drainMainQueue()
        XCTAssertTrue(s.exists("a.txt") && s.exists("b.txt"))
        XCTAssertTrue(s.effects.played.isEmpty)
    }

    func testCancelledAfterSomeWereTrashedPlaysOnce() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        lock(s.url("b.txt"))
        trash(["a.txt", "b.txt"], s)
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertFalse(s.exists("a.txt"), "the first went already")
        s.dialogs.open[0].press(.cancel)
        finish(s)
        XCTAssertTrue(s.exists("b.txt"))
        XCTAssertEqual(s.effects.played, [.movedToTrash])
    }

    func testAnItemGoneBeforeTheTrashPlaysNothing() throws {
        let s = try setup(files: ["a.txt"])
        s.window.list.showSelection(["a.txt"])
        try FileManager.default.removeItem(at: s.url("a.txt"))
        s.window.moveToTrash(nil)
        finish(s)
        XCTAssertTrue(s.effects.played.isEmpty, "nothing was trashed")
    }

    // MARK: The Finder's part

    func testWhatOnlyTheFinderTrashedPlaysNothing() throws {
        let scratch = try Scratch()
        let finder = FakeFinder(reply: .done, into: try scratch.folder("finder-trash"))
        let s = try setup(closed: ["Root.app", "Zwei.app"], finder: finder)
        trash(["Root.app", "Zwei.app"], s)
        finish(s)
        XCTAssertEqual(finder.requests.count, 1, "the Finder did it")
        XCTAssertFalse(s.exists("Root.app") || s.exists("Zwei.app"))
        XCTAssertTrue(s.effects.played.isEmpty, "the Finder plays its own")
    }

    func testOurOwnAndTheFindersInOneJobPlayOnce() throws {
        let scratch = try Scratch()
        let finder = FakeFinder(reply: .done, into: try scratch.folder("finder-trash"))
        let s = try setup(files: ["mein.txt"], closed: ["Root.app"], finder: finder)
        trash(["mein.txt", "Root.app"], s)
        finish(s)
        XCTAssertEqual(finder.requests.count, 1)
        XCTAssertFalse(s.exists("mein.txt") || s.exists("Root.app"))
        XCTAssertEqual(s.effects.played, [.movedToTrash])
    }

    // MARK: The Trash in the Dock

    func testTheTrashInTheDockPlaysNothingItPlaysItsOwn() throws {
        let s = try setup(files: ["a.txt", "b.txt"])
        let list = s.window.list
        let drag = NSObject()
        list.beginDragOut(rows: IndexSet([0]), session: drag)
        list.endDragOut(session: drag, operation: .delete)
        waitUntil { s.services.isSettled && !s.exists("a.txt") && s.message != nil }
        drainMainQueue()
        XCTAssertTrue(s.exists("b.txt"))
        XCTAssertTrue(s.effects.played.isEmpty)
    }

    // MARK: Delete for good

    func testDeletingOneItemForGoodPlaysTheDeleteSoundOnce() throws {
        let s = try setup(files: ["a.txt"], noTrash: true)
        trash(["a.txt"], s)
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.delete)
        finish(s)
        XCTAssertFalse(s.exists("a.txt"))
        XCTAssertEqual(s.effects.played, [.deleted])
    }

    func testDeletingManyForGoodPlaysItOnce() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"], noTrash: true)
        trash(["a.txt", "b.txt", "c.txt"], s)
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.delete)
        finish(s)
        XCTAssertFalse(s.exists("a.txt") || s.exists("b.txt") || s.exists("c.txt"))
        XCTAssertEqual(s.effects.played, [.deleted])
    }

    func testRefusingTheDeletionPlaysNothing() throws {
        let s = try setup(files: ["a.txt"], noTrash: true)
        trash(["a.txt"], s)
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.cancel)
        finish(s)
        XCTAssertTrue(s.exists("a.txt"))
        XCTAssertTrue(s.effects.played.isEmpty)
    }

    // MARK: What stays silent

    func testUndoOfATrashPlaysNothing() throws {
        let s = try setup(files: ["a.txt"])
        trash(["a.txt"], s)
        finish(s)
        XCTAssertEqual(s.effects.played, [.movedToTrash])
        s.window.undoOperation(nil)
        waitUntil { s.services.isSettled && s.exists("a.txt") }
        drainMainQueue()
        XCTAssertEqual(s.effects.played, [.movedToTrash], "no second sound")
    }

    func testUndoOfANewFolderThatTrashesItPlaysNothing() throws {
        let s = try setup(files: ["x.txt"])
        s.window.newFolder(nil)
        waitUntil { s.window.renameSession != nil }
        let session = try XCTUnwrap(s.window.renameSession)
        let editor = try XCTUnwrap(session.field.currentEditor() as? NSTextView)
        _ = session.control(session.field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(s.exists("Neuer Ordner"))
        s.window.undoOperation(nil)
        waitUntil { s.services.isSettled && !s.exists("Neuer Ordner") }
        drainMainQueue()
        XCTAssertTrue(s.effects.played.isEmpty)
    }

    func testACopyThatReplacesAndPutsTheOldOneIntoTheTrashPlaysNothing() throws {
        let s = try setup(files: ["x.txt"])
        let other = try s.scratch.file("b/x.txt", size: 5)
        s.window.transfer([other], kind: .copy, into: s.folder)
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.replace)
        waitUntil { s.services.isSettled && s.message != nil }
        drainMainQueue()
        let trash = s.scratch.url.appendingPathComponent("trash")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trash.path), ["x.txt"], "the old one went to the Trash")
        XCTAssertTrue(s.effects.played.isEmpty)
    }

    // MARK: The decision and the guard

    func testWhatAJobSoundsLikeFollowsItsOutcome() {
        let one = [URL(fileURLWithPath: "/demo/a")]
        var outcome = OperationOutcome()
        XCTAssertEqual(Sound.effects(afterTrashJob: outcome), [])
        outcome.vanished = one
        outcome.skipped = one
        outcome.finder = FinderHandOver(reply: .done, trashed: one)
        XCTAssertEqual(Sound.effects(afterTrashJob: outcome), [], "gone, skipped or the Finder's: silence")
        outcome.trashed = one + one
        XCTAssertEqual(Sound.effects(afterTrashJob: outcome), [.movedToTrash])
        outcome.deletedForGood = one + one
        XCTAssertEqual(Sound.effects(afterTrashJob: outcome), [.movedToTrash, .deleted], "one of each kind")
    }

    func testTheGuardNamesAnEffectNoTestExpected() {
        XCTAssertEqual(SoundGuard.issues(beeps: 0, effects: 0), [])
        XCTAssertEqual(SoundGuard.issues(beeps: 2, effects: 0), ["the alert sound was asked for 2 times"])
        XCTAssertEqual(
            SoundGuard.issues(beeps: 0, effects: 1), ["a delete sound was asked for 1 times without the test expecting it"])
    }

    func testAnEffectAskedForInAnExpectationNeverReachesTheRealSound() {
        let before = Sound.reachedEffectsUnderTests
        let expected = ExpectedEffects(self)
        Sound.effect(.deleted)
        Sound.effect(.movedToTrash)
        XCTAssertEqual(expected.played, [.deleted, .movedToTrash])
        XCTAssertEqual(Sound.reachedEffectsUnderTests, before, "counted here, not at the real one")
    }
}
