import XCTest
@testable import FinderchenUI

final class LookupsTests: XCTestCase {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        let gate = DispatchSemaphore(value: 0)
        func bump() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ text: String) { lock.lock(); items.append(text); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !condition() && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertTrue(condition(), "timed out")
    }

    func testCallersShareOneLookup() {
        let lookups = Lookups<Int>()
        let counter = Counter()
        let results = Results()
        for name in ["a", "b", "c"] {
            lookups.request("key", work: { counter.bump(); counter.gate.wait(); return 42 }) { outcome in
                if case let .value(value) = outcome { results.add("\(name)\(value)") }
            }
        }
        XCTAssertEqual(lookups.waitingCount("key"), 3)
        counter.gate.signal()
        wait { results.all.count == 3 }
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(lookups.waitingCount("key"), 0)
        // The next request starts a new lookup.
        lookups.request("key", work: { counter.bump(); return 1 }) { _ in results.add("again") }
        wait { results.all.contains("again") }
        XCTAssertEqual(counter.count, 2)
    }

    func testEachCallerHasItsOwnTimeoutAndLeavesTheList() {
        let lookups = Lookups<Int>()
        let counter = Counter()
        let results = Results()
        lookups.request("key", timeout: 0.1, work: { counter.gate.wait(); return 1 }) { outcome in
            if case .timedOut = outcome { results.add("short timed out") }
        }
        lookups.request("key", work: { 2 }) { outcome in
            if case let .value(value) = outcome { results.add("patient \(value)") }
        }
        wait { results.all == ["short timed out"] }
        XCTAssertEqual(lookups.waitingCount("key"), 1, "the caller that gave up is gone from the list")
        counter.gate.signal()
        wait { results.all.count == 2 }
        XCTAssertEqual(results.all.last, "patient 1")
    }

    func testCancelledCallersDoNotAccumulateBehindAHungLookup() {
        let lookups = Lookups<Int>()
        let counter = Counter()
        let results = Results()
        for _ in 0..<50 {
            let cancel = lookups.request("key", work: { counter.bump(); counter.gate.wait(); return 1 }) { _ in results.add("late") }
            cancel()
        }
        XCTAssertEqual(lookups.waitingCount("key"), 0)
        wait { counter.count == 1 }
        counter.gate.signal()
        // A probe for the same key: it joins the lookup while that runs and is answered when it ends, or
        // starts a lookup of its own if that has ended already. Either way, once it has been answered the
        // answer that cancelled callers must not hear has been given.
        lookups.request("key", work: { 2 }) { _ in results.add("probe") }
        wait { results.all.contains("probe") }
        XCTAssertEqual(results.all, ["probe"], "cancelled callers hear nothing")
    }
}

extension LookupsTests {
    func testAStaleLookupIsReplacedOnceAndItsLateAnswerIgnored() {
        let lookups = Lookups<Int>(staleAfter: 0.1)
        let counter = Counter()
        let results = Results()
        lookups.request("key", work: { counter.bump(); counter.gate.wait(); return 1 }) { outcome in
            if case let .value(value) = outcome { results.add("first \(value)") }
        }
        // The pause is what is tested: the first lookup must be older than `staleAfter`. A slow machine only
        // makes it older.
        Thread.sleep(forTimeInterval: 0.2)
        // Held until the third request is in: a worker that answers at once would end the run before it.
        let secondMayAnswer = DispatchSemaphore(value: 0)
        lookups.request("key", work: { counter.bump(); secondMayAnswer.wait(); return 2 }) { outcome in
            if case let .value(value) = outcome { results.add("second \(value)") }
        }
        // Only one extra lookup per key, however many callers come.
        lookups.request("key", work: { counter.bump(); return 3 }) { outcome in
            if case let .value(value) = outcome { results.add("third \(value)") }
        }
        secondMayAnswer.signal()
        wait { results.all.count == 3 }
        XCTAssertEqual(Set(results.all.map { $0.split(separator: " ")[1] }).count, 1, "all got the same answer")
        // A new run for the same key is open when the old answer comes: the old answer must not be taken for
        // its answer. (The second lookup has ended and taken its run out of the list by now.)
        let fourthMayAnswer = DispatchSemaphore(value: 0)
        lookups.request("key", work: { counter.bump(); fourthMayAnswer.wait(); return 4 }) { outcome in
            if case let .value(value) = outcome { results.add("fourth \(value)") }
        }
        counter.gate.signal()
        // Both runs that have been answered (the second and the stale first) have finished with their answers.
        wait { lookups.finishedForTests == 2 }
        XCTAssertEqual(counter.count, 3, "first, second and fourth; the third joined")
        XCTAssertEqual(results.all.count, 3, "the late answer is ignored, the fourth has not been answered")
        fourthMayAnswer.signal()
        wait { results.all.count == 4 }
        XCTAssertEqual(results.all.last, "fourth 4", "the fourth got its own answer")
    }
}
