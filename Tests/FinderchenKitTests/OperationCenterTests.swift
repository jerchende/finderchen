import Darwin
import XCTest

@testable import FinderchenKit

@MainActor
final class OperationCenterTests: XCTestCase {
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

        let answered = preparing.answered(self)
        preparing.release()
        await fulfillment(of: [answered], timeout: 30)
        await drainMain()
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
        let decider = BlockingDecider(self, conflict: (.replace, false))
        let job = f.copy(["x"], to: "to3", decider: decider)
        await fulfillment(of: [decider.asked], timeout: 30)
        XCTAssertTrue(f.center.isBusy(on: f.url("to3")))
        f.center.cancel(1)
        let outcome = await within("ended at once") { await job.value }
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertTrue(f.center.jobs.isEmpty)
        XCTAssertFalse(f.center.isBusy(on: f.url("to3")))
        let answered = decider.answered(self)
        decider.release()
        await fulfillment(of: [answered], timeout: 30)
        await drainMain()
        _ = await f.center.rename(f.url("x"), to: "y")  // a job on the same lane, after any late work
        XCTAssertEqual(started.items, [2])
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

    // MARK: - Progress

    func testProgressGateLetsTenPerSecondThroughWithTheNewestValue() {
        let clock = Log<TimeInterval>()
        clock.append(0)
        let gate = ProgressGate(now: { clock.items.last! })
        func progress(_ items: Int) -> TransferProgress {
            TransferProgress(items: items, totalItems: 9, bytes: 0, totalBytes: 0)
        }
        XCTAssertEqual(gate.offer(progress(1)), 0)
        XCTAssertNil(gate.offer(progress(2)), "one delivery is scheduled already")
        clock.append(0.01)
        XCTAssertEqual(gate.take(), progress(2))
        clock.append(0.02)
        XCTAssertNil(gate.delivered(), "nothing newer came")
        clock.append(0.03)
        XCTAssertEqual(try XCTUnwrap(gate.offer(progress(3))), 0.09, accuracy: 1e-9)
        XCTAssertNil(gate.offer(progress(4)))
        clock.append(0.12)
        XCTAssertEqual(gate.take(), progress(4))
        XCTAssertNil(gate.offer(progress(5)), "came during the delivery: the delivery schedules it")
        clock.append(0.13)
        XCTAssertEqual(gate.delivered(), 0.1)
        clock.append(0.23)
        XCTAssertEqual(gate.take(), progress(5))
        XCTAssertNil(gate.delivered())
        clock.append(0.5)
        XCTAssertEqual(gate.offer(progress(6)), 0)
        XCTAssertEqual(gate.latest, progress(6))
    }

    func testProgressComesAtMostTenTimesASecondAndEndsWithTheFinalValue() async throws {
        let f = try CenterFixture()
        let names = (0..<300).map { "slow\($0)" }
        for name in names { try f.files.write(name, name) }
        try f.files.temp.folder("to")
        let outcome = await f.copy(names, to: "to").value
        XCTAssertNil(outcome.failure)
        let seen = f.progressSeen.filter { $0.id == 1 }
        XCTAssertEqual(seen.last?.progress.items, 300)
        XCTAssertEqual(seen.last?.progress.totalItems, 300)
        // Progress changes come from the throttled delivery, except the first, which sets the totals, and the last.
        let throttled = seen.dropFirst().dropLast()
        for (earlier, later) in zip(throttled, throttled.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later.time - earlier.time, 0.095)
        }
    }

    // MARK: - Rename and new folder

    func testRenameKeepsTheTypedBytesAndUndoes() async throws {
        let f = try CenterFixture()
        let nfd = "Cafe\u{301}.txt"
        f.files.rawFile(f.files.root.path + "/" + nfd, "x")
        let nfc = "Caf\u{e9} neu.txt"
        let result = await f.center.rename(f.url(nfd), to: nfc)
        XCTAssertEqual(try result.get().lastPathComponent, nfc)
        XCTAssertEqual(f.files.storedNames("").filter { $0.hasPrefix("Caf") }.map { Array($0.utf8) }, [Array(nfc.utf8)])
        XCTAssertEqual(f.center.undoAction, .rename)
        XCTAssertEqual(f.events, ["moved", "folders"])
        XCTAssertEqual(f.moves.map(\.to.lastPathComponent), [nfc])

        _ = await f.center.undo(decider: ScriptedDecider())
        XCTAssertEqual(f.files.storedNames("").filter { $0.hasPrefix("Caf") }.map { Array($0.utf8) }, [Array(nfd.utf8)])
        XCTAssertNil(f.center.undoAction)
    }

    func testRenameToTheSameNameIsNoOperationButCaseIsOne() async throws {
        let f = try CenterFixture()
        try f.files.write("b", "b.txt")
        let same = await f.center.rename(f.url("b.txt"), to: "b.txt")
        XCTAssertEqual(try same.get().lastPathComponent, "b.txt")
        XCTAssertNil(f.center.undoAction)
        XCTAssertEqual(f.moves.count, 0)
        let upper = await f.center.rename(f.url("b.txt"), to: "B.txt")
        XCTAssertEqual(try upper.get().lastPathComponent, "B.txt")
        XCTAssertTrue(f.files.storedNames("").contains("B.txt"))
        XCTAssertEqual(f.center.undoAction, .rename)
    }

    func testRenameNeverTakesAName() async throws {
        let f = try CenterFixture()
        try f.files.write("c", "c")
        try f.files.write("d", "d")
        let result = await f.center.rename(f.url("c"), to: "d")
        guard case .failure(let failure) = result else { return XCTFail("renamed onto d") }
        XCTAssertEqual(failure.reason, .taken)
        XCTAssertEqual(f.files.text("c"), "c")
        XCTAssertEqual(f.files.text("d"), "d")
        XCTAssertNil(f.center.undoAction)
        XCTAssertEqual(f.events, ["folders"])
    }

    func testCreateFolderAndUndo() async throws {
        let f = try CenterFixture()
        let created = await f.center.createFolder(named: "Neu", in: f.files.root)
        XCTAssertEqual(try created.get().lastPathComponent, "Neu")
        XCTAssertEqual(f.center.undoAction, .newFolder)
        let again = await f.center.createFolder(named: "Neu", in: f.files.root)
        guard case .failure(let failure) = again else { return XCTFail("made it twice") }
        XCTAssertEqual(failure.reason, .taken)
        _ = await f.center.undo(decider: ScriptedDecider())
        XCTAssertFalse(f.files.exists("Neu"))
        XCTAssertEqual(f.files.storedNames("Trash"), ["Neu"])
    }

    // MARK: - Trash

    func testTrashDropsNestedItemsAndReportsNoMoves() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        try f.files.write("i", "dir/inner")
        let outcome = await f.center.trash(
            [f.url("a"), f.url("dir"), f.url("dir/inner"), f.url("a"), f.url("missing")], decider: ScriptedDecider())
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(f.files.storedNames("Trash"), ["a", "dir"])
        XCTAssertEqual(outcome.skipped.map(\.lastPathComponent), ["missing"])
        XCTAssertTrue(outcome.placed.isEmpty && outcome.moved.isEmpty)
        XCTAssertEqual(f.center.undoAction, .trash(2))
        XCTAssertEqual(f.events, ["folders"])
        XCTAssertTrue(f.folderReports[0].contains { $0.isSamePlace(as: f.files.root) })

        let undone = await f.center.undo(decider: ScriptedDecider())
        XCTAssertNil(undone?.failure)
        XCTAssertEqual(f.files.text("dir/inner"), "i")
        XCTAssertEqual(f.files.text("a"), "a")
        XCTAssertEqual(f.events, ["folders", "folders"], "no move into or out of the Trash")
    }

    func testWithoutTrashAsksOnceAndDeletesOnlyWhatWasShown() async throws {
        let f = try CenterFixture(trasher: FakeTrasher.unavailable)
        try f.files.write("a", "a")
        try f.files.write("b", "b")
        let files = f.files
        let decider = ScriptedDecider(
            allowsDeletion: true,
            onDeletion: { _ in
                try? FileManager.default.removeItem(at: files.url("b"))
                try? files.write("other b", "b")
            })
        let outcome = await f.center.trash([f.url("a"), f.url("b")], decider: decider)
        XCTAssertEqual(decider.deletionRequests.map { $0.map(\.lastPathComponent) }, [["a", "b"]])
        XCTAssertFalse(f.files.exists("a"))
        XCTAssertEqual(f.files.text("b"), "other b")
        XCTAssertEqual(decider.failures.map(\.reason), [.changed])
        XCTAssertEqual(outcome.skipped.map(\.lastPathComponent), ["b"])
        XCTAssertNil(f.center.undoAction)
    }

    func testDeclinedDeletionKeepsEverything() async throws {
        let f = try CenterFixture(trasher: FakeTrasher.unavailable)
        try f.files.write("a", "a")
        let outcome = await f.center.trash([f.url("a")], decider: ScriptedDecider(allowsDeletion: false))
        XCTAssertEqual(f.files.text("a"), "a")
        XCTAssertEqual(outcome.skipped.map(\.lastPathComponent), ["a"])
    }

    func testALockedItemStaysLocked() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        XCTAssertEqual(lchflags(f.url("a").path, UInt32(UF_IMMUTABLE)), 0)
        let decider = ScriptedDecider()
        let outcome = await f.center.trash([f.url("a")], decider: decider)
        XCTAssertEqual(decider.failures.map(\.reason), [.locked])
        XCTAssertEqual(outcome.skipped.map(\.lastPathComponent), ["a"])
        XCTAssertTrue(FileChecks.isLocked(try XCTUnwrap(FileChecks.info(f.url("a")))))
    }

    // MARK: - Undo history and callbacks

    func testUndoTakesEachEntryOnceAndWhatFailedComesBack() async throws {
        let f = try CenterFixture()
        for name in ["a", "c", "e"] { try f.files.write(name, name) }
        _ = await f.center.rename(f.url("a"), to: "b")
        _ = await f.center.rename(f.url("c"), to: "d")
        let hold = Hold(expectation(description: "first undo runs"))
        f.center.hooks.beforeRun = { id in if id == 3 { hold.wait() } }
        let first = Task { await f.center.undo(decider: ScriptedDecider()) }
        await fulfillment(of: [hold.reached], timeout: 30)
        XCTAssertEqual(f.center.undoAction, .rename)
        let second = Task { await f.center.undo(decider: ScriptedDecider()) }
        await reach(f, "second undo waits") { f.center.jobs.count == 2 }
        XCTAssertNil(f.center.undoAction)
        hold.release()
        _ = await within("both undone") { _ = await first.value; return await second.value }
        XCTAssertEqual(f.files.storedNames("").filter { $0.count == 1 }, ["a", "c", "e"])

        _ = await f.center.rename(f.url("e"), to: "f")
        try f.files.write("in the way", "e")
        let failed = await f.center.undo(decider: ScriptedDecider())
        XCTAssertEqual(failed?.failure?.reason, .taken)
        XCTAssertEqual(f.center.undoAction, .rename)
    }

    func testMovesAreReportedBeforeTheFoldersAndBackOnUndo() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        try f.files.temp.folder("to1")
        let request = TransferRequest(kind: .move, sources: [f.url("a")], folder: f.url("to1"))
        _ = await f.center.transfer(request, decider: ScriptedDecider(), prepared: {})
        XCTAssertEqual(f.events, ["moved", "folders"])
        XCTAssertEqual(f.moves.map { [$0.from.lastPathComponent, $0.to.path] }, [["a", f.url("to1/a").path]])
        XCTAssertEqual(Set(f.folderReports[0].map(\.standardizedFileURL.path)), [f.files.root.path, f.url("to1").path])
        XCTAssertEqual(f.center.undoAction, .move(1))

        _ = await f.center.undo(decider: ScriptedDecider())
        XCTAssertEqual(f.events, ["moved", "folders", "moved", "folders"])
        XCTAssertEqual(f.moves.last.map { [$0.from.path, $0.to.path] }, [f.url("to1/a").path, f.url("a").path])
    }

    func testAnOldItemComingBackFromTheTrashIsNoMove() async throws {
        let f = try CenterFixture()
        try f.files.write("new", "x")
        try f.files.write("old", "to3/x")
        _ = await f.copy(["x"], to: "to3", decider: ScriptedDecider([(.replace, false)])).value
        XCTAssertEqual(f.files.storedNames("Trash"), ["x"])
        _ = await f.center.undo(decider: ScriptedDecider())
        XCTAssertEqual(f.files.text("to3/x"), "old")
        XCTAssertEqual(f.moves.count, 0)
        XCTAssertEqual(f.events, ["folders", "folders"])
    }

    func testPreparedComesAfterTheQuestionsAndBeforeAnyChange() async throws {
        let f = try CenterFixture()
        try f.files.write("new", "x")
        try f.files.write("old", "to3/x")
        let decider = ScriptedDecider([(.keepBoth, false)])
        var namesWhenPrepared: [String]?
        let request = TransferRequest(kind: .copy, sources: [f.url("x")], folder: f.url("to3"))
        _ = await f.center.transfer(request, decider: decider) {
            XCTAssertEqual(decider.conflicts.count, 1)
            // Lets anything already handed to the lane finish first.
            f.center.dispatchQueue(for: .volume(f.url("to3").volumeKey)).sync {}
            namesWhenPrepared = f.files.storedNames("to3")
        }
        XCTAssertEqual(namesWhenPrepared, ["x"])
        XCTAssertEqual(f.files.storedNames("to3"), ["x", "x 2"])
    }

    func testACancelFromPreparedChangesNothing() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        try f.files.temp.folder("to1")
        let center = f.center
        let request = TransferRequest(kind: .copy, sources: [f.url("a")], folder: f.url("to1"))
        let outcome = await within("ended") {
            await center.transfer(request, decider: ScriptedDecider()) { center.cancel(center.jobs[0].id) }
        }
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertEqual(f.files.storedNames("to1"), [])
        XCTAssertTrue(center.jobs.isEmpty)
    }

    func testBusyVolumes() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "slowA")
        try f.files.temp.folder("to1")
        let hold = Hold(expectation(description: "A runs"))
        f.center.hooks.beforeRun = { _ in hold.wait() }
        let a = f.copy(["slowA"], to: "to1")
        await fulfillment(of: [hold.reached], timeout: 30)
        XCTAssertTrue(f.center.isBusy(on: f.files.root))
        XCTAssertFalse(f.center.isBusy(on: URL(fileURLWithPath: "/Volumes/FNDTEST", isDirectory: true)))
        hold.release()
        _ = await within("A copied") { await a.value }
        XCTAssertFalse(f.center.isBusy(on: f.files.root))
    }

    // MARK: - Favourites and sort orders

    func testFavoritesAndSortOrdersFollowARenameAndComeBackOnUndo() async throws {
        let f = try CenterFixture()
        try f.files.write("x", "Projekt/sub/file")
        try f.files.write("y", "Alt/file")
        let bySize = SortOrder(key: .size, ascending: true)
        var favorites = Favorites(folders: [f.url("Projekt"), f.url("Alt")])
        var sorts = FolderSorts(downloads: URL(fileURLWithPath: "/nowhere"))
        sorts.set(bySize, for: f.url("Projekt/sub"))
        sorts.set(bySize, for: f.url("Alt"))
        sorts.set(bySize, for: f.url("Projekt 2"))  // an old entry of a folder that is gone
        f.center.onMoved = { favorites.move(from: $0, to: $1); sorts.move(from: $0, to: $1) }

        _ = await f.center.rename(f.url("Projekt"), to: "Projekt 2")
        XCTAssertEqual(favorites.folders.map(\.lastPathComponent), ["Projekt 2", "Alt"])
        XCTAssertEqual(sorts.order(for: f.url("Projekt 2/sub")), bySize)
        XCTAssertEqual(sorts.order(for: f.url("Projekt 2")), .byName)
        _ = await f.center.undo(decider: ScriptedDecider())
        XCTAssertEqual(favorites.folders.map(\.lastPathComponent), ["Projekt", "Alt"])
        XCTAssertEqual(sorts.order(for: f.url("Projekt/sub")), bySize)

        // Into the Trash and back: both stay with the old place all along.
        _ = await f.center.trash([f.url("Alt")], decider: ScriptedDecider())
        _ = await f.center.undo(decider: ScriptedDecider())
        XCTAssertEqual(f.files.text("Alt/file"), "y")
        XCTAssertEqual(favorites.folders.map(\.lastPathComponent), ["Projekt", "Alt"])
        XCTAssertEqual(sorts.order(for: f.url("Alt")), bySize)
    }
}
