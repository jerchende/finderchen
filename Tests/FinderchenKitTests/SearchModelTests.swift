import Darwin
import Foundation
import XCTest

@testable import FinderchenKit

/// A watcher that never reports: for tests in which only the model's own calls may bring changes.
private final class SilentWatcher: FolderWatching {
    func stop() {}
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
        silent: Bool = false, reader: @escaping FolderModel.Reader = { try DirectoryReader.read($0) }
    ) -> (FolderModel, SearchProbe) {
        let model = FolderModel(
            reader: reader, loadingDelay: 30,
            makeWatcher: { folder, onChange in
                silent ? SilentWatcher() as FolderWatching : DirectoryWatcher(folder: folder, onChange: onChange)
            },
            makeTreeWatcher: { root, onChange in silent ? SilentWatcher() as FolderWatching : TreeWatcher(root: root, onChange: onChange) })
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
        let deadline = Date().addingTimeInterval(30)
        while model.liveScansForTests > 0 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(model.liveScansForTests, 0, "scans left", file: file, line: line)
        XCTAssertEqual(model.liveWatchersForTests, 0, "watchers left", file: file, line: line)
    }

    private func real(_ url: URL) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        return realpath(url.path, &buffer) == nil ? url.standardizedFileURL.path : String(cString: buffer)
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
        let (model, probe) = makeModel()
        open(model, probe, temp.url)
        XCTAssertEqual(model.scansStartedForTests, 0)
        XCTAssertEqual(model.liveScansForTests, 0)
        XCTAssertEqual(model.liveWatchersForTests, 0)

        searchAndWait(model, probe, "hit")
        XCTAssertEqual(model.liveWatchersForTests, 1)
        model.endSearch()
        XCTAssertEqual(model.liveWatchersForTests, 0)
        settle(model)
        XCTAssertEqual(model.scansStartedForTests, 1)
    }
}
