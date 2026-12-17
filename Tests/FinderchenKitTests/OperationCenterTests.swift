import Darwin
import XCTest

@testable import FinderchenKit

@MainActor
final class OperationCenterTests: XCTestCase {
    // MARK: - Progress

    /// With progress held back, the final value comes with the end. Cancel, pause and resume from that notice
    /// leave the job alone.
    func testAJobThatEndsCannotBeCancelledOrPaused() async throws {
        let f = try CenterFixture(progressInterval: 3600)
        for name in ["c1", "c2", "slow1", "slow2"] { try f.files.write(name, name) }
        try f.files.temp.folder("to1")
        try f.files.temp.folder("to2")
        var handled: Set<Int> = []
        var touched: [String] = []
        // Each job waits after its first value until that value was shown, so on any machine the later values,
        // the final one included, are held back until the end.
        let firstShown = DispatchSemaphore(value: 0)
        var shown: Set<Int> = []
        let offered = Log<Int>()
        f.center.hooks.progressOffered = { id, _ in
            offered.append(id)
            guard offered.items.filter({ $0 == id }).count == 1 else { return }
            if firstShown.wait(timeout: .now() + 30) == .timedOut { XCTFail("first value of \(id) never shown") }
        }
        f.onNotice = {
            for job in f.center.jobs where job.progress.totalItems > 0 && shown.insert(job.id).inserted {
                firstShown.signal()
            }
            let finished = f.center.jobs.filter {
                $0.progress.totalItems > 0 && $0.progress.items == $0.progress.totalItems
            }
            for job in finished {
                guard handled.insert(job.id).inserted else { continue }
                f.center.cancel(job.id)
                f.center.pause(job.id)
                f.center.resume(job.id)
                if let after = f.job(job.id), after.isCancelled || after.state == .paused {
                    touched.append("\(job.id)")
                }
            }
        }
        let onLane = await within("lane copy") { await f.copy(["c1", "c2"], to: "to1").value }
        let inQueue = await within("queued copy") { await f.copy(["slow1", "slow2"], to: "to2").value }
        let undone = await within("undo") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual([onLane, inQueue, undone ?? nil].map { $0?.isCancelled }, [false, false, false])
        XCTAssertEqual(handled, [1, 2, 3], "each ended with a final notice")
        XCTAssertEqual(touched, [])
        XCTAssertEqual(f.files.storedNames("to1").sorted(), ["c1", "c2"])
        XCTAssertEqual(f.files.storedNames("to2"), [])
    }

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
        // Halfway, the work waits until a throttled delivery has arrived, so at least one comes on any machine.
        let delivered = DispatchSemaphore(value: 0)
        f.onEveryChange {
            guard (f.job(1)?.progress.items ?? 0) >= 150 else { return false }
            delivered.signal()
            return true
        }
        let offered = Log<Int>()
        f.center.hooks.progressOffered = { _, progress in
            offered.append(progress.items)
            // Several values can carry 150 items (bytes of the next item); only the first one waits.
            let isFirst = progress.items == 150 && offered.items.filter { $0 == 150 }.count == 1
            if isFirst, delivered.wait(timeout: .now() + 30) == .timedOut {
                XCTFail("no throttled delivery came")
            }
        }
        let outcome = await f.copy(names, to: "to").value
        XCTAssertNil(outcome.failure)
        let seen = f.progressSeen.filter { $0.id == 1 }
        XCTAssertTrue(seen.contains { (150..<300).contains($0.progress.items) }, "a throttled delivery came")
        XCTAssertLessThan(seen.count, offered.items.count, "values were dropped")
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

    func testRenameBetweenTwoUnicodeFormsOfOneName() async throws {
        let f = try CenterFixture()
        let nfd = "Cafe\u{301}.txt"
        let nfc = "Caf\u{e9}.txt"
        f.files.rawFile(f.files.root.path + "/" + nfd, "x")
        let result = await f.center.rename(f.url(nfd), to: nfc)
        XCTAssertEqual(try result.get().lastPathComponent, nfc)
        XCTAssertEqual(f.files.storedNames("").filter { $0.hasPrefix("Caf") }.map { Array($0.utf8) }, [Array(nfc.utf8)])
        XCTAssertEqual(f.center.undoAction, .rename)
        XCTAssertEqual(f.events, ["moved", "folders"])
        let undone = await f.center.undo(decider: ScriptedDecider())
        XCTAssertNil(try XCTUnwrap(undone).failure)
        // Known gap in undo (Task 6): `UndoStep.moveBack` keeps the new place as a URL, whose path Foundation
        // gives decomposed, so undo renames the decomposed name onto itself. Strict: fails once that is fixed.
        XCTExpectFailure("undo of a rename between Unicode forms keeps the new form") {
            XCTAssertEqual(
                f.files.storedNames("").filter { $0.hasPrefix("Caf") }.map { Array($0.utf8) }, [Array(nfd.utf8)])
        }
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
        let decider = ScriptedDecider()
        let outcome = await f.center.trash(
            [f.url("a"), f.url("dir"), f.url("dir/inner"), f.url("a"), f.url("missing")], decider: decider)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(f.files.storedNames("Trash"), ["a", "dir"])
        XCTAssertEqual(outcome.trashed.map(\.lastPathComponent), ["a", "dir"])
        XCTAssertEqual(outcome.vanished.map(\.lastPathComponent), ["missing"], "gone already: no question")
        XCTAssertTrue(outcome.skipped.isEmpty && decider.failures.isEmpty)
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

    func testAnItemThatVanishesBeforeItsTurnIsNoQuestion() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a")
        try f.files.write("b", "b")
        let b = f.url("b")
        f.center.hooks.beforeRun = { _ in try? FileManager.default.removeItem(at: b) }
        let decider = ScriptedDecider()
        let outcome = await f.center.trash([f.url("a"), b], decider: decider)
        XCTAssertTrue(decider.failures.isEmpty)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.vanished.map(\.lastPathComponent), ["b"])
        XCTAssertEqual(outcome.trashed.map(\.lastPathComponent), ["a"])
        XCTAssertTrue(outcome.skipped.isEmpty)
    }

    func testWhatIsDeletedForGoodIsSaidAlsoAfterACancel() async throws {
        let f = try CenterFixture(trasher: FakeTrasher.unavailable)
        try f.files.write("a", "a")
        try f.files.write("b", "b")
        let all = await f.center.trash([f.url("a"), f.url("b")], decider: ScriptedDecider(allowsDeletion: true))
        XCTAssertEqual(all.deletedForGood.map(\.lastPathComponent), ["a", "b"])
        XCTAssertTrue(all.trashed.isEmpty)

        try f.files.write("c", "c")
        try f.files.write("i", "d/inner")
        XCTAssertEqual(lchflags(f.url("d/inner").path, UInt32(UF_IMMUTABLE)), 0)
        let cancelled = await f.center.trash(
            [f.url("c"), f.url("d")], decider: ScriptedDecider(allowsDeletion: true, onFailure: { _ in .cancel }))
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertEqual(cancelled.deletedForGood.map(\.lastPathComponent), ["c"])
        XCTAssertTrue(f.files.exists("d/inner"))
        XCTAssertEqual(lchflags(f.url("d/inner").path, 0), 0)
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
            f.center.dispatchQueue(for: .transfers(f.url("to3").volumeKey)).sync {}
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
