import Darwin
import Foundation
import XCTest

@testable import FinderchenKit

/// A watcher that never reports: for tests in which only the model's own calls may bring changes.
private final class SilentWatcher: FolderWatching {
    func stop() {}
}

/// Lets a test say what a tree watcher says, in place of one.
private final class TreeReports: @unchecked Sendable {
    private let lock = NSLock()
    private var receiver: (@Sendable (TreeChange) -> Void)?

    var receive: (@Sendable (TreeChange) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return receiver }
        set { lock.lock(); receiver = newValue; lock.unlock() }
    }

    func report(_ locations: [String]) { receive?(.folders(locations)) }
}

/// Reads the real tree and notes which folders were read; it can give the folders other file numbers.
private final class NotingReader: @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [String] = []
    private var change: ((FileItem) -> UInt64)?

    var read: [String] { lock.lock(); defer { lock.unlock() }; return folders }
    /// The number a listed folder gets instead of its own.
    var number: ((FileItem) -> UInt64)? {
        get { lock.lock(); defer { lock.unlock() }; return change }
        set { lock.lock(); change = newValue; lock.unlock() }
    }

    func forget() { lock.lock(); folders = []; lock.unlock() }

    func read(_ url: URL) throws -> [FileItem] {
        lock.lock()
        folders.append(url.lastPathComponent)
        let change = change
        lock.unlock()
        return try DirectoryReader.read(url).map { item in
            var item = item
            if item.kind == .folder, let change { item.fileID = change(item) }
            return item
        }
    }
}

/// Reads the real tree; a read of a folder of a given name can be held once, until the test lets it go.
private final class HoldingReader: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: (name: String, hold: Hold)?

    func hold(_ name: String, with hold: Hold) {
        lock.lock()
        armed = (name, hold)
        lock.unlock()
    }

    func read(_ url: URL) throws -> [FileItem] {
        lock.lock()
        let hold = armed.flatMap { $0.name == url.lastPathComponent ? $0.hold : nil }
        if hold != nil { armed = nil }
        lock.unlock()
        hold?.wait()
        return try DirectoryReader.read(url)
    }
}

/// A clock the test moves by hand, for the spacing of the scan's batches.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0

    var now: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return time }
        set { lock.lock(); time = newValue; lock.unlock() }
    }
}

/// Wraps the real tree watcher and counts how often it was really told to stop.
private final class StopCountingWatcher: FolderWatching, @unchecked Sendable {
    private let inner: FolderWatching
    private let log: Log<String>

    init(_ inner: FolderWatching, log: Log<String>) {
        self.inner = inner
        self.log = log
        log.append("created")
    }

    func stop() {
        log.append("stopped")
        inner.stop()
    }
}

@MainActor
private final class SearchProbe {
    private(set) var changes: [FolderModel.Change] = []
    private var checks: [(FolderModel.Change) -> Void] = []

    init(_ model: FolderModel) {
        model.onChange = { [unowned self] change in
            changes.append(change)
            for check in checks { check(change) }
        }
    }

    func onEveryChange(_ check: @escaping (FolderModel.Change) -> Void) { checks.append(check) }
}

@MainActor
final class SearchModelTests: XCTestCase {
    // MARK: - Helpers

    private func make(_ temp: TempFolder, _ path: String) throws {
        let url = temp.url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    /// Real folder watcher and real tree watcher unless `silent`.
    private func makeModel(
        silent: Bool = false, reports: TreeReports? = nil,
        reader: @escaping FolderModel.Reader = { try DirectoryReader.read($0) }
    ) -> (FolderModel, SearchProbe) {
        let model = FolderModel(
            reader: reader, loadingDelay: 30,
            makeWatcher: { folder, onChange in
                silent ? SilentWatcher() as FolderWatching : DirectoryWatcher(folder: folder, onChange: onChange)
            },
            makeTreeWatcher: { root, onChange in
                reports?.receive = onChange
                return silent ? SilentWatcher() as FolderWatching : TreeWatcher(root: root, onChange: onChange)
            })
        return (model, SearchProbe(model))
    }

    private func wait(
        _ probe: SearchProbe, _ model: FolderModel, for description: String = "condition", timeout: TimeInterval = 30,
        file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        if condition() { return }
        let reached = expectation(description: description)
        reached.assertForOverFulfill = false
        probe.onEveryChange { _ in if condition() { reached.fulfill() } }
        let result = XCTWaiter().wait(for: [reached], timeout: timeout)
        XCTAssertEqual(result, .completed, "timed out: \(description)", file: file, line: line)
    }

    private func open(_ model: FolderModel, _ probe: SearchProbe, _ url: URL) {
        model.open(url)
        wait(probe, model, for: "folder loaded") {
            model.state == .loaded && model.folder.isSamePlace(as: url) && !model.rows.isEmpty
        }
    }

    private func searchAndWait(_ model: FolderModel, _ probe: SearchProbe, _ text: String) {
        model.search(for: text)
        wait(probe, model, for: "search finished") { model.searchState?.phase == .finished }
    }

    private func keys(_ model: FolderModel) -> [String] { model.rows.map(\.key) }

    /// Ends the search and waits until no scan and no watcher of it is left.
    private func finish(_ model: FolderModel, file: StaticString = #filePath, line: UInt = #line) {
        model.endSearch()
        settle(model, file: file, line: line)
    }

    /// Waits until every scan and reconcile has returned. They report nothing to the model, so the run loop turns
    /// until the count is 0 or the deadline passed.
    private func settle(_ model: FolderModel, file: StaticString = #filePath, line: UInt = #line) {
        awaitScans(model, file: file, line: line)
        XCTAssertEqual(model.liveWatchersForTests, 0, "watchers left", file: file, line: line)
    }

    /// Waits, turning the run loop, until every scan and reconcile has returned; the search may go on.
    private func awaitScans(_ model: FolderModel, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(30)
        while model.liveScansForTests > 0 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(model.liveScansForTests, 0, "scans left", file: file, line: line)
    }

    private func real(_ url: URL) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        return realpath(url.path, &buffer) == nil ? url.standardizedFileURL.path : String(cString: buffer)
    }

    /// Waits on the main thread, without turning the run loop, until every scan has returned: what they sent to the
    /// main queue is then queued but not yet applied.
    private func awaitScansWithoutApplying(_ model: FolderModel) {
        let deadline = Date().addingTimeInterval(30)
        while model.liveScansForTests > 0 && Date() < deadline { usleep(1_000) }
        XCTAssertEqual(model.liveScansForTests, 0, "the scan returned")
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 30)
    }

    // MARK: - Entering and ending

    func testEnterAndEndKeepTheFolderSelection() throws {
        let temp = try TempFolder()
        for path in ["xy.txt", "ay.txt", "b.txt", "sub/hit-x.txt"] { try make(temp, path) }
        let (model, probe) = makeModel()
        open(model, probe, temp.url)
        model.filter = "y"
        XCTAssertEqual(model.rows.map(\.name), ["ay.txt", "xy.txt"])
        model.selection = ["xy.txt"]

        model.search(for: "hit")
        XCTAssertEqual(model.filter, "")
        XCTAssertEqual(probe.changes.last, .replaced)
        XCTAssertEqual(model.rows, [])
        XCTAssertEqual(model.selection, [])
        XCTAssertEqual(model.searchState?.text, "hit")
        XCTAssertEqual(model.searchState?.phase, .starting)
        wait(probe, model, for: "hits") { model.searchState?.phase == .finished }
        XCTAssertEqual(keys(model), ["sub/hit-x.txt"])
        XCTAssertEqual(model.searchState?.hits, 1)
        XCTAssertTrue(model.folder.isSamePlace(as: temp.url), "the start folder stays the folder")
        model.selection = ["sub/hit-x.txt"]

        model.endSearch()
        XCTAssertEqual(probe.changes.last, .replaced)
        XCTAssertNil(model.searchState)
        XCTAssertEqual(model.rows.map(\.name), ["sub", "ay.txt", "b.txt", "xy.txt"])
        XCTAssertEqual(model.selection, ["xy.txt"])
        finish(model)
    }

    func testQuickTypingStartsOneScan() throws {
        let temp = try TempFolder()
        for path in ["abc-1.txt", "abcd.txt", "sub/abc-2.txt", "other.txt"] { try make(temp, path) }
        let reader = HoldingReader()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)

        model.search(for: "a")
        model.search(for: "ab")
        model.search(for: "abc")
        wait(probe, model, for: "hits of abc") { model.searchState?.phase == .finished }
        XCTAssertEqual(keys(model), ["abc-1.txt", "sub/abc-2.txt", "abcd.txt"])
        XCTAssertEqual(model.scansStartedForTests, 1)

        // The hits of the previous text stay until the new text's scan delivers.
        let old = model.rows
        let reached = expectation(description: "the new scan reads")
        let hold = Hold(reached)
        reader.hold(temp.url.lastPathComponent, with: hold)
        model.search(for: "abcd")
        XCTAssertEqual(model.rows, old)
        XCTAssertEqual(model.searchState?.text, "abcd")
        XCTAssertEqual(model.searchState?.phase, .starting)
        wait(for: [reached], timeout: 30)
        drainMainQueue()
        XCTAssertEqual(model.rows, old)
        hold.release()
        wait(probe, model, for: "hits of abcd") { self.keys(model) == ["abcd.txt"] }
        wait(probe, model, for: "finished") { model.searchState?.phase == .finished }
        XCTAssertEqual(model.scansStartedForTests, 2)
        finish(model)
    }

    func testHitsArriveSortedAndKeepTheSelection() throws {
        let temp = try TempFolder()
        try make(temp, "hit-root.txt")
        for index in 0..<10 {
            try make(temp, "f\(index)/hit-\(index)-a.txt")
            try make(temp, "f\(index)/sub/hit-\(index)-b.txt")
        }
        let reader = HoldingReader()
        let (model, probe) = makeModel { try reader.read($0) }
        open(model, probe, temp.url)
        var updates = 0
        probe.onEveryChange { change in
            guard change == .updated else { return }
            updates += 1
            XCTAssertEqual(self.keys(model), sorted(model.rows, by: model.sort).map(\.key), "sorted at every update")
        }
        let reached = expectation(description: "scan holds in f5")
        let hold = Hold(reached)
        reader.hold("f5", with: hold)

        model.search(for: "hit")
        wait(for: [reached], timeout: 30)
        wait(probe, model, for: "first hit") { self.keys(model).contains("hit-root.txt") }
        model.selection = ["hit-root.txt"]
        hold.release()
        wait(probe, model, for: "all hits") { model.searchState?.phase == .finished && model.rows.count == 21 }
        XCTAssertEqual(model.selection, ["hit-root.txt"])
        XCTAssertGreaterThanOrEqual(updates, 2)

        for order in [FinderchenKit.SortOrder(key: .name, ascending: false), FinderchenKit.SortOrder(key: .location, ascending: true)] {
            model.sort = order
            wait(probe, model, for: "resorted by \(order)") {
                self.keys(model) == sorted(model.rows, by: order).map(\.key) && self.keys(model).first != nil
            }
            XCTAssertEqual(keys(model), sorted(model.rows, by: order).map(\.key))
            XCTAssertEqual(model.selection, ["hit-root.txt"])
        }
        XCTAssertEqual(keys(model).first, "hit-root.txt", "location \"\" first")
        finish(model)
    }

    func testEndingTheSearchBringsBackTheFolderOrder() throws {
        let temp = try TempFolder()
        for path in ["a-hit.txt", "b-hit.txt"] { try make(temp, path) }
        let (model, probe) = makeModel(silent: true)
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        model.sort = FinderchenKit.SortOrder(key: .location, ascending: false)
        model.endSearch()
        XCTAssertEqual(model.sort, .byName, "a click on a header while searching is not the folder's order")
        XCTAssertEqual(model.rows.map(\.name), ["a-hit.txt", "b-hit.txt"])
        finish(model)
    }

    // MARK: - Following changes

    /// Review Focus 5: the list follows what happens on disk, through the real tree watcher.
    func testChangesOnDiskAreFollowed() throws {
        let temp = try TempFolder()
        for path in ["hit-gone.txt", "a/hit-a.txt", "m/hit-m1.txt", "m/n/hit-m2.txt", "r/hit-r.txt", "a/b/c/keep.txt"] {
            try make(temp, path)
        }
        let (model, probe) = makeModel()
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        XCTAssertEqual(
            Set(keys(model)), ["hit-gone.txt", "a/hit-a.txt", "m/hit-m1.txt", "m/n/hit-m2.txt", "r/hit-r.txt"])

        try FileManager.default.removeItem(at: temp.url.appendingPathComponent("hit-gone.txt"))
        wait(probe, model, for: "deleted hit leaves") { !self.keys(model).contains("hit-gone.txt") }

        try make(temp, "a/b/c/hit-new.txt")
        wait(probe, model, for: "new hit on the third level") { self.keys(model).contains("a/b/c/hit-new.txt") }
        XCTAssertEqual(model.rows.first { $0.name == "hit-new.txt" }?.location, "a/b/c")

        try FileManager.default.moveItem(at: temp.url.appendingPathComponent("m"), to: temp.url.appendingPathComponent("m2"))
        wait(probe, model, for: "renamed folder takes its hits along") {
            let keys = Set(self.keys(model))
            return keys.isSuperset(of: ["m2/hit-m1.txt", "m2/n/hit-m2.txt"]) && !keys.contains("m/hit-m1.txt")
                && !keys.contains("m/n/hit-m2.txt")
        }

        let oldID = try XCTUnwrap(model.rows.first { $0.key == "r/hit-r.txt" }).fileID
        let replacement = temp.url.appendingPathComponent("r/replacement")
        try Data([1]).write(to: replacement)
        XCTAssertEqual(rename(replacement.path, temp.url.appendingPathComponent("r/hit-r.txt").path), 0)
        wait(probe, model, for: "replaced hit has the new file's ID") {
            model.rows.first { $0.key == "r/hit-r.txt" }.map { $0.fileID != oldID } ?? false
        }
        XCTAssertEqual(keys(model), sorted(model.rows, by: model.sort).map(\.key))
        XCTAssertEqual(Set(keys(model)).count, model.rows.count, "each key once")
        finish(model)
    }

    func testOwnChangesAreReconciledAtOnce() throws {
        let temp = try TempFolder()
        try make(temp, "a/hit-1.txt")
        let (model, probe) = makeModel(silent: true)
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        let a = temp.url.appendingPathComponent("a", isDirectory: true)

        try make(temp, "a/hit-2.txt")
        try make(temp, "a/new/hit-3.txt")
        try FileManager.default.removeItem(at: a.appendingPathComponent("hit-1.txt"))
        model.searchFoldersChanged([a])
        wait(probe, model, for: "own change shown") { self.keys(model) == ["a/hit-2.txt", "a/new/hit-3.txt"] }

        try make(temp, "hit-top.txt")
        model.searchFoldersChanged([temp.url])
        wait(probe, model, for: "change in the start folder") { self.keys(model).contains("hit-top.txt") }
        finish(model)
    }

    func testRenamedHitThatNoLongerMatchesLeaves() throws {
        let temp = try TempFolder()
        for path in ["a/hit-1.txt", "a/hit-2.txt"] { try make(temp, path) }
        let (model, probe) = makeModel()
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        model.selection = ["a/hit-1.txt"]
        let a = temp.url.appendingPathComponent("a", isDirectory: true)
        try FileManager.default.moveItem(at: a.appendingPathComponent("hit-1.txt"), to: a.appendingPathComponent("other.txt"))
        model.searchFoldersChanged([a])
        wait(probe, model, for: "renamed hit left") { self.keys(model) == ["a/hit-2.txt"] }
        XCTAssertEqual(model.selection, [], "a hit that left is no longer selected")
        XCTAssertEqual(model.searchState?.hits, 1)
        finish(model)
    }

    func testHiddenToggleAndReloadSearchAgain() throws {
        let temp = try TempFolder()
        for path in ["hit-1.txt", ".hit-hidden.txt", ".h/hit-inner.txt"] { try make(temp, path) }
        // No watcher reports anything: only the hidden setting and the reload may bring the changes.
        let (model, probe) = makeModel(silent: true)
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        XCTAssertEqual(keys(model), ["hit-1.txt"])
        model.selection = ["hit-1.txt"]

        model.showHidden = true
        wait(probe, model, for: "hidden hits") {
            Set(self.keys(model)) == ["hit-1.txt", ".hit-hidden.txt", ".h/hit-inner.txt"]
        }
        XCTAssertEqual(model.selection, ["hit-1.txt"])
        model.showHidden = false
        wait(probe, model, for: "hidden hits gone") { self.keys(model) == ["hit-1.txt"] }

        try make(temp, "hit-2.txt")
        model.reload()
        XCTAssertEqual(model.searchState?.phase, .starting)
        XCTAssertEqual(probe.changes.last, .state, "searching again is reported")
        wait(probe, model, for: "reload searched again") { self.keys(model) == ["hit-1.txt", "hit-2.txt"] }
        XCTAssertEqual(model.selection, ["hit-1.txt"])
        finish(model)
    }

    func testRootGoneEndsTheSearch() throws {
        let temp = try TempFolder()
        try make(temp, "start/hit.txt")
        try make(temp, "beside.txt")
        let start = temp.url.appendingPathComponent("start", isDirectory: true)
        let (model, probe) = makeModel()
        open(model, probe, start)
        searchAndWait(model, probe, "hit")

        try FileManager.default.removeItem(at: start)
        wait(probe, model, for: "the folder above is shown") {
            model.searchState == nil && self.real(model.folder) == self.real(temp.url) && model.state == .loaded
        }
        XCTAssertEqual(model.rows.map(\.name), ["beside.txt"])
        settle(model)
    }

    /// Ending the search by opening another folder lets nothing of it through: the scan held in a read delivers no
    /// hit once released, and its watcher is stopped.
    func testOpeningAnotherFolderEndsTheSearch() throws {
        let temp = try TempFolder()
        for path in ["start/hit-0.txt", "start/f/hit-1.txt", "other/x.txt"] { try make(temp, path) }
        let reader = HoldingReader()
        let (model, probe) = makeModel { try reader.read($0) }
        open(model, probe, temp.url.appendingPathComponent("start", isDirectory: true))
        let reached = expectation(description: "scan holds in f")
        let hold = Hold(reached)
        reader.hold("f", with: hold)
        model.search(for: "hit")
        wait(for: [reached], timeout: 30)
        XCTAssertEqual(model.liveWatchersForTests, 1)

        let other = temp.url.appendingPathComponent("other", isDirectory: true)
        model.open(other)
        XCTAssertNil(model.searchState)
        XCTAssertEqual(model.liveWatchersForTests, 0, "the tree watcher stopped with the search")
        wait(probe, model, for: "other folder") { model.folder.isSamePlace(as: other) && model.rows.map(\.name) == ["x.txt"] }
        let changes = probe.changes.count
        hold.release()
        settle(model)
        drainMainQueue()
        XCTAssertEqual(probe.changes.count, changes, "nothing arrived after the search ended")
        XCTAssertEqual(model.rows.map(\.name), ["x.txt"])
        XCTAssertNil(model.searchState)
    }

    func testNothingRunsWithoutASearch() throws {
        let temp = try TempFolder()
        try make(temp, "sub/hit.txt")
        let watchers = Log<String>()
        let model = FolderModel(
            reader: { try DirectoryReader.read($0) }, loadingDelay: 30,
            makeWatcher: { folder, onChange in DirectoryWatcher(folder: folder, onChange: onChange) },
            makeTreeWatcher: { root, onChange in
                StopCountingWatcher(TreeWatcher(root: root, onChange: onChange), log: watchers)
            })
        let probe = SearchProbe(model)
        open(model, probe, temp.url)
        XCTAssertEqual(model.scansStartedForTests, 0)
        XCTAssertEqual(model.liveScansForTests, 0)
        XCTAssertEqual(model.liveWatchersForTests, 0)

        XCTAssertEqual(watchers.items, [])
        searchAndWait(model, probe, "hit")
        XCTAssertEqual(model.liveWatchersForTests, 1)
        XCTAssertEqual(watchers.items, ["created"])
        model.endSearch()
        XCTAssertEqual(model.liveWatchersForTests, 0)
        XCTAssertEqual(watchers.items, ["created", "stopped"], "the tree watcher itself was told to stop")
        settle(model)
        XCTAssertEqual(model.scansStartedForTests, 1)
    }

    // MARK: - Fix round 1

    /// A searched folder replaced by a link: reading it again follows no link, also not into the link's subfolders.
    func testALinkThatReplacedASearchedFolderIsNotFollowed() throws {
        let temp = try TempFolder()
        let outside = try TempFolder()
        for path in ["a/hit-a.txt", "b/hit-b.txt"] { try make(temp, path) }
        try make(outside, "hit-out.txt")
        try make(outside, "deep/hit-deep.txt")
        let (model, probe) = makeModel(silent: true)
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        XCTAssertEqual(keys(model), ["a/hit-a.txt", "b/hit-b.txt"])
        probe.onEveryChange { _ in
            XCTAssertFalse(self.keys(model).contains { $0.contains("hit-out") || $0.contains("hit-deep") }, "\(self.keys(model))")
        }

        let a = temp.url.appendingPathComponent("a", isDirectory: true)
        try FileManager.default.removeItem(at: a)
        try FileManager.default.createSymbolicLink(at: a, withDestinationURL: outside.url)
        model.searchFoldersChanged([a])
        wait(probe, model, for: "the folder's hits left") { !self.keys(model).contains("a/hit-a.txt") }
        model.searchFoldersChanged([temp.url, a])
        awaitScans(model)
        drainMainQueue()
        XCTAssertEqual(keys(model), ["b/hit-b.txt"])
        finish(model)
    }

    /// Review finding 2, path (b): hits carried into a search again are sorted into the order chosen meanwhile.
    func testCarriedHitsTakeTheNewOrder() throws {
        let temp = try TempFolder()
        for path in ["hit-r.txt", "s1/hit-a.txt", "s2/hit-b.txt", "s3/hit-c.txt", "d/e/x.txt"] { try make(temp, path) }
        let reader = HoldingReader()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        XCTAssertEqual(keys(model), ["s1/hit-a.txt", "s2/hit-b.txt", "s3/hit-c.txt", "hit-r.txt"])
        probe.onEveryChange { change in
            guard change == .updated else { return }
            XCTAssertEqual(self.keys(model), sorted(model.rows, by: model.sort).map(\.key), "sorted at every update")
        }

        // Unseen by the silent watcher: the search again finds it in its first folder, so its first update merges into
        // the carried hits while those of the other folders still wait for their read.
        try make(temp, "hit-z.txt")
        let reached = expectation(description: "the search again holds in e")
        let hold = Hold(reached)
        reader.hold("e", with: hold)
        model.search(for: "hitx")
        let descending = FinderchenKit.SortOrder(key: .name, ascending: false)
        model.sort = descending
        model.search(for: "hit")
        wait(for: [reached], timeout: 30)
        wait(probe, model, for: "carried hits shown again") { model.searchState?.phase == .searching }
        drainMainQueue()
        hold.release()
        wait(probe, model, for: "finished") { model.searchState?.phase == .finished }
        XCTAssertEqual(keys(model), ["hit-z.txt", "hit-r.txt", "s3/hit-c.txt", "s2/hit-b.txt", "s1/hit-a.txt"])
        finish(model)
    }

    /// Review finding 3: the window's own change in a folder already read shows while the scan is still running.
    func testOwnChangesShowWhileTheScanRuns() throws {
        let temp = try TempFolder()
        for path in ["hit-root.txt", "s1/hit-1.txt", "d1/e1/f1/x.txt"] { try make(temp, path) }
        let reader = HoldingReader()
        let clock = ManualClock()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        model.searchNow = { clock.now }
        open(model, probe, temp.url)

        let first = expectation(description: "the scan holds in e1")
        let firstHold = Hold(first)
        reader.hold("e1", with: firstHold)
        model.search(for: "hit")
        wait(for: [first], timeout: 30)
        try make(temp, "s1/hit-2.txt")
        model.searchFoldersChanged([temp.url.appendingPathComponent("s1", isDirectory: true)])
        // The scan's next batch is due: breadth first, s1 was read before e1, f1 comes after it.
        clock.now = 1
        let second = expectation(description: "the scan holds in f1")
        let secondHold = Hold(second)
        reader.hold("f1", with: secondHold)
        firstHold.release()
        wait(for: [second], timeout: 30)
        wait(probe, model, for: "own change shown during the scan") { self.keys(model).contains("s1/hit-2.txt") }
        XCTAssertEqual(model.searchState?.phase, .searching, "the scan has not ended")
        secondHold.release()
        wait(probe, model, for: "finished") { model.searchState?.phase == .finished }
        XCTAssertEqual(keys(model), ["hit-1.txt", "hit-2.txt", "hit-root.txt"].map { $0 == "hit-root.txt" ? $0 : "s1/" + $0 })
        finish(model)
    }

    /// Re-review minor B: an own change shows while a scan of new folders is still running after the scan.
    func testOwnChangesShowWhileNewFoldersAreSearched() throws {
        let temp = try TempFolder()
        for path in ["hit-root.txt", "s1/hit-1.txt"] { try make(temp, path) }
        let reader = HoldingReader()
        let clock = ManualClock()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        model.searchNow = { clock.now }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")

        for path in ["n/hit-n.txt", "n/nsub/x.txt", "n/nsub/ndeep/x.txt"] { try make(temp, path) }
        let first = expectation(description: "the scan of n holds in nsub")
        let firstHold = Hold(first)
        reader.hold("nsub", with: firstHold)
        model.searchFoldersChanged([temp.url])
        wait(for: [first], timeout: 30)
        try make(temp, "s1/hit-2.txt")
        model.searchFoldersChanged([temp.url.appendingPathComponent("s1", isDirectory: true)])
        // The next batch of the scan of n is due; it then holds in ndeep.
        clock.now = 1
        let second = expectation(description: "the scan of n holds in ndeep")
        let secondHold = Hold(second)
        reader.hold("ndeep", with: secondHold)
        firstHold.release()
        wait(for: [second], timeout: 30)
        wait(probe, model, for: "own change shown during the scan of n") { self.keys(model).contains("s1/hit-2.txt") }
        XCTAssertGreaterThan(model.liveScansForTests, 0, "the scan of n has not ended")
        secondHold.release()
        awaitScans(model)
        drainMainQueue()
        XCTAssertEqual(keys(model), ["s1/hit-1.txt", "s1/hit-2.txt", "n/hit-n.txt", "hit-root.txt"])
        finish(model)
    }

    /// Review finding 4: an update of a stopped session already on its way to the main thread is not shown in the
    /// search that follows at once.
    func testALateUpdateOfAnEndedSessionIsDropped() throws {
        let temp = try TempFolder()
        for path in ["hit-1.txt", "other.txt"] { try make(temp, path) }
        let reader = HoldingReader()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)
        probe.onEveryChange { _ in
            guard model.searchState != nil else { return }
            XCTAssertFalse(self.keys(model).contains("hit-1.txt"), "an old hit was shown")
        }

        let reached = expectation(description: "the scan reads")
        let hold = Hold(reached)
        reader.hold(temp.url.lastPathComponent, with: hold)
        model.search(for: "hit")
        wait(for: [reached], timeout: 30)
        hold.release()
        awaitScansWithoutApplying(model)
        model.search(for: "other")
        drainMainQueue()
        XCTAssertFalse(keys(model).contains("hit-1.txt"))
        wait(probe, model, for: "the new text's hits") { self.keys(model) == ["other.txt"] }
        finish(model)
    }

    /// Minor 3 and 4: at the limit the search says so and no path adds more hits.
    func testACappedSearchStaysWithinTheLimit() throws {
        let temp = try TempFolder()
        for index in 0..<5 { try make(temp, "hit-\(index).txt") }
        try make(temp, "sub/hit-sub.txt")
        let (model, probe) = makeModel(silent: true)
        model.searchLimit = 3
        open(model, probe, temp.url)
        model.search(for: "hit")
        wait(probe, model, for: "capped") { model.searchState?.phase == .capped }
        XCTAssertEqual(model.rows.count, 3)
        XCTAssertEqual(model.searchState?.hits, 3)

        try make(temp, "hit-5.txt")
        model.searchFoldersChanged([temp.url])
        awaitScans(model)
        drainMainQueue()
        XCTAssertEqual(model.rows.count, 3, "a reconcile adds no hit past the limit")
        XCTAssertEqual(model.searchState?.phase, .capped)
        finish(model)
    }

    func testAnUnreadableStartFolderFails() throws {
        try XCTSkipIf(geteuid() == 0, "mode 0 does not lock out root")
        let temp = try TempFolder()
        try make(temp, "start/hit.txt")
        let start = temp.url.appendingPathComponent("start", isDirectory: true)
        let (model, probe) = makeModel(silent: true)
        open(model, probe, start)
        addTeardownBlock { chmod(start.path, 0o700) }
        XCTAssertEqual(chmod(start.path, 0), 0)
        model.search(for: "hit")
        wait(probe, model, for: "failed") { model.searchState?.phase == .failed(.noPermission) }
        XCTAssertEqual(model.rows, [])
        finish(model)
    }

    // MARK: - The window's requests to read folders again

    /// Breadth first: the start folder, then s1 and d1, then e1, f1 and g1.
    private nonisolated static let deepTree = ["hit-root.txt", "s1/hit-1.txt", "d1/e1/f1/hit-f.txt", "d1/e1/f1/g1/x.txt"]

    /// Opens a tree of `paths` and starts a search for "hit" that holds before it reads `folder`. The scan's batches
    /// go out only when the test moves the clock.
    private func searchHeld(
        in paths: [String] = SearchModelTests.deepTree, before folder: String, limit: Int? = nil,
        reports: TreeReports? = nil
    ) throws -> (temp: TempFolder, model: FolderModel, probe: SearchProbe, reader: HoldingReader, clock: ManualClock, hold: Hold) {
        let temp = try TempFolder()
        for path in paths { try make(temp, path) }
        let reader = HoldingReader()
        let clock = ManualClock()
        let (model, probe) = makeModel(silent: true, reports: reports) { try reader.read($0) }
        model.searchNow = { clock.now }
        if let limit { model.searchLimit = limit }
        open(model, probe, temp.url)
        let reached = expectation(description: "the scan holds before \(folder)")
        let hold = Hold(reached)
        reader.hold(folder, with: hold)
        model.search(for: "hit")
        wait(for: [reached], timeout: 30)
        return (temp, model, probe, reader, clock, hold)
    }

    /// Lets `hold` go with the next batch due, waits until the scan holds again before `folder`, and applies what the
    /// session sent until then.
    private func moveOn(_ reader: HoldingReader, _ clock: ManualClock, from hold: Hold, to folder: String) -> Hold {
        clock.now += 1
        let reached = expectation(description: "the scan holds before \(folder)")
        let next = Hold(reached)
        reader.hold(folder, with: next)
        hold.release()
        wait(for: [reached], timeout: 30)
        drainMainQueue()
        return next
    }

    /// Holds the next read of `folder` (a read the window asked for) and waits until it hangs.
    private func holdRead(of folder: String, _ reader: HoldingReader, while request: () -> Void) -> Hold {
        let reached = expectation(description: "the read of \(folder) holds")
        let hold = Hold(reached)
        reader.hold(folder, with: hold)
        request()
        wait(for: [reached], timeout: 30)
        return hold
    }

    /// Ruling P10: a request is settled when its own folders are read; one that waits for the scan holds back no
    /// other.
    func testALaterRequestSettlesWhileAnEarlierOneWaitsForTheScan() throws {
        let held = try searchHeld(before: "e1")
        let model = held.model
        let deep = try XCTUnwrap(
            model.searchFoldersChanged([held.temp.url.appendingPathComponent("d1/e1/f1", isDirectory: true)]))
        model.select(whenShown: ["s1/hit-1.txt"])
        let atF1 = moveOn(held.reader, held.clock, from: held.hold, to: "f1")
        XCTAssertFalse(model.showsRead(of: deep), "the scan has not read f1")
        XCTAssertFalse(model.hasSelectionWish, "the later request is read: its wish is settled")
        XCTAssertEqual(model.selection, ["s1/hit-1.txt"])
        XCTAssertEqual(model.searchState?.phase, .searching)
        let atG1 = moveOn(held.reader, held.clock, from: atF1, to: "g1")
        XCTAssertTrue(model.showsRead(of: deep), "read with f1, before the scan's end")
        XCTAssertEqual(model.searchState?.phase, .searching)
        atG1.release()
        wait(held.probe, model, for: "finished") { model.searchState?.phase == .finished }
        finish(model)
    }

    /// Finding 1a: a wish for a hit in a folder the scan has not read yet waits for that read, not for an update
    /// before it and not for the scan's end.
    func testAWishForAFolderNotReadYetWaitsForItsRead() throws {
        let held = try searchHeld(before: "e1")
        let model = held.model
        model.select(whenShown: ["d1/e1/f1/hit-f.txt"])
        let atF1 = moveOn(held.reader, held.clock, from: held.hold, to: "f1")
        XCTAssertTrue(model.hasSelectionWish, "f1 is not read yet")
        XCTAssertEqual(model.selection, [])
        let atG1 = moveOn(held.reader, held.clock, from: atF1, to: "g1")
        XCTAssertFalse(model.hasSelectionWish, "f1 is read")
        XCTAssertEqual(model.selection, ["d1/e1/f1/hit-f.txt"])
        XCTAssertEqual(model.searchState?.phase, .searching, "before the scan's end")
        atG1.release()
        wait(held.probe, model, for: "finished") { model.searchState?.phase == .finished }
        finish(model)
    }

    /// Finding 1a: a wish for a folder the scan never reads is given up when the scan ends, and nothing is selected.
    func testAWishForAFolderTheScanNeverReadsEndsWithTheScan() throws {
        let held = try searchHeld(before: "e1")
        let model = held.model
        model.select(whenShown: ["zz/hit-z.txt"])
        let atF1 = moveOn(held.reader, held.clock, from: held.hold, to: "f1")
        XCTAssertTrue(model.hasSelectionWish, "the scan may still read zz")
        atF1.release()
        wait(held.probe, model, for: "the wish is given up") { !model.hasSelectionWish }
        XCTAssertEqual(model.searchState?.phase, .finished)
        XCTAssertEqual(model.selection, [])
        finish(model)
    }

    /// Finding 1b: a request still being read when the search starts again is read by the new scan: its wish settles
    /// at that scan's end, not with the hits carried over nor with the scan's first batches.
    func testARequestOutstandingAtASearchAgainSettlesWhenTheNewScanEnds() throws {
        let temp = try TempFolder()
        for path in Self.deepTree { try make(temp, path) }
        let reader = HoldingReader()
        let clock = ManualClock()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        model.searchNow = { clock.now }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        let oldRead = holdRead(of: "s1", reader) { model.select(whenShown: ["s1/hit-1.txt"]) }
        let newScan = holdRead(of: "d1", reader) { model.searchAgain() }
        oldRead.release()
        let atE1 = moveOn(reader, clock, from: newScan, to: "e1")
        XCTAssertTrue(keys(model).contains("s1/hit-1.txt"))
        XCTAssertTrue(model.hasSelectionWish, "the new scan has not ended")
        XCTAssertEqual(model.selection, [])
        atE1.release()
        wait(probe, model, for: "the wish settles") { !model.hasSelectionWish }
        XCTAssertEqual(model.searchState?.phase, .finished)
        XCTAssertEqual(model.selection, ["s1/hit-1.txt"])
        finish(model)
    }

    /// Finding 1c: updates the session sent before it took a wish's request, applied after the wish, do not settle it.
    func testUpdatesSentBeforeAWishDoNotSettleIt() throws {
        let temp = try TempFolder()
        for path in Self.deepTree { try make(temp, path) }
        let reader = HoldingReader()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)
        let start = holdRead(of: temp.url.lastPathComponent, reader) { model.search(for: "hit") }
        start.release()
        awaitScansWithoutApplying(model)
        // Every update of the scan waits on the main queue; the wish's read holds.
        let read = holdRead(of: "s1", reader) { model.select(whenShown: ["s1/hit-1.txt"]) }
        drainMainQueue()
        XCTAssertEqual(model.searchState?.phase, .finished, "the scan's updates are applied")
        XCTAssertTrue(keys(model).contains("s1/hit-1.txt"))
        XCTAssertTrue(model.hasSelectionWish, "they were sent before the wish")
        XCTAssertEqual(model.selection, [])
        read.release()
        wait(probe, model, for: "the wish settles") { !model.hasSelectionWish }
        XCTAssertEqual(model.selection, ["s1/hit-1.txt"])
        finish(model)
    }

    /// Finding 1d: a new text and the end of the search drop a waiting wish and report a change at once, so that a
    /// Tab that waits for the wish goes on.
    func testANewTextOrTheEndOfTheSearchDropsAWish() throws {
        let temp = try TempFolder()
        for path in Self.deepTree { try make(temp, path) }
        let reader = HoldingReader()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        let read = holdRead(of: "s1", reader) { model.select(whenShown: ["s1/hit-1.txt"]) }
        var reported = probe.changes.count
        model.search(for: "hit-")
        XCTAssertFalse(model.hasSelectionWish, "a new text drops the wish")
        XCTAssertGreaterThan(probe.changes.count, reported, "and says so at once")
        model.select(whenShown: ["s1/hit-1.txt"])
        XCTAssertTrue(model.hasSelectionWish)
        reported = probe.changes.count
        model.endSearch()
        XCTAssertFalse(model.hasSelectionWish, "the end of the search drops it")
        XCTAssertGreaterThan(probe.changes.count, reported)
        read.release()
        finish(model)
    }

    /// Finding 1e: when the session itself stops the scan at the limit (the window's own change filled it while the
    /// scan ran), the search says it is capped.
    func testAScanTheSessionStopsAtTheLimitSaysSo() throws {
        let held = try searchHeld(in: ["hit-1.txt", "d/x.txt", "d/e/hit-2.txt", "d/e/f/x.txt"], before: "d", limit: 2)
        let model = held.model
        try make(held.temp, "hit-new.txt")
        model.searchFoldersChanged([held.temp.url])
        let atF = moveOn(held.reader, held.clock, from: held.hold, to: "f")
        XCTAssertEqual(Set(keys(model)), ["hit-1.txt", "hit-new.txt"])
        XCTAssertEqual(model.searchState?.phase, .searching)
        held.clock.now += 1
        atF.release()
        wait(held.probe, model, for: "capped") { model.searchState?.phase == .capped }
        XCTAssertEqual(Set(keys(model)), ["hit-1.txt", "hit-new.txt"])
        finish(model)
    }

    // MARK: - Folders replaced under their name

    /// Puts another folder with `files` in the place of the folder `path`, by two renames, as "Ersetzen" and tools
    /// that write beside and swap do. The old folder then lies in `aside`.
    private func replace(_ path: String, in temp: TempFolder, by files: [String], aside: TempFolder) throws {
        let name = UUID().uuidString
        let new = try aside.folder(name + "-new")
        for file in files { try make(aside, "\(name)-new/\(file)") }
        let place = temp.url.appendingPathComponent(path).path
        XCTAssertEqual(rename(place, aside.url.appendingPathComponent(name + "-old").path), 0)
        XCTAssertEqual(rename(new.path, place), 0)
    }

    /// Reports `folders` as changed by the window and waits until all that follows from it is shown.
    private func reconcile(_ model: FolderModel, _ temp: TempFolder, _ folders: [String]) {
        model.searchFoldersChanged(folders.map { $0.isEmpty ? temp.url : temp.url.appendingPathComponent($0, isDirectory: true) })
        awaitScans(model)
        drainMainQueue()
    }

    /// A swap names only the parent. The hits below show the new folder; a chosen hit whose name is there again stays
    /// chosen and never leaves the list.
    func testAFolderReplacedUnderItsNameIsReadAgain() throws {
        let temp = try TempFolder()
        let aside = try TempFolder()
        for path in ["a/hit-old.txt", "a/hit-both.txt", "a/sub/hit-both.txt", "b/hit-b.txt"] { try make(temp, path) }
        let (model, probe) = makeModel(silent: true)
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        model.selection = ["a/sub/hit-both.txt"]
        let oldID = try XCTUnwrap(model.rows.first { $0.key == "a/sub/hit-both.txt" }).fileID
        probe.onEveryChange { _ in
            guard model.searchState != nil else { return }
            XCTAssertTrue(self.keys(model).contains("a/sub/hit-both.txt"), "it does not leave and come back")
            XCTAssertEqual(model.selection, ["a/sub/hit-both.txt"])
        }

        try replace("a", in: temp, by: ["hit-both.txt", "hit-new.txt", "sub/hit-both.txt", "new/hit-deep.txt"], aside: aside)
        reconcile(model, temp, [""])
        XCTAssertEqual(
            Set(keys(model)),
            ["a/hit-both.txt", "a/hit-new.txt", "a/sub/hit-both.txt", "a/new/hit-deep.txt", "b/hit-b.txt"])
        XCTAssertNotEqual(model.rows.first { $0.key == "a/sub/hit-both.txt" }?.fileID, oldID, "the new file")
        XCTAssertEqual(keys(model), sorted(model.rows, by: model.sort).map(\.key))

        // Deeper down, and twice before anybody looks.
        try replace("a/sub", in: temp, by: ["hit-1.txt"], aside: aside)
        try replace("a/sub", in: temp, by: ["hit-both.txt", "hit-2.txt"], aside: aside)
        reconcile(model, temp, ["a"])
        XCTAssertEqual(
            Set(keys(model)),
            ["a/hit-both.txt", "a/hit-new.txt", "a/sub/hit-both.txt", "a/sub/hit-2.txt", "a/new/hit-deep.txt", "b/hit-b.txt"])
        finish(model)
    }

    /// The same, seen by the real tree watcher.
    func testAFolderReplacedUnderItsNameIsFollowed() throws {
        let temp = try TempFolder()
        let aside = try TempFolder()
        for path in ["a/hit-old.txt", "a/sub/hit-old.txt"] { try make(temp, path) }
        let (model, probe) = makeModel()
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        try replace("a", in: temp, by: ["sub/hit-new.txt"], aside: aside)
        wait(probe, model, for: "the new folder's hits only") { self.keys(model) == ["a/sub/hit-new.txt"] }
        finish(model)
    }

    /// Reading a parent again reads no subfolder that is still the same one.
    func testAFolderThatIsStillTheSameIsNotReadAgain() throws {
        let temp = try TempFolder()
        for path in ["a/hit-a.txt", "a/sub/hit-s.txt"] { try make(temp, path) }
        let reader = NotingReader()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        reader.forget()
        try make(temp, "hit-new.txt")
        reconcile(model, temp, [""])
        XCTAssertEqual(Set(keys(model)), ["hit-new.txt", "a/hit-a.txt", "a/sub/hit-s.txt"])
        XCTAssertEqual(reader.read, [temp.url.lastPathComponent])
        finish(model)
    }

    /// A volume may number its folders anew at every listing: each report of a parent then reads what is below it once,
    /// and nothing is read without a report.
    func testNewNumbersAtEveryListingCostOneReadPerReport() throws {
        let temp = try TempFolder()
        for path in ["a/hit-a.txt", "a/sub/hit-s.txt"] { try make(temp, path) }
        let reader = NotingReader()
        let next = Counter()
        reader.number = { _ in next.next() }
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        for _ in 0..<2 {
            reader.forget()
            reconcile(model, temp, [""])
            XCTAssertEqual(reader.read, [temp.url.lastPathComponent, "a", "sub"])
        }
        reader.forget()
        reconcile(model, temp, ["a/sub"])
        XCTAssertEqual(reader.read, ["sub"], "no subfolder there")
        XCTAssertEqual(Set(keys(model)), ["a/hit-a.txt", "a/sub/hit-s.txt"])
        finish(model)
    }

    /// 0 is no number: it tells nothing about the folder.
    func testAFolderWithoutANumberIsNotTakenForAnother() throws {
        let temp = try TempFolder()
        try make(temp, "a/hit-a.txt")
        let reader = NotingReader()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        for number: ((FileItem) -> UInt64)? in [{ _ in 0 }, nil] {
            reader.number = number
            reader.forget()
            reconcile(model, temp, [""])
            XCTAssertEqual(reader.read, [temp.url.lastPathComponent])
        }
        finish(model)
    }

    /// Replaced while the scan runs: the old hits leave at once, what the scan still reads on the old way does not
    /// count, and the new folder is searched when the scan has ended.
    func testAFolderReplacedWhileTheScanRuns() throws {
        let aside = try TempFolder()
        let held = try searchHeld(in: ["hit-root.txt", "a/hit-old.txt", "a/x/y/w/hit-old.txt"], before: "x")
        let model = held.model
        try replace("a", in: held.temp, by: ["hit-new.txt", "x/y/hit-gone.txt", "x/y/w/v.txt", "z/hit-z.txt"], aside: aside)
        model.searchFoldersChanged([held.temp.url])
        let atY = moveOn(held.reader, held.clock, from: held.hold, to: "y")
        XCTAssertEqual(keys(model), ["hit-root.txt"], "the old folder's hits left")
        let atW = moveOn(held.reader, held.clock, from: atY, to: "w")
        XCTAssertEqual(keys(model), ["hit-root.txt"], "the new `a` is not read yet, so nothing below it counts")
        // Read by the scan, gone before the new `a` is searched: nothing would name it any more.
        try FileManager.default.removeItem(at: held.temp.url.appendingPathComponent("a/x"))
        model.searchFoldersChanged([held.temp.url.appendingPathComponent("a", isDirectory: true)])
        XCTAssertEqual(model.searchState?.phase, .searching)
        atW.release()
        awaitScans(model)
        drainMainQueue()
        XCTAssertEqual(Set(keys(model)), ["hit-root.txt", "a/hit-new.txt", "a/z/hit-z.txt"])
        XCTAssertEqual(model.searchState?.phase, .finished)
        XCTAssertEqual(model.searchState?.unreadable, 0, "a folder that is gone is not one that cannot be read")
        finish(model)
    }

    /// Replaced again while the first replacement is being read.
    func testAFolderReplacedWhileItIsReadAgain() throws {
        let temp = try TempFolder()
        let aside = try TempFolder()
        for path in ["a/hit-0.txt", "a/sub/hit-0.txt"] { try make(temp, path) }
        let reader = HoldingReader()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        try replace("a", in: temp, by: ["hit-1.txt", "sub/hit-1.txt"], aside: aside)
        let atSub = holdRead(of: "sub", reader) { model.searchFoldersChanged([temp.url]) }
        try replace("a", in: temp, by: ["hit-2.txt", "sub/hit-2.txt"], aside: aside)
        model.searchFoldersChanged([temp.url])
        atSub.release()
        awaitScans(model)
        drainMainQueue()
        XCTAssertEqual(Set(keys(model)), ["a/hit-2.txt", "a/sub/hit-2.txt"])
        finish(model)
    }

    /// While the new folder is read, hits not read again yet stay, so that nothing leaves and comes back; but not
    /// longer than `carryTime`, however long the read takes.
    func testHitsOfAReplacedFolderStayOnlyForAMoment() throws {
        let temp = try TempFolder()
        let aside = try TempFolder()
        for path in ["a/hit-0.txt", "a/s/hit-0.txt", "a/s/t/hit-0.txt"] { try make(temp, path) }
        let reader = HoldingReader()
        let clock = ManualClock()
        let (model, probe) = makeModel(silent: true) { try reader.read($0) }
        model.searchNow = { clock.now }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        try replace("a", in: temp, by: ["hit-1.txt", "s/hit-1.txt", "s/t/hit-0.txt"], aside: aside)
        let atS = holdRead(of: "s", reader) { model.searchFoldersChanged([temp.url]) }
        drainMainQueue()
        XCTAssertEqual(Set(keys(model)), ["a/hit-1.txt", "a/s/hit-0.txt", "a/s/t/hit-0.txt"], "read again: only `a`")
        let atT = moveOn(reader, clock, from: atS, to: "t")
        XCTAssertEqual(Set(keys(model)), ["a/hit-1.txt", "a/s/hit-1.txt"], "`t` was not read in time")
        atT.release()
        awaitScans(model)
        drainMainQueue()
        XCTAssertEqual(Set(keys(model)), ["a/hit-1.txt", "a/s/hit-1.txt", "a/s/t/hit-0.txt"])
        finish(model)
    }

    /// The hits of the old folder take no room from those of the new one.
    func testAReplacedFolderAtTheLimit() throws {
        let temp = try TempFolder()
        let aside = try TempFolder()
        for path in ["hit-root.txt", "b/a/hit-1.txt", "b/a/sub/hit-2.txt"] { try make(temp, path) }
        let (model, probe) = makeModel(silent: true)
        model.searchLimit = 3
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        try replace("b/a", in: temp, by: ["hit-3.txt", "sub/hit-4.txt"], aside: aside)
        reconcile(model, temp, ["b"])
        XCTAssertEqual(Set(keys(model)), ["hit-root.txt", "b/a/hit-3.txt", "b/a/sub/hit-4.txt"])
        XCTAssertEqual(model.searchState?.phase, .finished, "three hits are not too many")

        try replace("b/a", in: temp, by: ["hit-5.txt", "sub/hit-6.txt", "sub/hit-7.txt"], aside: aside)
        reconcile(model, temp, ["b"])
        XCTAssertEqual(model.rows.count, 3)
        XCTAssertFalse(keys(model).contains { $0.contains("hit-3") || $0.contains("hit-4") }, "\(keys(model))")
        XCTAssertEqual(model.searchState?.phase, .capped)
        finish(model)
    }

    /// A folder replaced by a file of its name, and the reverse.
    func testAFolderReplacedByAFileAndTheReverse() throws {
        let temp = try TempFolder()
        for path in ["hit-a/hit-in.txt", "hit-b"] { try make(temp, path) }
        let (model, probe) = makeModel(silent: true)
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        XCTAssertEqual(Set(keys(model)), ["hit-a", "hit-a/hit-in.txt", "hit-b"])
        for name in ["hit-a", "hit-b"] { try FileManager.default.removeItem(at: temp.url.appendingPathComponent(name)) }
        for path in ["hit-a", "hit-b/hit-in.txt"] { try make(temp, path) }
        reconcile(model, temp, [""])
        XCTAssertEqual(Set(keys(model)), ["hit-a", "hit-b", "hit-b/hit-in.txt"])
        finish(model)
    }

    /// A folder that cannot be read counts once, however often its parent or the folders above are read again.
    func testAnUnreadableFolderCountsOnce() throws {
        let temp = try TempFolder()
        let aside = try TempFolder()
        for path in ["a/hit-a.txt", "a/zu/x.txt"] { try make(temp, path) }
        let (model, probe) = makeModel(silent: true) { url in
            if url.lastPathComponent == "zu" { throw ReadError.noPermission }
            return try DirectoryReader.read(url)
        }
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        XCTAssertEqual(model.searchState?.unreadable, 1)
        try replace("a", in: temp, by: ["hit-a.txt", "zu/x.txt"], aside: aside)
        reconcile(model, temp, [""])
        reconcile(model, temp, ["a"])
        XCTAssertEqual(model.searchState?.unreadable, 1)
        try replace("a", in: temp, by: ["hit-a.txt"], aside: aside)
        reconcile(model, temp, [""])
        XCTAssertEqual(model.searchState?.unreadable, 0, "it went with the old folder")
        finish(model)
    }

    // MARK: - Changes that concern nothing the search has read

    /// Constant changes in folders the search never read (hidden ones, packages) reach the main thread not at all.
    func testAChangeInAFolderNeverReadCostsTheMainThreadNothing() throws {
        let temp = try TempFolder()
        for path in ["hit.txt", ".verborgen/tief/x.txt"] { try make(temp, path) }
        let reports = TreeReports()
        let (model, probe) = makeModel(silent: true, reports: reports)
        open(model, probe, temp.url)
        searchAndWait(model, probe, "hit")
        awaitScans(model)
        drainMainQueue()
        let turns = model.searchTurnsForTests
        reports.report([".verborgen", ".verborgen/tief"])
        awaitScans(model)
        drainMainQueue()
        XCTAssertEqual(model.searchTurnsForTests, turns)

        try make(temp, "hit-2.txt")
        reports.report([".verborgen", ""])
        wait(probe, model, for: "a folder the search has read") { self.keys(model) == ["hit-2.txt", "hit.txt"] }
        finish(model)
    }

    /// A change in a folder that is read but not delivered yet counts; one in a folder not read yet comes with its read.
    func testAChangeReportedBeforeItsFolderIsDeliveredCounts() throws {
        let reports = TreeReports()
        let held = try searchHeld(before: "e1", reports: reports)
        let model = held.model
        XCTAssertFalse(keys(model).contains("s1/hit-1.txt"), "s1 is read, but not delivered")
        for path in ["s1/hit-2.txt", "d1/e1/f1/hit-g.txt"] { try make(held.temp, path) }
        reports.report(["s1", "d1/e1/f1"])
        let atF1 = moveOn(held.reader, held.clock, from: held.hold, to: "f1")
        XCTAssertEqual(Set(keys(model)), ["hit-root.txt", "s1/hit-1.txt", "s1/hit-2.txt"])
        atF1.release()
        wait(held.probe, model, for: "finished") { model.searchState?.phase == .finished }
        XCTAssertTrue(keys(model).contains("d1/e1/f1/hit-g.txt"))
        finish(model)
    }
}

/// Counts up from 1, from any thread.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
