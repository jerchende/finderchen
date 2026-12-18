import XCTest

@testable import FinderchenKit

/// What quitting asks of the center: which job runs in the queue, and cancelling all but some.
@MainActor
final class OperationCenterQuitTests: XCTestCase {
    func testAJobSaysWhetherItRunsInTheQueue() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a.txt")
        try f.files.write("s", "slow.txt")
        try f.files.temp.folder("to")
        try f.files.temp.folder("too")
        let hold = Hold(expectation(description: "the queued copy runs"))
        f.center.hooks.beforeRun = { _ in hold.wait() }
        let slow = f.copy(["slow.txt"], to: "to")
        await fulfillment(of: [hold.reached], timeout: 30)
        XCTAssertEqual(f.center.jobs.map(\.isQueued), [true])
        f.center.hooks.beforeRun = nil
        hold.release()
        _ = await within("slow copy") { await slow.value }
        let held = Hold(expectation(description: "the clone runs"))
        f.center.hooks.beforeRun = { _ in held.wait() }
        let clone = f.copy(["a.txt"], to: "too")
        await fulfillment(of: [held.reached], timeout: 30)
        XCTAssertEqual(f.center.jobs.map(\.isQueued), [false], "a clone runs on its volume's lane")
        f.center.hooks.beforeRun = nil
        held.release()
        _ = await within("clone") { await clone.value }
    }

    func testCancelAllCanKeepJobsAndStillWaitsForThem() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a.txt")
        try f.files.write("s", "slow.txt")
        try f.files.temp.folder("to")
        try f.files.temp.folder("too")
        // Both jobs wait at the hook, so the other one is certainly still there when `cancelAll` looks at it.
        // The kept job is the first to get there; the other one starts only after that.
        let hold = Hold(expectation(description: "the kept copy runs"))
        let otherHold = Hold(expectation(description: "the other copy runs"))
        let seen = Log<Int>()
        f.center.hooks.beforeRun = { id in
            seen.append(id)
            if seen.items.first == id { hold.wait() } else { otherHold.wait() }
        }
        let kept = f.copy(["a.txt"], to: "to")
        await fulfillment(of: [hold.reached], timeout: 30)
        let keptID = try XCTUnwrap(seen.items.first)
        let other = f.copy(["slow.txt"], to: "too")
        await fulfillment(of: [otherHold.reached], timeout: 30)
        f.center.hooks.beforeRun = nil
        var returned = false
        let all = Task { @MainActor in
            await f.center.cancelAll(keeping: { $0.id == keptID })
            returned = true
        }
        await reach(f, "the other is cancelled") { f.center.jobs.first { $0.id != keptID }?.isCancelled == true }
        XCTAssertFalse(f.center.jobs.first { $0.id == keptID }?.isCancelled ?? true)
        otherHold.release()
        await reach(f, "the other has ended") { f.center.jobs.count == 1 }
        XCTAssertEqual(f.center.jobs.first?.id, keptID)
        XCTAssertFalse(f.center.jobs.first?.isCancelled ?? true)
        XCTAssertFalse(returned, "it waits for the kept job")
        hold.release()
        _ = await within("cancel all") { await all.value }
        XCTAssertTrue(returned)
        let keptOutcome = await kept.value
        XCTAssertNil(keptOutcome.failure)
        XCTAssertEqual(f.files.storedNames("to"), ["a.txt"])
        XCTAssertEqual(f.files.storedNames("too"), [], "the cancelled job places nothing")
        _ = await other.value
    }

    func testAKeptJobThatIsPausedGoesOn() async throws {
        let f = try CenterFixture()
        try f.files.write("s", "slow.txt")
        try f.files.write("t", "slow2.txt")
        try f.files.temp.folder("to")
        try f.files.temp.folder("too")
        let hold = Hold(expectation(description: "the first queued copy runs"))
        f.center.hooks.beforeRun = { _ in hold.wait() }
        let first = f.copy(["slow.txt"], to: "to")
        await fulfillment(of: [hold.reached], timeout: 30)
        f.center.hooks.beforeRun = nil
        let firstID = try XCTUnwrap(f.center.jobs.first?.id)
        f.center.pause(firstID)
        // A second one waits in the queue behind the paused one.
        let second = f.copy(["slow2.txt"], to: "too")
        await reach(f, "both jobs") { f.center.jobs.count == 2 }
        let secondID = try XCTUnwrap(f.center.jobs.last?.id)
        f.center.pause(secondID)
        hold.release()
        let all = Task { @MainActor in await f.center.cancelAll(keeping: { _ in true }) }
        _ = await within("cancel all keeping both") { await all.value }
        // Bounded: without the fix the paused jobs never end.
        let firstOutcome = await within("first ended") { await first.value }
        XCTAssertNil(try XCTUnwrap(firstOutcome).failure)
        let secondOutcome = await within("second ended") { await second.value }
        XCTAssertNil(try XCTUnwrap(secondOutcome).failure)
        XCTAssertEqual(f.files.storedNames("to"), ["slow.txt"])
        XCTAssertEqual(f.files.storedNames("too"), ["slow2.txt"])
    }
}
