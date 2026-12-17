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

    /// A rename (job 1), then a trash (job 2) that is held on its lane.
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

    func testAnUndoWaitsForTheTrashTheUserStartedLast() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        XCTAssertEqual(f.center.undoAction, .trash(1), "names what it would take back")
        let undo = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(f.center.undoAction, .rename, "the next ⌘Z would take back the rename")
        XCTAssertEqual(names(f), ["s", "t"], "nothing taken back while the trash runs")
        hold.release()
        _ = await within("trash ended") { await trash.value }
        let outcome = await within("undo ended") { await undo.value }
        XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure)
        XCTAssertEqual(names(f), ["s", "t"], "the trash was taken back, the rename is untouched")
        XCTAssertEqual(f.files.storedNames("Trash"), [])
        XCTAssertEqual(f.center.undoAction, .rename)
    }

    func testAQuestionDuringTheWaitLetsTheUndoTakeTheOlderEntry() async throws {
        let f = try CenterFixture()
        try f.files.write("y", "y")
        XCTAssertEqual(lchflags(f.url("y").path, UInt32(UF_IMMUTABLE)), 0)
        let decider = BlockingDecider(self, failure: .skip)
        let (hold, trash) = try await renameThenHeldTrash(f, decider: decider, items: ["t", "y"])
        let undo = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        hold.release()
        await fulfillment(of: [decider.asked], timeout: 30)
        let outcome = await within("undo ended") { await undo.value }
        XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure)
        XCTAssertTrue(f.files.exists("r"), "the older entry was taken back")
        decider.release()
        _ = await within("trash ended") { await trash.value }
        XCTAssertEqual(f.files.storedNames("Trash"), ["t"])
        XCTAssertEqual(f.center.undoAction, .trash(1))
    }

    func testTwoWaitingUndosTakeOneEntryEachInTheOrderOfTheCalls() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        let first = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        let second = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        let third = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(f.center.undoAction)
        hold.release()
        _ = await within("trash ended") { await trash.value }
        let outcomes = await within("undos ended") { [await first.value, await second.value, await third.value] }
        XCTAssertEqual(outcomes?.map { $0?.failure == nil }, [true, true, true])
        XCTAssertNotNil(outcomes?[0])
        XCTAssertNotNil(outcomes?[1])
        XCTAssertNil(outcomes?[2] ?? nil, "nothing was left for the third")
        XCTAssertEqual(names(f), ["r", "t"])
        XCTAssertNil(f.center.undoAction)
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
        XCTAssertNil(try XCTUnwrap(outcome ?? nil).failure)
        XCTAssertTrue(f.files.exists("r"))
        hold.release()
        _ = await within("copy ended") { await copy.value }
    }

    func testCancelAllAnswersAWaitingUndoAndTouchesNothing() async throws {
        let f = try CenterFixture()
        let (hold, trash) = try await renameThenHeldTrash(f)
        let undo = Task.immediate { await f.center.undo(decider: ScriptedDecider()) }
        let all = Task.immediate { await f.center.cancelAll() }
        let outcome = await within("undo answered") { await undo.value }
        XCTAssertEqual(outcome??.isCancelled, true)
        hold.release()
        _ = await within("trash ended") { await trash.value }
        _ = await within("all ended") { await all.value }
        XCTAssertEqual(names(f), ["s", "t"])
        XCTAssertEqual(f.center.undoAction, .rename)
    }
}
