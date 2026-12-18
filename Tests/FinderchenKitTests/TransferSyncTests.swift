import Darwin
import XCTest

@testable import FinderchenKit

/// Moves across volumes sync once for many items, and remove originals only after a sync that worked.
final class TransferSyncTests: XCTestCase {
    private func acrossFixture() throws -> TransferFixture {
        let f = try TransferFixture()
        f.isSameVolume = { _, _ in false }
        try f.write("b", "src/Tree/Sub/b.txt")
        try f.temp.folder("dst")
        return f
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        func increment() {
            lock.lock()
            stored += 1
            lock.unlock()
        }
    }

    private func manyFiles(_ f: TransferFixture, count: Int) throws -> [String] {
        try (1...count).map { index in
            let name = String(format: "s/f%03d.txt", index)
            try f.write("\(index)", name)
            return name
        }
    }

    func testOneSyncForManyItems() throws {
        let f = try acrossFixture()
        let sources = try manyFiles(f, count: 200)
        let syncs = Counter()
        let transfer = f.transfer(.move, sources, to: "dst", decider: ScriptedDecider())
        let start = Date()
        transfer.now = { start }  // the clock stands still: only the end syncs
        transfer.syncVolume = { _ in
            syncs.increment()
            for name in sources {
                let copy = "dst/" + (name as NSString).lastPathComponent
                XCTAssertTrue(f.exists(name) && f.exists(copy), "original and copy are both there while syncing")
            }
            return 0
        }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(syncs.value, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url("s").path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url("dst").path).count, 200)
        XCTAssertEqual(outcome.moved.count, 200)
        XCTAssertEqual(outcome.undo.count, 200)
        if case .moveBack(_, let original, _, _, _) = outcome.undo.first { XCTAssertEqual(original, f.url("s/f001.txt")) } else { XCTFail() }
    }

    func testSyncsWhenTheIntervalIsOver() throws {
        let f = try acrossFixture()
        let sources = try manyFiles(f, count: 4)
        let syncs = Counter()
        let transfer = f.transfer(.move, sources, to: "dst", decider: ScriptedDecider())
        var ticks = 0.0
        transfer.now = {
            ticks += 0.6  // every look at the clock is 0.6 s later
            return Date(timeIntervalSinceReferenceDate: ticks)
        }
        transfer.syncVolume = { _ in
            syncs.increment()
            return 0
        }
        try transfer.prepare()

        _ = transfer.run()

        XCTAssertGreaterThan(syncs.value, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url("s").path), [])
    }

    func testLargeItemSyncsWhatWaitsBeforeItStarts() throws {
        let f = try acrossFixture()
        try f.write("small", "s/small.txt")
        let large = f.url("s/large.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: large.path, contents: nil))
        XCTAssertEqual(truncate(large.path, (64 << 20) + 1), 0)  // sparse: large without the writing
        let transfer = f.transfer(.move, ["s/small.txt", "s/large.bin"], to: "dst", decider: ScriptedDecider())
        let start = Date()
        transfer.now = { start }
        var smallGoneBeforeLarge: Bool?
        transfer.afterStaging = { _ in
            if smallGoneBeforeLarge == nil, f.exists("dst/small.txt") { smallGoneBeforeLarge = !f.exists("s/small.txt") }
        }
        transfer.syncVolume = { _ in 0 }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(smallGoneBeforeLarge, true, "the small original did not wait for the large copy")
        XCTAssertEqual(outcome.moved.count, 2)
    }

    func testChildLostFromTheCopyKeepsItsOriginal() throws {
        let f = try acrossFixture()
        try f.write("a", "src/Tree/a.txt")
        let transfer = f.transfer(.move, ["src/Tree"], to: "dst", decider: ScriptedDecider())
        // The copy is finished and named; a child goes from it before the sync.
        transfer.beforeRemovingOriginals = { _ in try? FileManager.default.removeItem(at: f.url("dst/Tree/Sub/b.txt")) }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(f.text("src/Tree/Sub/b.txt"), "b", "its only copy is the original")
        XCTAssertFalse(f.exists("src/Tree/a.txt"))
        XCTAssertEqual(outcome.keptOriginals, [f.url("src/Tree")])
        XCTAssertEqual(outcome.undo, [], "a part left: nothing to undo for the item")
    }

    func testMergeIntoAMountPointSyncsThatVolume() throws {
        try requireDiskTests()
        let f = try acrossFixture()
        try f.write("one", "src/mnt/one.txt")
        try f.write("two", "src/mnt/two.txt")
        try OwnImage.with(size: "20m", fileSystem: "HFS+") { image in
            try image.assertOwn(try image.volume())
            let target = image.mountPoint.deletingLastPathComponent()
            let synced = SyncLog()
            let environment = OperationEnvironment(trasher: FakeTrasher(folder: f.trash), partials: f.partials)
            let decider = ScriptedDecider([(.merge, false)])
            let transfer = Transfer(
                TransferRequest(kind: .move, sources: [f.url("src/mnt")], folder: target), environment: environment,
                control: OperationControl(), decider: decider) { _ in }
            transfer.syncVolume = { path in
                synced.append(path)
                return 0
            }
            try transfer.prepare()

            let outcome = transfer.run()

            XCTAssertEqual(synced.paths, [image.mountPoint.path], "the volume the copies lie on, once")
            XCTAssertEqual(try String(contentsOf: image.mountPoint.appendingPathComponent("two.txt"), encoding: .utf8), "two")
            XCTAssertFalse(f.exists("src/mnt"))
            XCTAssertEqual(outcome.keptOriginals, [])
            XCTAssertEqual(decider.failures, [])
        }
    }
    func testCancelRemovesExactlyTheFinishedOriginals() throws {
        let f = try acrossFixture()
        let sources = try manyFiles(f, count: 200)
        let syncs = Counter()
        f.onProgress = { [control = f.control] in if $0.items == 50 { control.cancel() } }
        let transfer = f.transfer(.move, sources, to: "dst", decider: ScriptedDecider())
        transfer.syncVolume = { _ in
            syncs.increment()
            return 0
        }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertTrue(outcome.isCancelled)
        let left = try FileManager.default.contentsOfDirectory(atPath: f.url("s").path).sorted()
        let placed = try FileManager.default.contentsOfDirectory(atPath: f.url("dst").path).sorted()
        XCTAssertEqual(placed.count, 50)
        XCTAssertEqual(left.count, 150)
        XCTAssertTrue(Set(left).isDisjoint(with: placed), "exactly the finished ones went")
        XCTAssertGreaterThanOrEqual(syncs.value, 1)
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testSyncErrorKeepsTheOriginal() throws {
        let f = try acrossFixture()
        let before = treeSnapshot(f.url("src"))
        let decider = ScriptedDecider(onFailure: { _ in .skip })
        let transfer = f.transfer(.move, ["src/Tree"], to: "dst", decider: decider)
        transfer.syncVolume = { _ in EIO }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("dst"), reason: .other(EIO))])
        XCTAssertEqual(treeSnapshot(f.url("src")), before)
        XCTAssertEqual(f.text("dst/Tree/Sub/b.txt"), "b")
        XCTAssertEqual(outcome.keptOriginals, [f.url("src/Tree")])
        XCTAssertEqual(outcome.undo, [.trashCreated(f.url("dst/Tree"), stamp: try TreeStamp.read(f.url("dst/Tree")))])
    }
}

private final class SyncLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func append(_ path: String) {
        lock.lock()
        stored.append(path)
        lock.unlock()
    }
}
