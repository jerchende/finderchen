import CoreServices
import Foundation
import XCTest

@testable import FinderchenKit

final class TreeWatcherTests: XCTestCase {
    /// Collects the reports and fulfils an expectation once one of them meets a condition.
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [TreeChange] = []
        private var waiter: (condition: (TreeChange) -> Bool, reached: XCTestExpectation)?

        func add(_ change: TreeChange) {
            lock.lock()
            list.append(change)
            let reached = waiter.flatMap { $0.condition(change) ? $0.reached : nil }
            lock.unlock()
            reached?.fulfill()
        }

        var all: [TreeChange] { lock.lock(); defer { lock.unlock() }; return list }

        func expect(_ reached: XCTestExpectation, when condition: @escaping (TreeChange) -> Bool) {
            lock.lock()
            waiter = (condition, reached)
            let already = list.contains(where: condition)
            lock.unlock()
            if already { reached.fulfill() }
        }
    }

    private func make(_ temp: TempFolder, _ path: String) throws {
        let url = temp.url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    /// Creates the watcher off the main thread, as the model does.
    private func watch(_ root: URL, _ reports: Reports) -> TreeWatcher {
        let made = expectation(description: "watcher created")
        let box = Box()
        DispatchQueue.global().async {
            box.watcher = TreeWatcher(root: root) { reports.add($0) }
            made.fulfill()
        }
        wait(for: [made], timeout: 30)
        return box.watcher!
    }

    private final class Box: @unchecked Sendable {
        var watcher: TreeWatcher?
    }

    func testAChangeOnTheThirdLevelNamesItsFolder() throws {
        let temp = try TempFolder()
        let root = try temp.folder("start")
        try make(temp, "start/a/b/c/old.txt")
        let reports = Reports()
        let watcher = watch(root, reports)
        defer { watcher.stop() }

        let reached = expectation(description: "a/b/c reported")
        reached.assertForOverFulfill = false
        reports.expect(reached) { change in
            if case let .folders(locations) = change { return locations.contains("a/b/c") }
            return false
        }
        try make(temp, "start/a/b/c/new.txt")
        wait(for: [reached], timeout: 30)
        for change in reports.all {
            guard case let .folders(locations) = change else { continue }
            XCTAssertTrue(locations.allSatisfy { !$0.hasPrefix("/") && !$0.hasSuffix("/") }, "\(locations)")
            XCTAssertEqual(Set(locations).count, locations.count, "each folder once")
        }
    }

    func testRenamingTheStartFolderIsARootChange() throws {
        let temp = try TempFolder()
        let root = try temp.folder("start")
        try make(temp, "start/x.txt")
        let reports = Reports()
        let watcher = watch(root, reports)
        defer { watcher.stop() }

        let reached = expectation(description: "root changed")
        reached.assertForOverFulfill = false
        reports.expect(reached) { $0 == .rootChanged }
        try FileManager.default.moveItem(at: root, to: temp.url.appendingPathComponent("moved"))
        wait(for: [reached], timeout: 30)
    }

    func testEventsAreReadRelativeToTheStartFolder() {
        let root = [TreeWatcher.parts(of: "/Tmp/Start").map { $0.lowercased() },
                    TreeWatcher.parts(of: "/private/tmp/start").map { $0.lowercased() }]
        let none = FSEventStreamEventFlags(kFSEventStreamEventFlagNone)
        let mustScan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        XCTAssertEqual(
            TreeWatcher.change(
                for: [("/private/tmp/start/a/B/", none), ("/private/tmp/START", none), ("/private/tmp/start/a/B", none),
                      ("/private/tmp/other/x", none)],
                rootParts: root),
            .folders(["a/B", ""]))
        XCTAssertNil(TreeWatcher.change(for: [("/private/tmp/startx/a", none)], rootParts: root))
        XCTAssertNil(TreeWatcher.change(for: [("/private/tmp/other", mustScan)], rootParts: root))
        XCTAssertEqual(TreeWatcher.change(for: [("/private/tmp/start/a", mustScan)], rootParts: root), .rescan)
        XCTAssertEqual(TreeWatcher.change(for: [("/private", mustScan)], rootParts: root), .rescan)
        XCTAssertEqual(
            TreeWatcher.change(
                for: [("/", FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped))], rootParts: root),
            .rescan)
        XCTAssertEqual(
            TreeWatcher.change(
                for: [("/private/tmp/start/a", none),
                      ("/private/tmp/start", FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged))],
                rootParts: root),
            .rootChanged)
    }

    // MARK: - Lifetime of the callback

    private final class Token: @unchecked Sendable {
        func touch() {}
    }

    /// The callback must live as long as the watcher and be gone soon after it.
    private func assertCallbackLivesAsLongAsTheWatcher(_ folder: URL, line: UInt = #line) {
        weak var callback: Token?
        var watcher: TreeWatcher?
        do {
            let token = Token()
            callback = token
            watcher = TreeWatcher(root: folder) { _ in token.touch() }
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
}
