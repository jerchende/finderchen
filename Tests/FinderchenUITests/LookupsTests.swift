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
        let deadline = Date().addingTimeInterval(5)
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
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertTrue(results.all.isEmpty, "cancelled callers hear nothing")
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
        Thread.sleep(forTimeInterval: 0.2)
        lookups.request("key", work: { counter.bump(); return 2 }) { outcome in
            if case let .value(value) = outcome { results.add("second \(value)") }
        }
        // Only one extra lookup per key, however many callers come.
        lookups.request("key", work: { counter.bump(); return 3 }) { outcome in
            if case let .value(value) = outcome { results.add("third \(value)") }
        }
        wait { results.all.count == 3 }
        counter.gate.signal()
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(counter.count, 2)
        XCTAssertEqual(results.all.count, 3, "the late answer is ignored")
        XCTAssertEqual(Set(results.all.map { $0.split(separator: " ")[1] }).count, 1, "all got the same answer")
    }
}
