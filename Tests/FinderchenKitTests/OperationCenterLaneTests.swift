import Darwin
import XCTest

@testable import FinderchenKit

/// Lanes, the queue and cancelling: which job waits for which, and how each ends.
@MainActor
final class OperationCenterLaneTests: XCTestCase {
    // MARK: - Lanes

    func testCopiesAcrossVolumesRunOneAfterTheOther() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "slowA")
        try f.files.write("b", "slowB")
        try f.files.temp.folder("to1")
        try f.files.temp.folder("to2")
        let holdA = Hold(expectation(description: "A runs"))
        let started = Log<Int>()
        let firstWasDone = Log<Bool>()
        let firstCopy = f.url("to1/slowA").path
        f.center.hooks.beforeRun = { id in
            started.append(id)
            if id == 1 { holdA.wait() } else { firstWasDone.append(FileChecks.info(firstCopy) != nil) }
        }
        let a = f.copy(["slowA"], to: "to1")
        await fulfillment(of: [holdA.reached], timeout: 30)
        let b = f.copy(["slowB"], to: "to2")
        await reach(f, "B waits behind A") { f.job(1)?.state == .running && f.job(2)?.state == .waiting }
        XCTAssertFalse(f.files.exists("to2/slowB"))
        holdA.release()
        let outcomes = await within("both copied") { [await a.value, await b.value] }
        XCTAssertEqual(outcomes?.map(\.failure), [nil, nil])
        XCTAssertEqual(started.items, [1, 2])
        XCTAssertEqual(firstWasDone.items, [true])
        XCTAssertEqual(f.files.text("to2/slowB"), "b")
        XCTAssertTrue(f.center.jobs.isEmpty)
    }

    func testQuickJobsFinishWhileACopyIsPaused() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "slowA")
        try f.files.write("r", "rename.txt")
        try f.files.write("t", "trash.txt")
        try f.files.write("c", "clone.txt")
        try f.files.temp.folder("to1")
        try f.files.temp.folder("to2")
        let holdA = Hold(expectation(description: "A runs"))
        f.center.hooks.beforeRun = { id in if id == 1 { holdA.wait() } }
        let a = f.copy(["slowA"], to: "to1")
        await fulfillment(of: [holdA.reached], timeout: 30)
        f.center.pause(1)
        holdA.release()
        await reach(f, "A paused") { f.job(1)?.state == .paused }

        let renamed = await within("renamed") { await f.center.rename(f.url("rename.txt"), to: "renamed.txt") }
        XCTAssertEqual(try renamed?.get().lastPathComponent, "renamed.txt")
        let trashed = await within("trashed") { await f.center.trash([f.url("trash.txt")], decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(trashed).failure)
        let cloned = await within("cloned") { await f.copy(["clone.txt"], to: "to2").value }
        XCTAssertNil(try XCTUnwrap(cloned).failure)
        XCTAssertEqual(f.files.text("to2/clone.txt"), "c")
        XCTAssertFalse(f.files.exists("trash.txt"))
        XCTAssertEqual(f.center.jobs.map(\.state), [.paused])
        XCTAssertFalse(f.files.exists("to1/slowA"))

        f.center.resume(1)
        let outcome = await within("A copied") { await a.value }
        XCTAssertNil(try XCTUnwrap(outcome).failure)
        XCTAssertEqual(f.files.text("to1/slowA"), "a")
    }

    /// Starts job 1 with `start`, holds it on its lane, pauses it there and lets it go into the pause.
    private func pauseFirstJob(
        _ f: CenterFixture, _ start: () -> Task<OperationOutcome, Never>
    ) async -> Task<OperationOutcome, Never> {
        let hold = Hold(expectation(description: "job 1 runs"))
        f.center.hooks.beforeRun = { id in if id == 1 { hold.wait() } }
        let job = start()
        await fulfillment(of: [hold.reached], timeout: 30)
        f.center.pause(1)
        hold.release()
        await reach(f, "job 1 paused") { f.job(1)?.state == .paused }
        return job
    }

    /// Rename, new folder, the undo of that rename and, when `trash`, a trash all finish.
    private func namesFinish(_ f: CenterFixture, trash: Bool) async throws {
        try f.files.write("r", "r.txt")
        try f.files.write("t", "t.txt")
        let renamed = await within("renamed") { await f.center.rename(f.url("r.txt"), to: "s.txt") }
        XCTAssertEqual(try renamed?.get().lastPathComponent, "s.txt")
        let undone = await within("rename undone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(try XCTUnwrap(undone)?.failure)
        XCTAssertEqual(f.files.text("r.txt"), "r")
        let created = await within("folder made") { await f.center.createFolder(named: "Neu", in: f.files.root) }
        XCTAssertEqual(try created?.get().lastPathComponent, "Neu")
        if trash {
            let trashed = await within("trashed") { await f.center.trash([f.url("t.txt")], decider: ScriptedDecider()) }
            XCTAssertNil(try XCTUnwrap(trashed).failure)
            XCTAssertFalse(f.files.exists("t.txt"))
        }
    }

    func testNamesAndTrashPassAPausedClonableCopy() async throws {
        let f = try CenterFixture()
        try f.files.write("c", "clone.txt")
        try f.files.temp.folder("to1")
        let copy = await pauseFirstJob(f) { f.copy(["clone.txt"], to: "to1") }
        try await namesFinish(f, trash: true)
        XCTAssertFalse(f.files.exists("to1/clone.txt"))
        f.center.resume(1)
        let outcome = await within("copied") { await copy.value }
        XCTAssertNil(try XCTUnwrap(outcome).failure)
    }

    func testNamesAndTrashPassAPausedMove() async throws {
        let f = try CenterFixture()
        try f.files.write("m", "m.txt")
        try f.files.temp.folder("to1")
        let request = TransferRequest(kind: .move, sources: [f.url("m.txt")], folder: f.url("to1"))
        let move = await pauseFirstJob(f) {
            Task { await f.center.transfer(request, decider: ScriptedDecider(), prepared: {}) }
        }
        try await namesFinish(f, trash: true)
        XCTAssertEqual(f.files.text("m.txt"), "m")
        f.center.resume(1)
        let outcome = await within("moved") { await move.value }
        XCTAssertNil(try XCTUnwrap(outcome).failure)
        XCTAssertEqual(f.files.text("to1/m.txt"), "m")
    }

    func testNamesPassATrashWaitingForAnAnswer() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        XCTAssertEqual(lchflags(f.url("a").path, UInt32(UF_IMMUTABLE)), 0)
        let decider = BlockingDecider(self, failure: .skip)
        let trash = Task { await f.center.trash([f.url("a")], decider: decider) }
        await fulfillment(of: [decider.asked], timeout: 30)
        try await namesFinish(f, trash: false)
        decider.release()
        let outcome = await within("trash ended") { await trash.value }
        XCTAssertEqual(outcome?.skipped.map(\.lastPathComponent), ["a"])
    }

    func testTrashBindsItsItemsWhenAsked() async throws {
        let f = try CenterFixture()
        try f.files.write("shown", "a")
        let hold = Hold(expectation(description: "trash takes its turn"))
        f.center.hooks.beforeRun = { id in if id == 1 { hold.wait() } }
        let decider = ScriptedDecider()
        let trash = Task { await f.center.trash([f.url("a")], decider: decider) }
        await fulfillment(of: [hold.reached], timeout: 30)
        try FileManager.default.removeItem(at: f.url("a"))
        try f.files.write("another", "a")
        hold.release()
        let outcome = await within("trash ended") { await trash.value }
        XCTAssertEqual(f.files.text("a"), "another")
        XCTAssertEqual(decider.failures.map(\.reason), [.changed])
        XCTAssertEqual(outcome?.skipped.map(\.lastPathComponent), ["a"])
        XCTAssertNil(f.center.undoAction)
    }

    func testAWaitingTrashCanBeCancelledWithoutTouchingAnything() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        try f.files.write("b", "b")
        XCTAssertEqual(lchflags(f.url("a").path, UInt32(UF_IMMUTABLE)), 0)
        let decider = BlockingDecider(self, failure: .skip)
        let first = Task { await f.center.trash([f.url("a")], decider: decider) }
        await fulfillment(of: [decider.asked], timeout: 30)
        let second = Task { await f.center.trash([f.url("b")], decider: ScriptedDecider()) }
        await reach(f, "second waits") { f.job(2)?.state == .waiting }
        f.center.cancel(2)
        let cancelled = await within("second ended") { await second.value }
        XCTAssertEqual(cancelled?.isCancelled, true)
        decider.release()
        _ = await within("first ended") { await first.value }
        XCTAssertEqual(f.files.text("b"), "b")
        XCTAssertEqual(f.files.storedNames("Trash"), [])
    }

    func testAWaitingJobCanBeCancelledWithoutStarting() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "slowA")
        try f.files.write("b", "slowB")
        try f.files.write("c", "slowC")
        for folder in ["to1", "to2", "to3"] { try f.files.temp.folder(folder) }
        let holdA = Hold(expectation(description: "A runs"))
        let started = Log<Int>()
        f.center.hooks.beforeRun = { id in
            started.append(id)
            if id == 1 { holdA.wait() }
        }
        let a = f.copy(["slowA"], to: "to1")
        await fulfillment(of: [holdA.reached], timeout: 30)
        let b = f.copy(["slowB"], to: "to2")
        await reach(f, "B waits") { f.job(2)?.state == .waiting }
        f.center.cancel(2)
        // Ends at once, while A still holds the queue.
        let cancelled = await within("B ended") { await b.value }
        XCTAssertEqual(cancelled?.isCancelled, true)
        XCTAssertEqual(f.center.jobs.map(\.id), [1])
        XCTAssertNil(f.center.undoAction)
        holdA.release()
        _ = await within("A copied") { await a.value }
        // C comes after B's turn in the serial queue.
        _ = await within("C copied") { await f.copy(["slowC"], to: "to3").value }
        XCTAssertEqual(started.items, [1, 3])
        XCTAssertEqual(f.files.storedNames("to2"), [])
        XCTAssertEqual(f.files.text("to3/slowC"), "c")
    }

    func testQuestionsBeforeTheStartComeWhileTheQueueIsBusy() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "slowA")
        try f.files.write("new", "slowX")
        try f.files.write("old", "to3/slowX")
        try f.files.temp.folder("to1")
        let holdA = Hold(expectation(description: "A runs"))
        f.center.hooks.beforeRun = { id in if id == 1 { holdA.wait() } }
        let a = f.copy(["slowA"], to: "to1")
        await fulfillment(of: [holdA.reached], timeout: 30)
        let decider = BlockingDecider(self, conflict: (.keepBoth, false))
        let b = f.copy(["slowX"], to: "to3", decider: decider)
        await fulfillment(of: [decider.asked], timeout: 30)
        await reach(f, "B asks") { f.job(2)?.state == .asking }
        decider.release()
        await reach(f, "B waits") { f.job(2)?.state == .waiting }
        holdA.release()
        let outcome = await within("both copied") { _ = await a.value; return await b.value }
        XCTAssertNil(try XCTUnwrap(outcome).failure)
        XCTAssertEqual(f.files.storedNames("to3"), ["slowX", "slowX 2"])
    }

    // MARK: - Cancel

    func testCancelAllReturnsWhenNoPartialIsLeft() async throws {
        let f = try CenterFixture()
        try f.files.folderWithUnreadableFile("slowDir")
        try f.files.write("b", "slowB")
        try f.files.write("new", "x")
        try f.files.write("old", "to3/x")
        try f.files.temp.folder("to1")
        try f.files.temp.folder("to2")
        let running = BlockingDecider(self, failure: .skip)
        let a = f.copy(["slowDir"], to: "to1", decider: running)
        await fulfillment(of: [running.asked], timeout: 30)
        let b = f.copy(["slowB"], to: "to2")
        await reach(f, "B is there") { f.job(2) != nil }
        let posted = expectation(description: "late prepared posted")
        f.center.hooks.afterPrepare = { if $0 == 3 { posted.fulfill() } }
        let preparing = BlockingDecider(self, conflict: (.replace, false))
        let c = f.copy(["x"], to: "to3", decider: preparing)
        await fulfillment(of: [preparing.asked], timeout: 30)
        await reach(f, "all in place") {
            f.center.jobs.map(\.state) == [.asking, .waiting, .asking]
        }
        XCTAssertEqual(f.files.partialLeftovers.count, 1, "the copy of slowDir lies under a partial name")

        // The UI closes the question of a cancelled job; its answer counts as cancel.
        f.onEveryChange {
            guard f.job(1)?.isCancelled == true else { return false }
            running.release()
            return true
        }
        _ = await within("all cancelled") { await f.center.cancelAll() }
        XCTAssertTrue(f.center.jobs.isEmpty)
        XCTAssertEqual(f.files.partialLeftovers, [])
        XCTAssertEqual(f.files.storedNames("to1"), [])
        XCTAssertEqual(f.files.storedNames("to2"), [])
        XCTAssertEqual(f.files.text("to3/x"), "old")
        let outcomes = [await a.value, await b.value, await c.value]
        XCTAssertEqual(outcomes.map(\.isCancelled), [true, true, true])
        XCTAssertNil(f.center.undoAction)

        preparing.release()
        await fulfillment(of: [posted], timeout: 30)
        await drainMain()
        f.center.dispatchQueue(for: .transfers(f.url("to3").volumeKey)).sync {}
        XCTAssertEqual(f.files.text("to3/x"), "old", "a late answer to a cancelled job changes nothing")
    }

    func testFinishedPartOfACancelledJobCanBeUndone() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "slowA")
        try f.files.folderWithUnreadableFile("slowDir")
        try f.files.temp.folder("to1")
        let decider = BlockingDecider(self, failure: .retry)
        let job = f.copy(["slowA", "slowDir"], to: "to1", decider: decider)
        await fulfillment(of: [decider.asked], timeout: 30)
        f.center.cancel(1)
        decider.release()
        let outcome = await within("cancelled") { await job.value }
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertEqual(f.files.storedNames("to1"), ["slowA"])
        XCTAssertEqual(f.center.undoAction, .copy(1))

        let undone = await f.center.undo(decider: ScriptedDecider())
        XCTAssertNil(undone?.failure)
        XCTAssertEqual(f.files.storedNames("to1"), [])
        XCTAssertEqual(f.files.storedNames("Trash"), ["slowA"])
        XCTAssertNil(f.center.undoAction)
    }

    func testCancelWhileAskingBeforeTheStartEndsAtOnce() async throws {
        let f = try CenterFixture()
        try f.files.write("new", "x")
        try f.files.write("old", "to3/x")
        let started = Log<Int>()
        f.center.hooks.beforeRun = { started.append($0) }
        let posted = expectation(description: "late prepared posted")
        f.center.hooks.afterPrepare = { if $0 == 1 { posted.fulfill() } }
        let decider = BlockingDecider(self, conflict: (.replace, false))
        let job = f.copy(["x"], to: "to3", decider: decider)
        await fulfillment(of: [decider.asked], timeout: 30)
        XCTAssertTrue(f.center.isBusy(on: f.url("to3")))
        f.center.cancel(1)
        let outcome = await within("ended at once") { await job.value }
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertTrue(f.center.jobs.isEmpty)
        XCTAssertFalse(f.center.isBusy(on: f.url("to3")))
        decider.release()
        await fulfillment(of: [posted], timeout: 30)
        await drainMain()  // the late `prepared` has been handled; anything it started is on the lane now
        f.center.dispatchQueue(for: .transfers(f.url("to3").volumeKey)).sync {}
        XCTAssertEqual(started.items, [])
        XCTAssertEqual(f.files.text("to3/x"), "old")
        XCTAssertEqual(f.files.storedNames("Trash"), [])
    }

    func testALateYesToDeletingForGoodDeletesNothing() async throws {
        let f = try CenterFixture(trasher: FakeTrasher.unavailable)
        try f.files.write("new", "x")
        try f.files.write("old", "to3/x")
        let decider = BlockingDecider(self, conflict: (.replace, false), deletion: true)
        let job = f.copy(["x"], to: "to3", decider: decider)
        await fulfillment(of: [decider.asked], timeout: 30)
        let secondQuestion = decider.asked(self, count: 2)
        decider.release()
        await fulfillment(of: [secondQuestion], timeout: 30)
        XCTAssertEqual(decider.questions.items.last, "delete [\"x\"]")
        f.center.cancel(1)
        decider.release()
        let outcome = await within("cancelled") { await job.value }
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertEqual(f.files.text("to3/x"), "old")
        XCTAssertEqual(f.files.storedNames("to3"), ["x"])
        XCTAssertEqual(f.files.partialLeftovers, [])
    }

    func testACancelFromTheFirstNoticeEndsTheJob() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        try f.files.write("b", "slowB")
        try f.files.write("c", "c")
        try f.files.temp.folder("to1")
        _ = await f.center.rename(f.url("c"), to: "d")
        let center = f.center
        center.onChange = {
            for job in center.jobs where !job.isCancelled { center.cancel(job.id) }
        }
        let trashed = await within("trash ended") { await center.trash([f.url("a")], decider: ScriptedDecider()) }
        XCTAssertEqual(trashed?.isCancelled, true)
        let copied = await within("copy ended") { await f.copy(["slowB"], to: "to1").value }
        XCTAssertEqual(copied?.isCancelled, true)
        let undone = await within("undo ended") { await center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(undone??.isCancelled, true)
        XCTAssertTrue(center.jobs.isEmpty)
        XCTAssertEqual(f.files.text("a"), "a")
        XCTAssertEqual(f.files.storedNames("to1"), [])
        XCTAssertEqual(f.files.text("d"), "c")
        XCTAssertEqual(center.undoAction, .rename, "the entry is back")
    }

    func testEveryJobEndsOnceWhateverComesFirst() async throws {
        let f = try CenterFixture()
        for index in 0..<24 { try f.files.write("\(index)", "slow\(index)") }
        var tasks: [Task<OperationOutcome, Never>] = []
        for index in 0..<24 {
            try f.files.temp.folder("to\(index)")
            tasks.append(f.copy(["slow\(index)"], to: "to\(index)"))
            switch index % 4 {
            case 0: await reach(f, "job \(index + 1) is there") { f.job(index + 1) != nil }
            case 1: await Task.yield()
            default: break
            }
            if index % 3 == 0, let id = f.center.jobs.last?.id { f.center.cancel(id) }
        }
        _ = await within("all ended") {
            await f.center.cancelAll()
            for task in tasks { _ = await task.value }
        }
        XCTAssertTrue(f.center.jobs.isEmpty)
        XCTAssertEqual(f.files.partialLeftovers, [])
        for index in 0..<24 {
            let names = f.files.storedNames("to\(index)")
            XCTAssertTrue(names == [] || names == ["slow\(index)"], "\(index): \(names)")
        }
    }
}
