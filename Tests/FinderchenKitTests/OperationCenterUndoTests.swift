import Darwin
import XCTest

@testable import FinderchenKit

/// The order of the undo history and of the undos themselves.
@MainActor
final class OperationCenterUndoTests: XCTestCase {
    private func names(_ f: CenterFixture, _ folder: String = "") -> [String] {
        f.files.storedNames(folder).filter { $0 != "Trash" }.sorted()
    }

    /// Case A: two ⌘Z at once take back the trash first, then the rename.
    func testUndosRunOneAfterTheOtherInTheOrderOfTheCalls() async throws {
        let f = try CenterFixture()
        try f.files.write("r", "r")
        _ = await f.center.rename(f.url("r"), to: "s")
        _ = await f.center.trash([f.url("s")], decider: ScriptedDecider())
        // `Task.immediate` makes each call take its entry right here, in this order.
        let first = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        let second = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(f.center.jobs.map(\.action), [.trash(1), .rename])
        let outcomes = await within("both undone") { [await first.value, await second.value] }
        XCTAssertEqual(outcomes?.map { $0?.failure }, [nil, nil])
        XCTAssertEqual(names(f), ["r"])
        XCTAssertEqual(f.files.storedNames("Trash"), [])
        XCTAssertNil(f.center.undoAction)
    }

    /// Case B: a trash that waited for an answer while its folder was renamed lies below the rename.
    func testAnEntryLiesWhereTheUserActedNotWhereItsJobEnded() async throws {
        let f = try CenterFixture()
        try f.files.write("x", "P/x")
        try f.files.write("y", "y")
        XCTAssertEqual(lchflags(f.url("y").path, UInt32(UF_IMMUTABLE)), 0)
        let decider = BlockingDecider(self, failure: .skip)
        let trash = Task { await f.center.trash([f.url("P/x"), f.url("y")], decider: decider) }
        await fulfillment(of: [decider.asked], timeout: 30)
        _ = await f.center.rename(f.url("P"), to: "Q")
        decider.release()
        _ = await within("trash ended") { await trash.value }
        XCTAssertEqual(f.center.undoAction, .rename)
        let renameBack = await within("rename undone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(renameBack ?? nil).failure)
        XCTAssertEqual(f.center.undoAction, .trash(1))
        let trashBack = await within("trash undone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(trashBack ?? nil).failure)
        XCTAssertEqual(f.files.text("P/x"), "x")
        XCTAssertNil(f.center.undoAction)
    }

    func testUndosWaitingBehindAFailedOneTouchNothing() async throws {
        let f = try CenterFixture()
        for name in ["a", "b", "c"] { try f.files.write(name, name) }
        for name in ["a", "b", "c"] { _ = await f.center.rename(f.url(name), to: name + "2") }
        try f.files.write("in the way", "c")
        let calls = (0..<3).map { _ in Task.immediate { await f.center.undo(decider: ScriptedDecider()) } }
        XCTAssertEqual(f.center.jobs.map(\.id), [4, 5, 6], "called in this order")
        var outcomes: [OperationOutcome?] = []
        for call in calls { outcomes.append(await within("undo ended") { await call.value } ?? nil) }
        XCTAssertEqual(outcomes.map { $0?.failure?.reason }, [.taken, nil, nil])
        XCTAssertEqual(outcomes.map { $0?.isCancelled }, [false, true, true])
        XCTAssertEqual(names(f), ["a2", "b2", "c", "c2"], "the waiting undos touched nothing")

        try FileManager.default.removeItem(at: f.url("c"))
        for expected in [["a2", "b2", "c"], ["a2", "b", "c"], ["a", "b", "c"]] {
            let outcome = await within("undone") { await f.center.undo(decider: ScriptedDecider()) }
            XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure)
            XCTAssertEqual(names(f), expected, "entries kept their order")
        }
        XCTAssertNil(f.center.undoAction)
    }

    /// Ruling R44 (a): an undo that copies a folder back gives it a new identity; the older entries whose items go
    /// back into it, or into a folder inside it, are bound to the new one.
    func testAFolderCopiedBackByUndoTakesTheOlderEntriesAlong() async throws {
        let f = try CenterFixture(isSameVolume: { _, _ in false })
        try f.files.write("a", "src/Tree/a.txt")
        try f.files.write("b", "src/Tree/Sub/b.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        for (source, folder) in [("src/Tree/a.txt", "dst"), ("src/Tree/Sub/b.txt", "dst"), ("src/Tree", "dst2")] {
            let request = TransferRequest(kind: .move, sources: [f.url(source)], folder: f.url(folder))
            let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
            XCTAssertNil(moved.failure, source)
        }
        for expected in ["Tree", "b.txt", "a.txt"] {
            let outcome = await within("undone") { await f.center.undo(decider: ScriptedDecider()) }
            XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure, expected)
        }
        XCTAssertEqual(f.files.text("src/Tree/a.txt"), "a")
        XCTAssertEqual(f.files.text("src/Tree/Sub/b.txt"), "b")
        XCTAssertNil(f.center.undoAction)
    }

    /// Entry 1 moves a.txt out of src/Tree. The user renames that Tree away and makes a new one, which entry 2 moves
    /// to another volume. Its undo copies the new Tree back; the undo of entry 1 must not put a.txt into it (R42):
    /// only steps bound to the old identity of a folder that came back are rebound (R44).
    func testAnOlderEntryIsNotReboundToAReplacedFolderOfTheSameName() async throws {
        let f = try CenterFixture(isSameVolume: { _, _ in false })
        try f.files.write("a", "src/Tree/a.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        var request = TransferRequest(kind: .move, sources: [f.url("src/Tree/a.txt")], folder: f.url("dst"))
        var moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
        XCTAssertNil(moved.failure)
        XCTAssertEqual(rename(f.url("src/Tree").path, f.url("src/TreeOld").path), 0)
        try f.files.write("n", "src/Tree/new.txt")
        request = TransferRequest(kind: .move, sources: [f.url("src/Tree")], folder: f.url("dst2"))
        moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
        XCTAssertNil(moved.failure)
        let second = await within("undo 2") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(second ?? nil).failure)
        XCTAssertEqual(f.files.text("src/Tree/new.txt"), "n", "the new Tree is back")
        let first = await within("undo 1") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(try XCTUnwrap(first ?? nil).failure?.reason, .originChanged, "R42: refused")
        XCTAssertFalse(f.files.exists("src/Tree/a.txt"), "not put into another folder of the same name")
        XCTAssertEqual(f.files.text("dst/a.txt"), "a")
    }

    /// ⌘Z twice in a row: the second undo takes entry 1 at the call, while the first still copies Tree back. The
    /// rebind after the copy back reaches the entry the waiting undo holds, so both go through.
    func testASecondQuickUndoGetsTheRebindOfTheFirst() async throws {
        let f = try CenterFixture(isSameVolume: { _, _ in false })
        try f.files.write("a", "src/Tree/a.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        for (source, folder) in [("src/Tree/a.txt", "dst"), ("src/Tree", "dst2")] {
            let request = TransferRequest(kind: .move, sources: [f.url(source)], folder: f.url(folder))
            let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
            XCTAssertNil(moved.failure, source)
        }
        let hold = Hold(expectation(description: "first undo runs"))
        f.center.hooks.beforeRun = { _ in hold.wait() }
        let second = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        await fulfillment(of: [hold.reached], timeout: 30)
        f.center.hooks.beforeRun = nil
        let first = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(f.center.undoAction, "the second undo holds entry 1 already")
        hold.release()
        let outcomes = await within("both undone") { [await second.value, await first.value] }
        XCTAssertEqual(outcomes?.map { $0?.failure?.reason }, [nil, nil], "both undos go through")
        XCTAssertEqual(f.files.text("src/Tree/a.txt"), "a")
    }

    /// Copied back, the folder's new identity cannot be read: the older step bound to its old identity is unbound
    /// (by path, R44), not left to be refused later with "nicht mehr der Ordner" once the identity reads again.
    func testAFolderPutBackWhoseIdentityCannotBeReadUnbindsTheOlderSteps() async throws {
        let blind = Flag()
        let f = try CenterFixture(isSameVolume: { _, _ in false }, folderIdentity: { path in
            blind.isSet && path.hasSuffix("/src/Tree") ? nil : FolderIdentity.read(folder: path)
        })
        try f.files.write("a", "src/Tree/a.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        for (source, folder) in [("src/Tree/a.txt", "dst"), ("src/Tree", "dst2")] {
            let request = TransferRequest(kind: .move, sources: [f.url(source)], folder: f.url(folder))
            let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
            XCTAssertNil(moved.failure, source)
        }
        blind.isSet = true
        let second = await within("undo 2") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(second ?? nil).failure)
        blind.isSet = false
        let first = await within("undo 1") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(first ?? nil).failure, "the same folder: not refused")
        XCTAssertEqual(f.files.text("src/Tree/a.txt"), "a")
    }

    /// Entry 1 moves b.txt out of src/Tree/Sub, entry 2 moves src/Tree to another volume. There the user renames
    /// Sub to SubOld and makes a new Sub. ⌘Z, ⌘Z: b.txt goes only into the folder it came from (by its line, now
    /// SubOld), never into the new Sub that took the name (R42). Its undo goes to src/Tree/Sub, so it is refused.
    func testTheLineOfASubfolderIsFollowedThroughTheOtherVolume() async throws {
        let f = try CenterFixture(isSameVolume: { _, _ in false })
        try f.files.write("a", "src/Tree/a.txt")
        try f.files.write("b", "src/Tree/Sub/b.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        for (source, folder) in [("src/Tree/Sub/b.txt", "dst"), ("src/Tree", "dst2")] {
            let request = TransferRequest(kind: .move, sources: [f.url(source)], folder: f.url(folder))
            let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
            XCTAssertNil(moved.failure, source)
        }
        XCTAssertEqual(rename(f.url("dst2/Tree/Sub").path, f.url("dst2/Tree/SubOld").path), 0)
        try f.files.write("n", "dst2/Tree/Sub/new.txt")
        let second = await within("undo 2") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(second ?? nil).failure)
        XCTAssertEqual(f.files.text("src/Tree/Sub/new.txt"), "n", "the new Sub is back")
        XCTAssertTrue(f.files.exists("src/Tree/SubOld"))
        let first = await within("undo 1") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(try XCTUnwrap(first ?? nil).failure?.reason, .originChanged, "R42: refused")
        XCTAssertFalse(f.files.exists("src/Tree/Sub/b.txt"), "not put into the folder that took the name")
        XCTAssertEqual(f.files.text("dst/b.txt"), "b")
    }

    /// On the other volume Sub is replaced: the old one goes, a new one takes its name. The folder b.txt came from
    /// did not come back, so its step stays bound to it and is refused, with a true text: the Sub at its place now
    /// is not the folder it came from.
    func testAStepWhoseFolderDidNotComeBackIsRefused() async throws {
        let f = try CenterFixture(isSameVolume: { _, _ in false })
        try f.files.write("b", "src/Tree/Sub/b.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        for (source, folder) in [("src/Tree/Sub/b.txt", "dst"), ("src/Tree", "dst2")] {
            let request = TransferRequest(kind: .move, sources: [f.url(source)], folder: f.url(folder))
            let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
            XCTAssertNil(moved.failure, source)
        }
        XCTAssertEqual(rename(f.url("dst2/Tree/Sub").path, f.url("dst2/Tree/SubOld").path), 0)
        try f.files.write("n", "dst2/Tree/Sub/new.txt")
        XCTAssertEqual(rmdir(f.url("dst2/Tree/SubOld").path), 0)
        let second = await within("undo 2") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(second ?? nil).failure)
        let first = await within("undo 1") { await f.center.undo(decider: ScriptedDecider()) }
        let failure = try XCTUnwrap(first ?? nil).failure
        XCTAssertEqual(failure?.reason, .originChanged, "R42: refused")
        XCTAssertEqual(failure?.url.lastPathComponent, "Sub")
        XCTAssertFalse(f.files.exists("src/Tree/Sub/b.txt"), "not put into the replacement")
        XCTAssertEqual(f.files.text("dst/b.txt"), "b")
    }

    /// The same, but the new Sub is gone again on the other volume before the copy back, and SubOld is named Sub
    /// again: the folder b.txt came from is back at its place, so b.txt goes back.
    func testASubfolderRenamedAndBackOnTheOtherVolumeStillTakesItsSteps() async throws {
        let f = try CenterFixture(isSameVolume: { _, _ in false })
        try f.files.write("b", "src/Tree/Sub/b.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        for (source, folder) in [("src/Tree/Sub/b.txt", "dst"), ("src/Tree", "dst2")] {
            let request = TransferRequest(kind: .move, sources: [f.url(source)], folder: f.url(folder))
            let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
            XCTAssertNil(moved.failure, source)
        }
        XCTAssertEqual(rename(f.url("dst2/Tree/Sub").path, f.url("dst2/Tree/Other").path), 0)
        try f.files.temp.folder("dst2/Tree/Sub")
        XCTAssertEqual(rmdir(f.url("dst2/Tree/Sub").path), 0)
        XCTAssertEqual(rename(f.url("dst2/Tree/Other").path, f.url("dst2/Tree/Sub").path), 0)
        for name in ["undo 2", "undo 1"] {
            let outcome = await within(name) { await f.center.undo(decider: ScriptedDecider()) }
            XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure, name)
        }
        XCTAssertEqual(f.files.text("src/Tree/Sub/b.txt"), "b")
    }

    /// A folder's identity cannot be read while the move to another volume records it (re-review 2, Minor 1): the
    /// older steps bound to it cannot be followed by identity, so after the copy back they go by path (R44) and
    /// are not refused with an untrue "nicht mehr der Ordner".
    func testAFolderWhoseIdentityCannotBeReadAtTheMoveUnbindsTheOlderSteps() async throws {
        let blind = Flag()
        let f = try CenterFixture(isSameVolume: { _, _ in false }, folderIdentity: { path in
            blind.isSet && path.hasSuffix("/src/Tree") ? nil : FolderIdentity.read(folder: path)
        })
        try f.files.write("a", "src/Tree/a.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        var request = TransferRequest(kind: .move, sources: [f.url("src/Tree/a.txt")], folder: f.url("dst"))
        var moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
        XCTAssertNil(moved.failure)
        blind.isSet = true
        request = TransferRequest(kind: .move, sources: [f.url("src/Tree")], folder: f.url("dst2"))
        moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
        XCTAssertNil(moved.failure)
        blind.isSet = false
        for name in ["undo 2", "undo 1"] {
            let outcome = await within(name) { await f.center.undo(decider: ScriptedDecider()) }
            XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure, name)
        }
        XCTAssertEqual(f.files.text("src/Tree/a.txt"), "a")
    }

    /// The other volume gives no identities (FAT, ExFAT): the line of a folder cannot be followed there, so after
    /// the copy back the older steps bound to it go by path (R44) instead of being refused.
    func testALineThatCannotBeFollowedOnTheOtherVolumeGoesByPath() async throws {
        let f = try CenterFixture(isSameVolume: { _, _ in false }, folderIdentity: { path in
            path.contains("/dst2") ? nil : FolderIdentity.read(folder: path)
        })
        try f.files.write("b", "src/Tree/Sub/b.txt")
        try f.files.temp.folder("dst")
        try f.files.temp.folder("dst2")
        for (source, folder) in [("src/Tree/Sub/b.txt", "dst"), ("src/Tree", "dst2")] {
            let request = TransferRequest(kind: .move, sources: [f.url(source)], folder: f.url(folder))
            let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
            XCTAssertNil(moved.failure, source)
        }
        for name in ["undo 2", "undo 1"] {
            let outcome = await within(name) { await f.center.undo(decider: ScriptedDecider()) }
            XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure, name)
        }
        XCTAssertEqual(f.files.text("src/Tree/Sub/b.txt"), "b")
    }

    /// The same on a real second volume (FINDERCHEN_DISK_TESTS=1).
    func testAFolderCopiedBackFromADriveTakesTheOlderEntriesAlong() async throws {
        try requireDiskTests()
        let image = try OwnImage(size: "50m", fileSystem: "APFS")
        defer { image.cleanup() }
        try image.assertOwn(try image.volume())
        let f = try CenterFixture()
        try f.files.write("a", "src/Tree/a.txt")
        let other = image.mountPoint.appendingPathComponent("dst2")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        for (source, folder) in [(f.url("src/Tree/a.txt"), image.mountPoint), (f.url("src/Tree"), other)] {
            let request = TransferRequest(kind: .move, sources: [source], folder: folder)
            let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
            XCTAssertNil(moved.failure, source.lastPathComponent)
        }
        for name in ["Tree", "a.txt"] {
            let outcome = await within("undone") { await f.center.undo(decider: ScriptedDecider()) }
            XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure, name)
        }
        XCTAssertEqual(f.files.text("src/Tree/a.txt"), "a")
    }

    func testANewFolderAndWhatWasMovedIntoItUndoTogether() async throws {
        let f = try CenterFixture()
        try f.files.write("x", "x")
        _ = await f.center.createFolder(named: "N", in: f.files.root)
        let request = TransferRequest(kind: .move, sources: [f.url("x")], folder: f.url("N"))
        let moved = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
        XCTAssertNil(moved.failure)
        let first = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        let second = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(f.center.jobs.map(\.action), [.move(1), .newFolder])
        let outcomes = await within("both undone") { [await first.value, await second.value] }
        XCTAssertEqual(outcomes?.map { $0?.failure }, [nil, nil])
        XCTAssertEqual(names(f), ["x"])
        XCTAssertNil(f.center.undoAction)
    }

    func testALongJobThatEndsAfterAQuickOneLiesBelowIt() async throws {
        let f = try CenterFixture()
        try f.files.write("s", "slow")
        try f.files.write("r", "r")
        try f.files.temp.folder("to")
        let hold = Hold(expectation(description: "copy runs"))
        f.center.hooks.beforeRun = { id in if id == 1 { hold.wait() } }
        let copy = f.copy(["slow"], to: "to")
        await fulfillment(of: [hold.reached], timeout: 30)
        _ = await f.center.rename(f.url("r"), to: "q")
        hold.release()
        _ = await within("copied") { await copy.value }
        XCTAssertEqual(f.center.undoAction, .rename)
        _ = await within("rename undone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(f.center.undoAction, .copy(1))
    }

    func testAnEntryThatFailsTwiceTheSameWayIsGivenUp() async throws {
        let f = try CenterFixture()
        for name in ["a", "b"] { try f.files.write(name, name) }
        for name in ["a", "b"] { _ = await f.center.rename(f.url(name), to: name + "2") }
        try f.files.write("in the way", "b")
        let first = await within("first try") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(first??.failure?.reason, .taken)
        XCTAssertEqual(first??.undoGivenUp, false)
        // The second try, and an undo called right behind it: a given-up entry still holds back what waits.
        let second = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        let behind = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        let tries = await within("second try") { [await second.value, await behind.value] }
        XCTAssertEqual(tries?.map { $0?.failure?.reason }, [.taken, nil])
        XCTAssertEqual(tries?.map { $0?.undoGivenUp }, [true, false])
        XCTAssertEqual(tries?.map { $0?.isCancelled }, [false, true])
        XCTAssertEqual(names(f), ["a2", "b", "b2"], "nothing was touched")
        let below = await within("entry below") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(below ?? nil).failure)
        XCTAssertEqual(names(f), ["a", "b", "b2"])
        XCTAssertNil(f.center.undoAction)
    }

    func testAnotherFailureStartsTheCountAgain() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        _ = await f.center.rename(f.url("a"), to: "a2")
        try f.files.write("in the way", "a")
        let taken = await within("taken") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(taken??.failure?.reason, .taken)
        try FileManager.default.removeItem(at: f.url("a"))
        try FileMover.move(path: f.url("a2").path, to: f.url("elsewhere").path)
        let gone = await within("gone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(gone??.failure?.reason, .gone)
        XCTAssertEqual(gone??.undoGivenUp, false)
        XCTAssertEqual(f.center.undoAction, .rename)
    }

    func testCancellingAnUndoTwiceKeepsTheEntry() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        _ = await f.center.rename(f.url("a"), to: "b")
        for attempt in 1...2 {
            let hold = Hold(expectation(description: "undo \(attempt) runs"))
            f.center.hooks.beforeRun = { _ in hold.wait() }
            let undo = Task { await f.center.undo(decider: ScriptedDecider()) }
            await fulfillment(of: [hold.reached], timeout: 30)
            f.center.cancel(try XCTUnwrap(f.center.jobs.first).id)
            hold.release()
            let outcome = await within("undo ended") { await undo.value }
            XCTAssertEqual(outcome??.isCancelled, true)
            XCTAssertEqual(f.center.undoAction, .rename)
        }
        f.center.hooks.beforeRun = nil
        let outcome = await within("undone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure)
        XCTAssertEqual(names(f), ["a"])
    }

    // MARK: - Counting failures

    /// Holds the undo that runs next until the test cancelled it, at `items` steps taken back.
    private func cancelUndo(_ f: CenterFixture, atItems items: Int) async throws -> OperationOutcome? {
        let hold = Hold(expectation(description: "undo at \(items) steps"))
        let waited = Log<Bool>()
        if items == 0 {
            f.center.hooks.beforeRun = { _ in hold.wait() }
        } else {
            f.center.hooks.progressOffered = { _, progress in
                guard progress.items == items, waited.items.isEmpty else { return }
                waited.append(true)
                hold.wait()
            }
        }
        let undo = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        await fulfillment(of: [hold.reached], timeout: 30)
        f.center.cancel(try XCTUnwrap(f.center.jobs.first).id)
        hold.release()
        let outcome = await within("cancelled undo ended") { await undo.value } ?? nil
        f.center.hooks.beforeRun = nil
        f.center.hooks.progressOffered = nil
        XCTAssertEqual(outcome?.isCancelled, true)
        return outcome
    }

    func testProgressBeforeACancelStartsTheCountAgain() async throws {
        let f = try CenterFixture()
        for name in ["a", "b"] { try f.files.write(name, name) }
        try f.files.temp.folder("D")
        let request = TransferRequest(kind: .move, sources: [f.url("a"), f.url("b")], folder: f.url("D"))
        _ = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
        try f.files.write("in the way", "a")
        let first = await within("first failure") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(first??.failure?.reason, .taken)
        try FileManager.default.removeItem(at: f.url("a"))
        _ = try await cancelUndo(f, atItems: 1)
        XCTAssertEqual(names(f), ["D", "b"], "one step was taken back")
        try f.files.write("in the way", "a")
        let again = await within("same failure") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(again??.failure?.reason, .taken)
        XCTAssertEqual(again??.undoGivenUp, false)
        XCTAssertEqual(f.center.undoAction, .move(2))
    }

    func testACancelWithoutProgressNeitherCountsNorResets() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        _ = await f.center.rename(f.url("a"), to: "a2")
        try f.files.write("in the way", "a")
        let first = await within("first failure") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(first??.failure?.reason, .taken)
        _ = try await cancelUndo(f, atItems: 0)
        XCTAssertEqual(f.center.undoAction, .rename)
        let again = await within("same failure") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(again??.undoGivenUp, true)
        XCTAssertNil(f.center.undoAction)
    }

    /// An undo called from a callback of an undo that ends is not waiting behind it: it runs afterwards.
    func testAnUndoAskedForWhileOneEndsRunsAfterIt() async throws {
        let f = try CenterFixture()
        for name in ["a", "b"] { try f.files.write(name, name) }
        for name in ["a", "b"] { _ = await f.center.rename(f.url(name), to: name + "2") }
        try f.files.write("in the way", "b")
        var fromCallback: Task<OperationOutcome?, Never>?
        f.center.onFoldersChanged = { _ in
            guard fromCallback == nil else { return }
            try? FileManager.default.removeItem(at: f.url("b"))
            fromCallback = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        }
        let failing = await within("failing undo") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(failing??.failure?.reason, .taken)
        let called = try XCTUnwrap(fromCallback)
        let outcome = await within("undo from the callback") { await called.value }
        XCTAssertEqual(outcome??.isCancelled, false)
        XCTAssertNil(outcome??.failure)
        XCTAssertEqual(names(f), ["a2", "b"], "it took the newest entry, the one that had failed")
    }

    // MARK: - ⌘Z means what the user did last

    /// A rename r→s (job 1), then a trash (job 2) that is held on its lane.
    private func renameThenHeldTrash(
        _ f: CenterFixture, decider: TransferDecider = ScriptedDecider(), items: [String] = ["t"]
    ) async throws -> (hold: Hold, trash: Task<OperationOutcome, Never>) {
        try f.files.write("r", "r")
        for item in items where !f.files.exists(item) { try f.files.write(item, item) }
        _ = await f.center.rename(f.url("r"), to: "s")
        let hold = Hold(expectation(description: "trash takes its turn"))
        f.center.hooks.beforeRun = { id in if id == 2 { hold.wait() } }
        let trash = Task.immediate { await f.center.trash(items.map(f.url), decider: decider) }
        await fulfillment(of: [hold.reached], timeout: 30)
        return (hold, trash)
    }

    private func undo(_ f: CenterFixture) -> Task<OperationOutcome?, Never> {
        Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
    }

    func testAnUndoWaitsForTheTrashTheUserStartedLast() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        XCTAssertEqual(f.center.undoAction, .trash(1), "names what it would take back")
        let undo = undo(f)
        XCTAssertEqual(f.center.undoAction, .rename, "the next ⌘Z would take back the rename")
        XCTAssertEqual(names(f), ["s", "t"], "nothing taken back while the trash runs")
        hold.release()
        _ = await within("trash ended") { await trash.value }
        let ended = await within("undo ended") { await undo.value }
        let outcome = try XCTUnwrap(ended ?? nil)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.undone, .trash(1))
        XCTAssertEqual(names(f), ["s", "t"], "the trash was taken back, the rename is untouched")
        XCTAssertEqual(f.files.storedNames("Trash"), [])
        XCTAssertEqual(f.center.undoAction, .rename)
    }

    func testAWaitingUndoNeverTakesWhatTheUserDidAfterIt() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        let undo = undo(f)
        try f.files.write("x", "x")
        _ = await f.center.rename(f.url("x"), to: "y")
        XCTAssertEqual(names(f), ["s", "t", "y"], "the later rename stays while the undo waits")
        hold.release()
        _ = await within("trash ended") { await trash.value }
        let ended = await within("undo ended") { await undo.value }
        let outcome = try XCTUnwrap(ended ?? nil)
        XCTAssertEqual(outcome.undone, .trash(1))
        XCTAssertEqual(names(f), ["s", "t", "y"])
        XCTAssertEqual(f.center.undoAction, .rename)
        _ = await within("next undo") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(names(f), ["s", "t", "x"], "the next ⌘Z takes back the rename x→y")
    }

    func testAnUndoWhoseJobLeavesNothingAnswersNilAndTouchesNothing() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        try FileManager.default.removeItem(at: f.url("t"))
        let undo = undo(f)
        hold.release()
        let trashed = await within("trash ended") { await trash.value }
        XCTAssertEqual(trashed?.vanished.map(\.lastPathComponent), ["t"])
        let outcome = await within("undo ended") { await undo.value }
        // The undo ended (outer value) with nothing to take back (inner nil).
        guard case .some(.none) = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(names(f), ["s"])
        XCTAssertEqual(f.center.undoAction, .rename)
    }

    func testAnUndoLetsGoOfAJobThatAsks() async throws {
        let f = try CenterFixture()
        try f.files.write("y", "y")
        XCTAssertEqual(lchflags(f.url("y").path, UInt32(UF_IMMUTABLE)), 0)
        let decider = BlockingDecider(self, failure: .skip)
        let (hold, trash) = try await renameThenHeldTrash(f, decider: decider, items: ["t", "y"])
        let undo = undo(f)
        hold.release()
        await fulfillment(of: [decider.asked], timeout: 30)
        let outcome = await within("undo ended") { await undo.value }
        XCTAssertNil(outcome ?? nil)
        XCTAssertEqual(names(f), ["s", "y"])
        decider.release()
        _ = await within("trash ended") { await trash.value }
        XCTAssertEqual(f.center.undoAction, .trash(1))
        let later = await within("later undo") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(later??.undone, .trash(1))
        XCTAssertEqual(names(f), ["s", "t", "y"])
        XCTAssertEqual(lchflags(f.url("y").path, 0), 0)
    }

    func testAnUndoLetsGoOfAJobThatIsPaused() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        let undo = undo(f)
        f.center.pause(2)
        let outcome = await within("undo ended") { await undo.value }
        XCTAssertNil(outcome ?? nil)
        f.center.resume(2)
        hold.release()
        _ = await within("trash ended") { await trash.value }
        let later = await within("later undo") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(later??.undone, .trash(1))
        XCTAssertEqual(names(f), ["s", "t"])
    }

    func testAnUndoLetsGoOfATransferThatLandsInTheQueue() async throws {
        let f = try CenterFixture()
        try f.files.write("r", "r")
        try f.files.write("slow", "slow")
        try f.files.write("k", "target/keep")
        _ = await f.center.rename(f.url("r"), to: "s")
        let preparing = Hold(expectation(description: "copy prepares"))
        let running = Hold(expectation(description: "copy runs"))
        f.center.hooks.beforePrepare = { id in if id == 2 { preparing.wait() } }
        f.center.hooks.beforeRun = { id in if id == 2 { running.wait() } }
        let copy = f.copy(["slow"], to: "target")
        await fulfillment(of: [preparing.reached], timeout: 30)
        XCTAssertEqual(f.center.undoAction, .copy(1), "a transfer that prepares is on its way")
        let undo = undo(f)
        preparing.release()
        let outcome = await within("undo ended") { await undo.value }
        XCTAssertNil(outcome ?? nil, "it went into the queue")
        XCTAssertEqual(names(f), ["s", "slow", "target"])
        await fulfillment(of: [running.reached], timeout: 30)
        running.release()
        _ = await within("copy ended") { await copy.value }
        let later = await within("later undo") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(later??.undone, .copy(1))
        XCTAssertEqual(f.files.storedNames("target"), ["keep"])
    }

    func testACopyInTheQueueDoesNotDelayAnUndo() async throws {
        let f = try CenterFixture()
        try f.files.write("r", "r")
        try f.files.write("slow", "slow")
        try f.files.write("k", "target/keep")
        _ = await f.center.rename(f.url("r"), to: "s")
        let hold = Hold(expectation(description: "copy takes its turn"))
        f.center.hooks.beforeRun = { id in if id == 2 { hold.wait() } }
        let copy = f.copy(["slow"], to: "target")
        await fulfillment(of: [hold.reached], timeout: 30)
        XCTAssertEqual(f.center.undoAction, .rename)
        let outcome = await within("undo ended") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(outcome??.undone, .rename)
        XCTAssertTrue(f.files.exists("r"))
        hold.release()
        _ = await within("copy ended") { await copy.value }
    }

    func testTwoUndosTakeTheHeldTrashAndThenTheRenameInOrder() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        let first = undo(f)
        let second = undo(f)
        let third = undo(f)
        XCTAssertNil(f.center.undoAction)
        XCTAssertEqual(names(f), ["s", "t"], "the second waits behind the first")
        hold.release()
        _ = await within("trash ended") { await trash.value }
        let outcomes = await within("undos ended") { [await first.value, await second.value, await third.value] }
        XCTAssertEqual(outcomes?.map { $0?.undone }, [.trash(1), .rename, nil])
        XCTAssertEqual(names(f), ["r", "t"])
        XCTAssertNil(f.center.undoAction)
    }

    func testTheSecondUndoTakesItsRenameAlsoWhenTheTrashLeftNothing() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        try FileManager.default.removeItem(at: f.url("t"))
        let first = undo(f)
        let second = undo(f)
        hold.release()
        _ = await within("trash ended") { await trash.value }
        let outcomes = await within("undos ended") { [await first.value, await second.value] }
        XCTAssertNil(outcomes?[0] ?? nil)
        XCTAssertEqual(outcomes?[1]?.undone, .rename)
        XCTAssertEqual(names(f), ["r"])
    }

    func testAnUndoAskedForWhileATrashEndsTakesBackThatTrash() async throws {
        let f = try CenterFixture()
        try f.files.write("r", "r")
        try f.files.write("t", "t")
        _ = await f.center.rename(f.url("r"), to: "s")
        var fromNotice: Task<OperationOutcome?, Never>?
        var trashCalled = false
        // The first notice with no job left comes from inside the end of the trash.
        f.onNotice = {
            guard trashCalled, fromNotice == nil, f.center.jobs.isEmpty else { return }
            fromNotice = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        }
        trashCalled = true
        _ = await f.center.trash([f.url("t")], decider: ScriptedDecider())
        let called = try XCTUnwrap(fromNotice)
        let outcome = await within("undo from the notice") { await called.value }
        XCTAssertEqual(outcome??.undone, .trash(1))
        XCTAssertEqual(names(f), ["s", "t"])
    }

    func testTheUndoneCountIsTheEntrysWhenTheTrashSkippedOne() async throws {
        let f = try CenterFixture()
        for name in ["a", "b", "y"] { try f.files.write(name, name) }
        XCTAssertEqual(lchflags(f.url("y").path, UInt32(UF_IMMUTABLE)), 0)
        _ = await f.center.trash(["a", "b", "y"].map(f.url), decider: ScriptedDecider())
        XCTAssertEqual(f.center.undoAction, .trash(2))
        let outcome = await within("undone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(outcome??.undone, .trash(2))
        XCTAssertEqual(lchflags(f.url("y").path, 0), 0)
    }

    /// R23: a failed undo ends those behind it untouched, also one bound to a job, whose entry then stays.
    func testAFailedUndoEndsTheOneWaitingForAJobBehindIt() async throws {
        let f = try CenterFixture()
        try f.files.write("r", "r")
        try f.files.write("t", "t")
        _ = await f.center.rename(f.url("r"), to: "s")
        try f.files.write("in the way", "r")
        let undoRuns = Hold(expectation(description: "undo takes its turn"))
        let trashRuns = Hold(expectation(description: "trash takes its turn"))
        f.center.hooks.beforeRun = { id in
            if id == 2 { undoRuns.wait() }
            if id == 3 { trashRuns.wait() }
        }
        let first = undo(f)
        await fulfillment(of: [undoRuns.reached], timeout: 30)
        let trash = Task.immediate { await f.center.trash([f.url("t")], decider: ScriptedDecider()) }
        await fulfillment(of: [trashRuns.reached], timeout: 30)
        let second = undo(f)
        undoRuns.release()
        let failed = await within("first undo") { await first.value }
        XCTAssertEqual(failed??.failure?.reason, .taken)
        let behind = await within("second undo") { await second.value }
        XCTAssertEqual(behind??.isCancelled, true)
        trashRuns.release()
        _ = await within("trash ended") { await trash.value }
        XCTAssertEqual(f.center.undoAction, .trash(1), "the trash's entry stays in the history")
        XCTAssertEqual(f.files.storedNames("Trash"), ["t"])
    }

    func testCancelAllAnswersAWaitingUndoAndTouchesNothing() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        let undo = undo(f)
        let all = Task.immediate { await f.center.cancelAll() }
        let outcome = await within("undo answered") { await undo.value }
        XCTAssertEqual(outcome??.isCancelled, true)
        hold.release()
        _ = await within("trash ended") { await trash.value }
        _ = await within("all ended") { await all.value }
        XCTAssertEqual(names(f), ["s", "t"])
        XCTAssertEqual(f.center.undoAction, .rename)
    }

    func testCancellingAWaitingUndoByItsIDTouchesNothing() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        let undo = undo(f)
        f.center.cancel(3)
        let outcome = await within("undo answered") { await undo.value }
        XCTAssertEqual(outcome??.isCancelled, true)
        hold.release()
        _ = await within("trash ended") { await trash.value }
        XCTAssertEqual(f.center.undoAction, .trash(1), "the trash's entry is an ordinary one")
    }
}
