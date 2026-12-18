import XCTest
@testable import FinderchenKit

/// A store that cannot write says so once, on the main thread, and never while everything works.
final class JSONStoreFailureTests: XCTestCase {
    /// Counts the reports and records the threads they came on.
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain: [Bool] = []
        private var codes: [Int32?] = []
        var causes: [Int32?] { lock.lock(); defer { lock.unlock() }; return codes }
        var count: Int { lock.lock(); defer { lock.unlock() }; return onMain.count }
        var allOnMain: Bool { lock.lock(); defer { lock.unlock() }; return onMain.allSatisfy { $0 } }
        func record(_ code: Int32? = nil) { lock.lock(); onMain.append(Thread.isMainThread); codes.append(code); lock.unlock() }
    }

    private func lockedFolder(_ temp: TempFolder) throws -> URL {
        let folder = try temp.folder("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        return folder
    }

    /// Lets the main queue run until `condition` holds or a deadline passes.
    private func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }

    /// Lets the main queue run what is on it. A report is put on the main queue before `flush` returns or a callback is
    /// set, so what is not on it by then does not come.
    private func settle() {
        var drained = false
        DispatchQueue.main.async { drained = true }
        wait { drained }
    }

    func testReadOnlyFolderReportsOnceOnTheMainThread() throws {
        let temp = try TempFolder()
        let store = JSONStore(file: try lockedFolder(temp).appendingPathComponent("store.json"), default: 1)
        let reports = Reports()
        store.onWriteFailure = { reports.record($0) }
        for number in 2...5 {
            store.value = number
            store.flush()
        }
        wait { reports.count >= 1 }
        settle()
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.allOnMain)
        XCTAssertEqual(reports.causes, [EACCES], "a folder without write permission")
        XCTAssertEqual(store.value, 5, "the value stays in memory")
    }

    func testWorkingStoreSaysNothing() throws {
        let temp = try TempFolder()
        let store = JSONStore(file: temp.url.appendingPathComponent("sub/store.json"), default: 1)
        let reports = Reports()
        store.onWriteFailure = { reports.record($0) }
        store.value = 2
        store.flush()
        settle()
        XCTAssertEqual(reports.count, 0)
    }

    func testDamagedFileSetAsideSaysNothing() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("store.json")
        try Data("{ not json".utf8).write(to: file)
        let store = JSONStore(file: file, default: 1)
        let reports = Reports()
        store.onWriteFailure = { reports.record($0) }
        store.value = 2
        store.flush()
        settle()
        XCTAssertEqual(reports.count, 0)
    }

    func testStoreThatNeverWritesReportsOnTheFirstChange() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("store.json")
        try Data("5".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        let store = JSONStore(file: file, default: 1)
        XCTAssertFalse(store.isWritable)
        let reports = Reports()
        store.onWriteFailure = { reports.record($0) }
        settle()
        XCTAssertEqual(reports.count, 0, "nothing is lost before something changes")
        store.value = 2
        store.value = 3
        store.flush()
        wait { reports.count >= 1 }
        settle()
        XCTAssertEqual(reports.count, 1)
    }

    func testLaterSuccessAndLaterFailureAreNotReportedAgain() throws {
        let temp = try TempFolder()
        let folder = try lockedFolder(temp)
        let store = JSONStore(file: folder.appendingPathComponent("store.json"), default: 1)
        let reports = Reports()
        store.onWriteFailure = { reports.record($0) }
        store.value = 2
        store.flush()
        wait { reports.count >= 1 }
        XCTAssertEqual(reports.count, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        store.value = 3
        store.flush()
        settle()
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("store.json"), encoding: .utf8), "3")

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        store.value = 4
        store.flush()
        settle()
        XCTAssertEqual(reports.count, 1, "one report per file and start")
    }

    func testFailureBeforeTheCallbackIsSetIsReportedWhenItIsSet() throws {
        let temp = try TempFolder()
        let store = JSONStore(file: try lockedFolder(temp).appendingPathComponent("store.json"), default: 1)
        store.value = 2
        store.flush()
        settle()
        let reports = Reports()
        store.onWriteFailure = { reports.record($0) }
        wait { reports.count >= 1 }
        settle()
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.allOnMain)
    }

    func testFailureThatWasOverBeforeTheCallbackIsSetSaysNothing() throws {
        let temp = try TempFolder()
        let folder = try lockedFolder(temp)
        let store = JSONStore(file: folder.appendingPathComponent("store.json"), default: 1)
        store.value = 2
        store.flush()
        settle()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        store.value = 3
        store.flush()
        let reports = Reports()
        store.onWriteFailure = { reports.record($0) }
        settle()
        XCTAssertEqual(reports.count, 0)
    }

    func testNoCauseWhenTheErrorHasNoWordsOfOurOwn() throws {
        let temp = try TempFolder()
        let blocker = temp.url.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let store = JSONStore(file: blocker.appendingPathComponent("store.json"), default: 1)
        let reports = Reports()
        store.onWriteFailure = { reports.record($0) }
        store.value = 2
        store.flush()
        wait { reports.count >= 1 }
        XCTAssertEqual(reports.count, 1)
        XCTAssertNotEqual(reports.causes.first ?? nil, EACCES)
    }
}
