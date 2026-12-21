import Foundation
import XCTest
@testable import FinderchenKit

private func item(_ name: String, hidden: Bool = false, modified: TimeInterval = 0) -> FileItem {
    FileItem(
        name: name, displayName: name, kind: .file, isSymlink: false, isHidden: hidden,
        size: 1, modified: Date(timeIntervalSince1970: modified), fileID: UInt64(abs(name.hashValue % 1_000_000)))
}

/// Mutable folder contents, shared with the reader closures running on other threads.
private final class Content: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [FileItem]
    init(_ items: [FileItem] = []) { self.items = items }

    var value: [FileItem] {
        get { lock.lock(); defer { lock.unlock() }; return items }
        set { lock.lock(); items = newValue; lock.unlock() }
    }
}

private final class FakeWatcher: FolderWatching, @unchecked Sendable {
    let folder: URL
    let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var stops = 0

    init(folder: URL, onChange: @escaping @Sendable () -> Void) {
        self.folder = folder
        self.onChange = onChange
    }

    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return stops }
    func stop() { lock.lock(); stops += 1; lock.unlock() }
    func fire() { onChange() }
}

private final class WatcherLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [FakeWatcher] = []

    var created: [FakeWatcher] { lock.lock(); defer { lock.unlock() }; return list }

    var factory: FolderModel.WatcherFactory {
        { [self] folder, onChange in
            let watcher = FakeWatcher(folder: folder, onChange: onChange)
            lock.lock()
            list.append(watcher)
            lock.unlock()
            return watcher
        }
    }
}

/// A reader whose reads wait for the test to let them go and say when they have started.
private final class ScriptedReader: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var waiters: [Int: XCTestExpectation] = [:]
    let gates: [DispatchSemaphore]
    private let content: Content
    private let test: XCTestCase

    init(content: Content, reads: Int, test: XCTestCase) {
        self.content = content
        self.test = test
        gates = (0..<reads).map { _ in DispatchSemaphore(value: 0) }
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }

    /// Fulfilled once read number `index` (from 0) has started.
    func started(_ index: Int) -> XCTestExpectation {
        let expectation = test.expectation(description: "read \(index + 1) started")
        lock.lock()
        if reads > index { expectation.fulfill() } else { waiters[index] = expectation }
        lock.unlock()
        return expectation
    }

    func read(_ url: URL) throws -> [FileItem] {
        let snapshot = content.value
        lock.lock()
        let index = reads
        reads += 1
        let waiter = waiters.removeValue(forKey: index)
        lock.unlock()
        waiter?.fulfill()
        gates[index].wait()
        return snapshot
    }
}

@MainActor
private final class Probe {
    let model: FolderModel
    private(set) var changes: [FolderModel.Change] = []
    private var checks: [() -> Void] = []

    init(_ model: FolderModel) {
        self.model = model
        model.onChange = { [unowned self] change in
            changes.append(change)
            for check in checks { check() }
        }
    }

    func onEveryChange(_ check: @escaping () -> Void) { checks.append(check) }
}

@MainActor
final class FolderModelTests: XCTestCase {
    private let a = URL(fileURLWithPath: "/finderchen-fake/a", isDirectory: true)
    private let b = URL(fileURLWithPath: "/finderchen-fake/b", isDirectory: true)

    // MARK: - Helpers

    private func makeModel(
        delay: TimeInterval = 30, watchers: WatcherLog = WatcherLog(),
        reader: @escaping FolderModel.Reader
    ) -> (FolderModel, Probe) {
        let model = FolderModel(reader: reader, loadingDelay: delay, makeWatcher: watchers.factory)
        return (model, Probe(model))
    }

    private func makeRealModel() -> (FolderModel, Probe) {
        let model = FolderModel(reader: { try DirectoryReader.read($0) }, loadingDelay: 30, makeWatcher: { folder, onChange in
            DirectoryWatcher(folder: folder, onChange: onChange)
        })
        return (model, Probe(model))
    }

    private func wait(_ probe: Probe, timeout: TimeInterval = 15, for description: String = "condition",
                      file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool) {
        if condition() { return }
        let reached = expectation(description: description)
        reached.assertForOverFulfill = false
        probe.onEveryChange { if condition() { reached.fulfill() } }
        let result = XCTWaiter().wait(for: [reached], timeout: timeout)
        XCTAssertEqual(result, .completed, "timed out: \(description)", file: file, line: line)
    }

    /// The longest a reload by a file change can be held back after a load that took `loadTime`: the calm time of the
    /// model, with a margin. A fixed pause would be too short on a slow machine, where loads take longer and the calm
    /// time grows with them.
    private func calmTime(after loadTime: TimeInterval) -> TimeInterval {
        min(max(loadTime * FolderModel.calmFactor, FolderModel.calmRange.lowerBound), FolderModel.calmRange.upperBound) + 0.3
    }

    /// Waits the time `calmTime(after:)` names, on the main queue. For the pauses that are part of what is tested.
    private func lingerCalm(after loadTime: TimeInterval) {
        let passed = expectation(description: "calm time passed")
        DispatchQueue.main.asyncAfter(deadline: .now() + calmTime(after: loadTime)) { passed.fulfill() }
        wait(for: [passed], timeout: 30)
    }

    /// Opens `url` and says how long it took until the rows were there: an upper bound for the load duration
    /// the model holds, and so for its calm time.
    private func openAndTime(_ model: FolderModel, _ probe: Probe, _ url: URL, until condition: @escaping () -> Bool) -> TimeInterval {
        let start = ProcessInfo.processInfo.systemUptime
        model.open(url)
        wait(probe, for: "first rows", until: condition)
        return ProcessInfo.processInfo.systemUptime - start
    }

    /// Returns after everything queued on the main queue so far has run.
    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 15)
    }

    private func names(_ model: FolderModel) -> [String] { model.rows.map(\.name) }

    private func samePath(_ x: URL, _ y: URL) -> Bool {
        x.resolvingSymlinksInPathReal == y.resolvingSymlinksInPathReal
    }

    // MARK: - Loading

    func testStaleLoadIsDropped() {
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel { url in
            if url.lastPathComponent == "a" {
                gate.wait()
                return [item("fromA")]
            }
            return [item("fromB")]
        }
        model.open(a)
        model.open(b)
        wait(probe) { self.names(model) == ["fromB"] }
        XCTAssertEqual(model.deliveriesForTests, 1, "only B has answered")
        gate.signal()
        // The model counts an answer before it decides whether to use it, so with the count at 2, A's answer has
        // been dealt with: used, if the model were wrong, or dropped.
        // (No change of the model comes with it, so the probe cannot be used: look at the count as the queue runs.)
        let deadline = Date().addingTimeInterval(30)
        while model.deliveriesForTests < 2 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertEqual(model.deliveriesForTests, 2, "A's answer was dealt with")
        XCTAssertEqual(names(model), ["fromB"])
        XCTAssertEqual(model.folder, b)
    }

    func testOldRowsStayWhileLoading() {
        let content = Content([item("old")])
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel { url in
            if url.lastPathComponent == "b" { gate.wait() }
            return content.value
        }
        model.open(a)
        wait(probe) { model.folder == self.a && !model.rows.isEmpty }
        model.open(b)
        XCTAssertEqual(model.requestedFolder, b)
        XCTAssertEqual(model.folder, a)
        XCTAssertEqual(names(model), ["old"])
        XCTAssertEqual(model.state, .loaded)
        gate.signal()
        wait(probe) { model.folder == self.b }
    }

    func testLoadingIsReportedAfterTheDelay() {
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel(delay: 0.05) { url in
            if url.lastPathComponent == "b" { gate.wait() }
            return [item("x")]
        }
        model.open(a)
        wait(probe) { model.folder == self.a && !model.rows.isEmpty }
        model.open(b)
        wait(probe, for: "loading state") { model.state == .loading }
        XCTAssertEqual(model.folder, b)
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(probe.changes.last, .replaced)
        gate.signal()
        wait(probe) { model.state == .loaded && !model.rows.isEmpty }
        XCTAssertEqual(probe.changes.last, .updated)
    }

    func testReaderNeverRunsOnMainThread() {
        let flag = MainThreadFlag()
        let (model, probe) = makeModel { _ in
            flag.record(Thread.isMainThread)
            return [item("x")]
        }
        model.open(a)
        wait(probe) { !model.rows.isEmpty }
        let secondRead = expectation(description: "second read")
        flag.onRead(2) { secondRead.fulfill() }
        model.reload()
        wait(for: [secondRead], timeout: 15)
        XCTAssertFalse(flag.sawMain)
    }

    private final class MainThreadFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var main = false
        private var reads = 0
        private var hook: (Int, () -> Void)?
        func record(_ onMain: Bool) {
            lock.lock()
            main = main || onMain
            reads += 1
            let fire = hook.flatMap { reads >= $0.0 ? $0.1 : nil }
            lock.unlock()
            fire?()
        }
        func onRead(_ number: Int, _ action: @escaping () -> Void) { lock.lock(); hook = (number, action); lock.unlock() }
        var sawMain: Bool { lock.lock(); defer { lock.unlock() }; return main }
        var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
    }

    // MARK: - Reloading and external changes

    func testReloadKeepsSelectionAndFilter() throws {
        let temp = try TempFolder()
        for name in ["a1", "a2", "b1"] { try temp.file(name) }
        let (model, probe) = makeRealModel()
        model.open(temp.url)
        wait(probe) { model.totalCount == 3 }

        model.filter = "a"
        XCTAssertEqual(names(model), ["a1", "a2"])
        model.selection = ["a2"]

        try FileManager.default.removeItem(at: temp.url.appendingPathComponent("a1"))
        try temp.file("a3")
        try temp.file("c1")
        model.reload()
        wait(probe) { self.names(model) == ["a2", "a3"] }
        XCTAssertEqual(model.filter, "a")
        XCTAssertEqual(model.selection, ["a2"])
        XCTAssertEqual(model.totalCount, 4)

        try FileManager.default.removeItem(at: temp.url.appendingPathComponent("a2"))
        model.reload()
        wait(probe) { self.names(model) == ["a3"] }
        XCTAssertEqual(model.selection, [])
    }

    func testExternalChangeArrives() throws {
        let temp = try TempFolder()
        let (model, probe) = makeRealModel()
        model.open(temp.url)
        wait(probe) { self.samePath(model.folder, temp.url) && model.state == .loaded }
        let before = probe.changes.count

        try temp.file("new.txt")
        wait(probe, timeout: 15, for: "update from FSEvents") { self.names(model) == ["new.txt"] }
        XCTAssertEqual(Array(probe.changes[before...]), [.updated])
    }

    func testUnchangedReloadReportsNothing() {
        let content = Content([item("one")])
        let reader = ScriptedReader(content: content, reads: 4, test: self)
        reader.gates.forEach { $0.signal() }
        let (model, probe) = makeModel { try reader.read($0) }
        model.open(a)
        wait(probe) { self.names(model) == ["one"] }
        XCTAssertEqual(probe.changes, [.replaced])

        model.reload()
        wait(for: [reader.started(1)], timeout: 15)
        // The unchanged read is delivered before the changed one, so any report would show up.
        content.value = [item("one"), item("two")]
        model.reload()
        wait(probe) { self.names(model) == ["one", "two"] }
        XCTAssertEqual(probe.changes, [.replaced, .updated])
    }

    func testConstantChangesDoNotStarveUpdates() {
        let content = Content()
        let reader = ScriptedReader(content: content, reads: 3, test: self)
        let watchers = WatcherLog()
        let (model, probe) = makeModel(watchers: watchers) { try reader.read($0) }

        content.value = [item("v1")]
        model.open(a)
        wait(for: [reader.started(0)], timeout: 15)
        let watcher = watchers.created[0]
        for _ in 0..<50 { watcher.fire() }
        drainMainQueue()
        XCTAssertEqual(reader.count, 1, "changes during a read must not start more reads")

        // The first read finishes and shows its rows although changes keep coming.
        content.value = [item("v2")]
        reader.gates[0].signal()
        wait(probe) { self.names(model) == ["v1"] }
        wait(for: [reader.started(1)], timeout: 15)
        for _ in 0..<50 { watcher.fire() }
        drainMainQueue()
        XCTAssertEqual(reader.count, 2, "exactly one follow-up read is queued")

        content.value = [item("v3")]
        reader.gates[1].signal()
        wait(probe) { self.names(model) == ["v2"] }
        wait(for: [reader.started(2)], timeout: 15)
        reader.gates[2].signal()
        wait(probe) { self.names(model) == ["v3"] }
        drainMainQueue()
        XCTAssertEqual(reader.count, 3)
    }

    func testChangesOfAnOldWatcherAreIgnored() {
        let watchers = WatcherLog()
        let reads = MainThreadFlag()
        let (model, probe) = makeModel(watchers: watchers) { _ in
            reads.record(false)
            return [item("x")]
        }
        model.open(a)
        wait(probe) { !model.rows.isEmpty }
        let loadTime = openAndTime(model, probe, b) { model.folder == self.b }
        let readsBefore = reads.count
        let tokenBefore = model.loadToken
        watchers.created[0].fire()
        drainMainQueue()
        // A reload that was not ignored would start at once or after the calm time; both have passed then.
        XCTAssertEqual(model.loadToken, tokenBefore, "no load started at once")
        lingerCalm(after: loadTime)
        XCTAssertEqual(model.loadToken, tokenBefore, "none after the calm time")
        XCTAssertEqual(reads.count, readsBefore)
    }

    // MARK: - Vanished and unreadable folders

    func testVanishedFolderGoesUp() throws {
        let temp = try TempFolder()
        try temp.file("keep.txt")
        let child = try temp.folder("child")
        let deep = child.appendingPathComponent("deep", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)

        let (model, probe) = makeRealModel()
        model.open(deep)
        wait(probe) { self.samePath(model.folder, deep) && model.state == .loaded }

        try FileManager.default.removeItem(at: child)
        wait(probe, timeout: 15, for: "went up") { self.samePath(model.folder, temp.url) && model.state == .loaded }
        XCTAssertTrue(samePath(model.requestedFolder, temp.url))
        XCTAssertEqual(names(model), ["keep.txt"])
    }

    func testOpeningAMissingFolderGoesUp() throws {
        let temp = try TempFolder()
        try temp.file("keep.txt")
        let (model, probe) = makeRealModel()
        model.open(temp.url.appendingPathComponent("gone/deeper", isDirectory: true))
        wait(probe) { self.samePath(model.folder, temp.url) && model.state == .loaded }
        XCTAssertEqual(names(model), ["keep.txt"])
    }

    func testOpeningAMissingFolderWithAFallbackOpensTheFallbackOnce() throws {
        let temp = try TempFolder()
        let other = try temp.folder("other")
        try temp.file("other/here.txt")
        let fallbackChild = try temp.folder("other/child")
        let (model, probe) = makeRealModel()
        model.open(temp.url.appendingPathComponent("gone/deeper", isDirectory: true), orElse: fallbackChild)
        wait(probe) { self.samePath(model.folder, fallbackChild) && model.state == .loaded }
        // Only for that one opening: a folder that vanishes later goes up as always.
        try FileManager.default.removeItem(at: fallbackChild)
        wait(probe, for: "went up") { self.samePath(model.folder, other) && model.state == .loaded }
        XCTAssertEqual(names(model), ["here.txt"])
    }

    func testAFallbackIsNotUsedWhenTheFolderIsThere() throws {
        let temp = try TempFolder()
        let there = try temp.folder("there")
        let elsewhere = try temp.folder("elsewhere")
        let (model, probe) = makeRealModel()
        model.open(there, orElse: elsewhere)
        wait(probe) { self.samePath(model.folder, there) && model.state == .loaded }
        model.open(temp.url.appendingPathComponent("gone", isDirectory: true))
        wait(probe, for: "went up") { self.samePath(model.folder, temp.url) && model.state == .loaded }
    }

    func testVanishedFolderOpensTheParentWithTheSortOrderOfTheParent() throws {
        let temp = try TempFolder()
        try temp.file("a.txt", size: 10)
        try temp.file("b.txt", size: 9000)
        try temp.file("c.txt", size: 500)
        let (model, probe) = makeRealModel()
        let bySize = SortOrder(key: .size, ascending: false)
        let parent = temp.url
        model.sortFor = { folder in folder.resolvingSymlinksInPathReal == parent.resolvingSymlinksInPathReal ? bySize : .byName }
        model.open(temp.url.appendingPathComponent("gone", isDirectory: true))
        wait(probe) { self.samePath(model.folder, temp.url) && model.state == .loaded }
        XCTAssertEqual(model.sort, bySize)
        XCTAssertEqual(names(model), ["b.txt", "c.txt", "a.txt"])
    }

    func testNoPermission() throws {
        let temp = try TempFolder()
        let locked = try temp.folder("locked")
        try temp.file("locked/inside.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let (model, probe) = makeRealModel()
        model.open(locked)
        wait(probe) { model.state == .failed(.noPermission) }
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(model.totalCount, 0)
        XCTAssertTrue(samePath(model.folder, locked))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        model.reload()
        wait(probe) { model.state == .loaded && self.names(model) == ["inside.txt"] }
    }

    // MARK: - Filter, hidden files and sort

    func testFilterSelectsFirstMatch() {
        let content = Content([item("apple"), item("banana"), item("avocado")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { model.totalCount == 3 }

        model.filter = "av"
        XCTAssertEqual(names(model), ["avocado"])
        XCTAssertEqual(model.selection, ["avocado"])

        model.filter = "zzz"
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(model.selection, [])

        model.filter = "a"
        XCTAssertEqual(model.selection, ["apple"])
        model.filter = ""
        XCTAssertEqual(model.selection, ["apple"], "clearing the filter keeps the selection")
        XCTAssertEqual(model.rows.count, 3)
        XCTAssertEqual(probe.changes.last, .updated)
    }

    func testSelectionLeavesWhenTheFilterHidesIt() {
        let content = Content([item("apple"), item("banana")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { model.totalCount == 2 }
        model.selection = ["apple"]
        model.filter = "ban"
        XCTAssertEqual(model.selection, ["banana"])
        model.selection = ["banana"]
        model.filter = "banan"
        model.filter = "banana"
        XCTAssertEqual(model.selection, ["banana"])
    }

    func testOpenLeavesTheOldRowsUntouchedUntilTheNewOnesArrive() {
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel { url in
            if url.lastPathComponent == "b" { gate.wait() }
            return [item("apple"), item("banana")]
        }
        model.open(a)
        wait(probe) { model.totalCount == 2 }
        model.filter = "app"
        XCTAssertEqual(model.selection, ["apple"])
        let changesBefore = probe.changes

        model.open(b)
        XCTAssertEqual(model.filter, "")
        XCTAssertEqual(model.selection, [])
        XCTAssertEqual(names(model), ["apple"])
        XCTAssertEqual(model.folder, a)
        XCTAssertEqual(probe.changes, changesBefore, "open reports nothing")

        // Typed while opening: stored, applies to the new rows only.
        model.filter = "ban"
        model.showHidden = true
        XCTAssertEqual(names(model), ["apple"])
        XCTAssertEqual(model.selection, [])
        XCTAssertEqual(probe.changes, changesBefore)

        gate.signal()
        wait(probe) { model.folder == self.b }
        XCTAssertEqual(names(model), ["banana"])
        XCTAssertEqual(model.selection, ["banana"])
        XCTAssertEqual(model.totalCount, 2)
        XCTAssertEqual(probe.changes, changesBefore + [.replaced])
    }

    func testOpeningTheShownFolderKeepsRowsUntilTheFreshOnesAreThere() {
        let content = Content([item("one")])
        let reader = ScriptedReader(content: content, reads: 2, test: self)
        reader.gates[0].signal()
        let (model, probe) = makeModel { try reader.read($0) }
        model.open(a)
        wait(probe) { self.names(model) == ["one"] }
        let changesBefore = probe.changes

        content.value = [item("one"), item("two")]
        model.open(a)
        wait(for: [reader.started(1)], timeout: 15)
        XCTAssertEqual(names(model), ["one"])
        XCTAssertEqual(probe.changes, changesBefore)
        reader.gates[1].signal()
        wait(probe) { self.names(model) == ["one", "two"] }
        XCTAssertEqual(probe.changes.last, .updated)
    }

    func testOpenClearsFilterAndSelection() {
        let content = Content([item("apple"), item("banana")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { model.totalCount == 2 }
        model.filter = "app"
        model.open(b)
        XCTAssertEqual(model.filter, "")
        XCTAssertEqual(model.selection, [])
        wait(probe) { model.folder == self.b }
        XCTAssertEqual(model.rows.count, 2)
    }

    func testFilterTypedDuringALoadAppliesToTheArrivingRows() {
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel { url in
            if url.lastPathComponent == "b" {
                gate.wait()
                return [item("apple"), item("banana"), item("avocado")]
            }
            return [item("alpha"), item("beta")]
        }
        model.open(a)
        wait(probe) { model.totalCount == 2 }
        model.open(b)
        model.filter = "av"
        gate.signal()
        wait(probe) { model.folder == self.b }
        XCTAssertEqual(model.filter, "av")
        XCTAssertEqual(names(model), ["avocado"])
        XCTAssertEqual(model.selection, ["avocado"])
        XCTAssertEqual(model.totalCount, 3)
    }

    func testHiddenFilesAreExcludedFromTotal() {
        let content = Content([item("a"), item("b"), item(".hidden", hidden: true)])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { model.totalCount == 2 }
        XCTAssertEqual(names(model), ["a", "b"])

        model.filter = "a"
        XCTAssertEqual(model.totalCount, 2, "the filter does not change the total")

        model.showHidden = true
        wait(probe) { model.totalCount == 3 }
        model.showHidden = false
        wait(probe) { model.totalCount == 2 }
    }

    func testSortAndHiddenSettingChangedDuringALoadUseTheNewestValues() {
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel { _ in
            gate.wait()
            return [item("x", modified: 1), item("y", modified: 2), item("z", hidden: true, modified: 3)]
        }
        model.open(a, sort: .byName)
        model.sort = .newestFirst
        model.showHidden = true
        gate.signal()
        wait(probe) { model.totalCount == 3 }
        XCTAssertEqual(names(model), ["z", "y", "x"])
    }

    func testOpenSortAppliesToTheNewRowsOnly() {
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel { url in
            if url.lastPathComponent == "b" { gate.wait() }
            return [item("a", modified: 1), item("b", modified: 2)]
        }
        model.open(a)
        wait(probe) { model.totalCount == 2 }
        XCTAssertEqual(names(model), ["a", "b"])

        model.open(b, sort: .newestFirst)
        XCTAssertEqual(model.sort, .newestFirst)
        XCTAssertEqual(names(model), ["a", "b"], "old rows are not re-sorted")
        gate.signal()
        wait(probe) { model.folder == self.b }
        XCTAssertEqual(names(model), ["b", "a"])
    }

    func testChangingTheSortOrderResortsTheRows() {
        let content = Content([item("a", modified: 1), item("b", modified: 2)])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { model.totalCount == 2 }
        model.sort = .newestFirst
        wait(probe) { self.names(model) == ["b", "a"] }
        XCTAssertEqual(probe.changes.last, .updated)
    }

    // MARK: - Watchers

    func testSwitchingStopsTheOldWatcher() {
        let watchers = WatcherLog()
        let (model, probe) = makeModel(watchers: watchers) { _ in [item("x")] }
        model.open(a)
        wait(probe) { model.folder == self.a }
        model.open(b)
        wait(probe) { model.folder == self.b }
        XCTAssertEqual(watchers.created.count, 2)
        XCTAssertEqual(watchers.created[0].stopCount, 1)
        XCTAssertEqual(watchers.created[1].stopCount, 0)
        XCTAssertEqual(watchers.created[1].folder, b)
    }

    func testReleasingTheModelEndsTheWatcher() {
        let watchers = WatcherLog()
        let content = Content([item("x")])
        let reader = ScriptedReader(content: content, reads: 1, test: self)
        var model: FolderModel? = FolderModel(
            reader: { try reader.read($0) }, loadingDelay: 30, makeWatcher: watchers.factory)
        model?.open(a)
        wait(for: [reader.started(0)], timeout: 15)
        XCTAssertEqual(watchers.created.count, 1, "the watcher exists before the read starts")
        XCTAssertEqual(watchers.created[0].stopCount, 0)
        model = nil
        XCTAssertEqual(watchers.created[0].stopCount, 1)
        reader.gates[0].signal()
    }

    func testStoppingBeforeTheWatcherExistsLeavesNoWatcherBehind() {
        let watchers = WatcherLog()
        let reader = ScriptedReader(content: Content([item("x")]), reads: 1, test: self)
        var model: FolderModel? = FolderModel(
            reader: { try reader.read($0) }, loadingDelay: 30, makeWatcher: watchers.factory)
        model?.open(a)
        model = nil
        wait(for: [reader.started(0)], timeout: 15)
        // Whether or not the watcher got created before the stop, none may keep running.
        XCTAssertTrue(watchers.created.allSatisfy { $0.stopCount == 1 })
        reader.gates[0].signal()
    }

    // MARK: - Slow loads and calming

    func testFilterSetBeforeTheLoadingSwitchSelectsTheFirstMatchOnArrival() {
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel(delay: 0.05) { url in
            if url.lastPathComponent == "b" { gate.wait() }
            return [item("apple"), item("banana"), item("avocado")]
        }
        model.open(a)
        wait(probe) { model.totalCount == 3 }
        model.open(b)
        model.filter = "av"
        wait(probe, for: "loading state") { model.state == .loading }
        XCTAssertEqual(model.filter, "av")
        gate.signal()
        wait(probe) { model.state == .loaded && model.totalCount == 3 }
        XCTAssertEqual(names(model), ["avocado"])
        XCTAssertEqual(model.selection, ["avocado"])
    }

    func testFilterSetDuringTheLoadingStateSelectsTheFirstMatchOnArrival() {
        let gate = DispatchSemaphore(value: 0)
        let (model, probe) = makeModel(delay: 0.05) { url in
            if url.lastPathComponent == "b" { gate.wait() }
            return [item("apple"), item("banana"), item("avocado")]
        }
        model.open(a)
        wait(probe) { model.totalCount == 3 }
        model.open(b)
        wait(probe, for: "loading state") { model.state == .loading }
        model.filter = "ban"
        XCTAssertTrue(model.selection.isEmpty)
        gate.signal()
        wait(probe) { model.state == .loaded && model.totalCount == 3 }
        XCTAssertEqual(names(model), ["banana"])
        XCTAssertEqual(model.selection, ["banana"])
    }

    func testConstantChangesLoadAtMostEveryCalmInterval() {
        let content = Content([item("v0")])
        let reads = MainThreadFlag()
        let watchers = WatcherLog()
        let (model, probe) = makeModel(watchers: watchers) { _ in
            reads.record(false)
            return content.value
        }
        model.open(a)
        wait(probe) { self.names(model) == ["v0"] }
        let watcher = watchers.created[0]

        let finished = expectation(description: "changes done")
        let start = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global().async {
            for round in 1...100 {
                content.value = [item("v\(round)")]
                watcher.fire()
                usleep(10_000)
            }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 30)
        wait(probe, timeout: 15, for: "final state") { self.names(model) == ["v100"] }
        // One load per 0.2 s plus the first and the last. The changes take about 1 s, but several
        // times as long on a slow machine, so the limit follows the time that really passed.
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThanOrEqual(reads.count, Int(elapsed / 0.2) + 3)
        XCTAssertGreaterThan(reads.count, 2)
    }

    func testTheFirstChangeAfterAQuietPhaseLoadsAtOnce() {
        let content = Content([item("one")])
        let watchers = WatcherLog()
        let (model, probe) = makeModel(watchers: watchers) { _ in content.value }
        let loadTime = openAndTime(model, probe, a) { self.names(model) == ["one"] }
        // The quiet phase is what is tested: it has to be longer than the calm time, which follows the load time.
        lingerCalm(after: loadTime)
        content.value = [item("one"), item("two")]
        let tokenBefore = model.loadToken
        watchers.created[0].fire()
        drainMainQueue()
        // At once means: the load starts in the turn that brings the change, not after a calm timer.
        XCTAssertEqual(model.loadToken, tokenBefore + 1, "the load started at once")
        wait(probe, for: "immediate reload") { self.names(model) == ["one", "two"] }
    }

    func testTheUserReloadIsNeverDelayed() {
        let content = Content([item("one")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { self.names(model) == ["one"] }
        content.value = [item("two")]
        let tokenBefore = model.loadToken
        model.reload()
        // Never delayed means: the load starts inside the call, not after a calm timer.
        XCTAssertEqual(model.loadToken, tokenBefore + 1, "the load started at once")
        wait(probe, for: "reload") { self.names(model) == ["two"] }
    }

}

private extension URL {
    var resolvingSymlinksInPathReal: String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        return realpath(path, &buffer) == nil ? standardizedFileURL.path : String(cString: buffer)
    }
}

// MARK: - Selecting what an operation placed

extension FolderModelTests {
    func testNamesAreSelectedOnceTheyAreShown() {
        let content = Content([item("x")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { self.names(model) == ["x"] }
        model.selection = ["x"]
        model.select(whenShown: ["new", "other"])
        content.value = [item("x"), item("z")]
        model.reload()
        wait(probe) { self.names(model) == ["x", "z"] }
        XCTAssertEqual(model.selection, ["x"], "a load without any of the names leaves the wish waiting")
        content.value = [item("x"), item("new"), item("other")]
        model.reload()
        wait(probe, for: "selected") { model.selection == ["new", "other"] }
    }

    func testANameThatNeverAppearsIsGivenUp() {
        let content = Content([item("x")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { self.names(model) == ["x"] }
        model.select(whenShown: ["new", "ghost"])
        content.value = [item("x"), item("new")]
        model.reload()
        wait(probe, for: "the one that is there") { model.selection == ["new"] }
        model.selection = []
        // The wish has ended: a later load with the other name changes nothing.
        content.value = [item("x"), item("new"), item("ghost")]
        model.reload()
        wait(probe) { self.names(model) == ["ghost", "new", "x"] }
        XCTAssertEqual(model.selection, [])
    }

    func testALoadRunningAtTheCallNeedsAllNames() {
        let content = Content([item("x")])
        let reader = ScriptedReader(content: content, reads: 3, test: self)
        let (model, probe) = makeModel { try reader.read($0) }
        model.open(a)
        reader.gates[0].signal()
        wait(probe) { self.names(model) == ["x"] }
        content.value = [item("x"), item("n1")]
        model.reload()
        wait(for: [reader.started(1)], timeout: 15)
        model.select(whenShown: ["n1", "n2"])
        reader.gates[1].signal()
        wait(probe) { self.names(model) == ["n1", "x"] }
        XCTAssertEqual(model.selection, [], "started before the call and only part of the names")
        content.value = [item("x"), item("n1"), item("n2")]
        model.reload()
        reader.gates[2].signal()
        wait(probe, for: "selected") { model.selection == ["n1", "n2"] }
    }

    func testTypingInTheFilterDropsTheWish() {
        let content = Content([item("x")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { self.names(model) == ["x"] }
        model.select(whenShown: ["new"])
        model.filter = "n"
        content.value = [item("x"), item("new")]
        model.reload()
        wait(probe) { self.names(model) == ["new"] }
        model.filter = ""
        wait(probe) { self.names(model) == ["new", "x"] }
        XCTAssertEqual(model.selection, [], "typing in the filter ended the wish")
    }

    func testHiddenAndFilteredNamesDoNotBlock() {
        let content = Content([item("x")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { self.names(model) == ["x"] }
        model.filter = "e"
        model.select(whenShown: [".secret", "new", "xyz"])
        content.value = [item("x"), item(".secret", hidden: true), item("new"), item("xyz")]
        model.reload()
        wait(probe, for: "visible one selected") { model.selection == ["new"] }
    }

    func testTheUserSelectionDropsTheWish() {
        let content = Content([item("x")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { self.names(model) == ["x"] }
        model.select(whenShown: ["new"])
        model.selection = ["x"]
        content.value = [item("x"), item("new")]
        model.reload()
        wait(probe) { self.names(model) == ["new", "x"] }
        XCTAssertEqual(model.selection, ["x"])
    }

    /// Fix round 1, minor 6: a wish is withdrawn only by the one who made it; a later wish of someone else stays.
    func testWithdrawingTakesOnlyTheSameWish() {
        let content = Content([item("x")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { self.names(model) == ["x"] }
        model.select(whenShown: ["new"])
        model.withdrawSelectionWish(["other"])
        XCTAssertTrue(model.hasSelectionWish, "not the same wish")
        model.withdrawSelectionWish(["new"])
        XCTAssertFalse(model.hasSelectionWish)
    }

    func testChangingTheFolderDropsTheWish() {
        let content = Content([item("x")])
        let (model, probe) = makeModel { _ in content.value }
        model.open(a)
        wait(probe) { self.names(model) == ["x"] }
        model.select(whenShown: ["new"])
        content.value = [item("new")]
        model.open(b)
        wait(probe) { model.folder == self.b && self.names(model) == ["new"] }
        XCTAssertEqual(model.selection, [])
        content.value = [item("new"), item("y")]
        model.reload()
        wait(probe) { self.names(model) == ["new", "y"] }
        XCTAssertEqual(model.selection, [])
    }
}
