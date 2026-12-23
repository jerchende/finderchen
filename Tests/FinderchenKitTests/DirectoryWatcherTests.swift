import CoreServices
import Foundation
import XCTest
@testable import FinderchenKit

final class DirectoryWatcherTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var handler: (() -> Void)?

        func hit() {
            lock.lock()
            value += 1
            let current = handler
            lock.unlock()
            current?()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func onNextHit(_ handler: @escaping () -> Void) {
            lock.lock()
            self.handler = handler
            lock.unlock()
        }
    }

    /// Waits until the next report arrives (fails after `timeout`).
    private func waitForReport(_ counter: Counter, timeout: TimeInterval = 30, _ trigger: () throws -> Void) throws {
        let reported = expectation(description: "reported")
        reported.assertForOverFulfill = false
        counter.onNextHit { reported.fulfill() }
        try trigger()
        wait(for: [reported], timeout: timeout)
    }

    func testReportsChangesDirectlyInTheFolder() throws {
        let temp = try TempFolder()
        let counter = Counter()
        let watcher = DirectoryWatcher(folder: temp.url) { counter.hit() }
        defer { watcher.stop() }
        try waitForReport(counter) { try temp.file("new.txt") }
    }

    func testIgnoresChangesInSubfolders() throws {
        let temp = try TempFolder()
        let sub = try temp.folder("sub")
        let counter = Counter()
        let watcher = DirectoryWatcher(folder: temp.url) { counter.hit() }
        defer { watcher.stop() }

        // Events of the set-up arrive before those of the markers; wait for two reports.
        try waitForReport(counter) { try temp.file("marker.txt") }
        try waitForReport(counter) { try temp.file("marker2.txt") }
        let before = counter.count

        try Data().write(to: sub.appendingPathComponent("inner.txt"))
        // No sign exists for "FSEvents has nothing to say": the watcher reports no paths, so a later marker file
        // cannot be told apart from this one. The time is a stretch of silence to watch; on a slow machine it
        // can only miss a wrong report, never fail the test.
        let silent = expectation(description: "no report")
        silent.isInverted = true
        counter.onNextHit { silent.fulfill() }
        wait(for: [silent], timeout: 0.8)
        XCTAssertEqual(counter.count, before)

        // The watcher still works afterwards.
        try waitForReport(counter) { try temp.file("direct.txt") }
    }

    func testStopIsIdempotentAndSilencesCallbacks() throws {
        let temp = try TempFolder()
        let counter = Counter()
        let watcher = DirectoryWatcher(folder: temp.url) { counter.hit() }
        watcher.stop()
        watcher.stop()
        // As above: nothing can be waited for when nothing is to come; the time only watches for a late report.
        let silent = expectation(description: "no report after stop")
        silent.isInverted = true
        counter.onNextHit { silent.fulfill() }
        try temp.file("late.txt")
        wait(for: [silent], timeout: 0.6)
        XCTAssertEqual(counter.count, 0)
    }

    func testReportsWhenTheFolderDisappears() throws {
        let temp = try TempFolder()
        let child = try temp.folder("child")
        let counter = Counter()
        let watcher = DirectoryWatcher(folder: child) { counter.hit() }
        defer { watcher.stop() }
        try waitForReport(counter) { try FileManager.default.removeItem(at: child) }
    }

    // MARK: - Decision

    func testRelevanceOfEvents() {
        let folder = ["/data/home"]
        let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let none: UInt32 = 0
        func relevant(_ path: String, _ flags: UInt32) -> Bool {
            DirectoryWatcher.isRelevant(eventPath: path, flags: flags, folderPaths: folder)
        }
        XCTAssertTrue(relevant("/data/home", none))
        XCTAssertTrue(relevant("/data/home/", none))
        XCTAssertFalse(relevant("/data/home/sub", none))
        XCTAssertFalse(relevant("/data/home/sub/deeper", rescan), "rescan of a subfolder")
        XCTAssertTrue(relevant("/data/home", rescan))
        XCTAssertTrue(relevant("/data", rescan), "rescan of an ancestor")
        XCTAssertTrue(relevant("/", rescan))
        XCTAssertFalse(relevant("/data/homework", rescan))
        XCTAssertTrue(relevant("/data/home/sub", UInt32(kFSEventStreamEventFlagUserDropped)))
        XCTAssertTrue(relevant("/elsewhere", UInt32(kFSEventStreamEventFlagKernelDropped)))
        XCTAssertTrue(relevant("/data/home", UInt32(kFSEventStreamEventFlagRootChanged)))
        XCTAssertFalse(relevant("/elsewhere", none))
    }

    func testStoppingRightAfterCreationIsHarmless() throws {
        let temp = try TempFolder()
        for _ in 0..<50 {
            DirectoryWatcher(folder: temp.url) {}.stop()
        }
    }

    // MARK: - Lifetime of the callback

    private final class Token: @unchecked Sendable {
        func touch() {}
    }

    /// The callback must live as long as the watcher and be gone soon after it.
    private func assertCallbackLivesAsLongAsTheWatcher(_ folder: URL, line: UInt = #line) {
        weak var callback: Token?
        var watcher: DirectoryWatcher?
        do {
            let token = Token()
            callback = token
            watcher = DirectoryWatcher(folder: folder) { token.touch() }
        }
        XCTAssertNotNil(callback, "freed while the watcher still refers to it", line: line)
        watcher?.stop()
        watcher = nil
        let deadline = Date(timeIntervalSinceNow: 3)
        while callback != nil, Date() < deadline { usleep(5_000) }
        XCTAssertNil(callback, "never freed", line: line)
    }

    func testCallbackLivesAsLongAsTheWatcher() throws {
        let temp = try TempFolder()
        for _ in 0..<5 { assertCallbackLivesAsLongAsTheWatcher(temp.url) }
    }

    /// The system refuses to watch such a path and closes descriptor 0 then: it must not be asked.
    func testAPathTooLongToWatchIsHarmless() throws {
        // Descriptor 0 is in use, whatever the test run was started with.
        let probe = open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(probe, 0)
        defer { if probe != 0 { close(probe) } }
        for path in [String(repeating: "/n", count: Int(PATH_MAX)), String(repeating: "/ä", count: 341)] {
            for _ in 0..<5 {
                assertCallbackLivesAsLongAsTheWatcher(URL(fileURLWithPath: path, isDirectory: true))
                XCTAssertNotEqual(fcntl(0, F_GETFD), -1, "descriptor 0 was closed")
            }
        }
    }

    func testWhichPathsCanBeWatched() {
        XCTAssertTrue(WatchablePath.isAccepted("/" + String(repeating: "n", count: 1022)))
        XCTAssertFalse(WatchablePath.isAccepted("/" + String(repeating: "n", count: 1023)))
        // 1023 bytes as written, more once decomposed.
        XCTAssertFalse(WatchablePath.isAccepted(String(repeating: "/ä", count: 341)))
        XCTAssertTrue(WatchablePath.isAccepted(String(repeating: "/ä", count: 255)))
    }
}
