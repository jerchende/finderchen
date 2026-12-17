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
        transfer.syncVolume = { _ in
            syncs.increment()
            return 0
        }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertLessThanOrEqual(syncs.value, 5)
        XCTAssertGreaterThanOrEqual(syncs.value, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url("s").path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url("dst").path).count, 200)
        XCTAssertEqual(outcome.moved.count, 200)
        XCTAssertEqual(outcome.undo.count, 200)
        if case .moveBack(_, let original, _) = outcome.undo.first { XCTAssertEqual(original, f.url("s/f001.txt")) } else { XCTFail() }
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
