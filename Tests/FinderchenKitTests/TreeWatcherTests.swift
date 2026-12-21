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
}
