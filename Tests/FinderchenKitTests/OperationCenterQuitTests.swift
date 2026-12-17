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
        let hold = Hold(expectation(description: "the kept copy runs"))
        f.center.hooks.beforeRun = { _ in hold.wait() }
        let kept = f.copy(["a.txt"], to: "to")
        await fulfillment(of: [hold.reached], timeout: 30)
        f.center.hooks.beforeRun = nil
        let keptID = try XCTUnwrap(f.center.jobs.first?.id)
        let other = f.copy(["slow.txt"], to: "too")
        await reach(f, "both jobs") { f.center.jobs.count == 2 }
        var returned = false
        let all = Task { @MainActor in
            await f.center.cancelAll(keeping: { $0.id == keptID })
            returned = true
        }
        await reach(f, "the other is cancelled") { f.center.jobs.count == 1 }
        XCTAssertEqual(f.center.jobs.first?.id, keptID)
        XCTAssertFalse(f.center.jobs.first?.isCancelled ?? true)
        XCTAssertFalse(returned, "it waits for the kept job")
        hold.release()
        _ = await within("cancel all") { await all.value }
        XCTAssertTrue(returned)
        let keptOutcome = await kept.value
        XCTAssertNil(keptOutcome.failure)
        XCTAssertEqual(f.files.storedNames("to"), ["a.txt"])
        XCTAssertEqual(f.files.storedNames("too"), [])
        _ = await other.value
    }
}
