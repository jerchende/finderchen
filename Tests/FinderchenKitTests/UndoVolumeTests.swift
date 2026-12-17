import Darwin
import XCTest

@testable import FinderchenKit

/// Undo of a move across volumes copies back and removes the item on the other volume like a move does.
final class UndoVolumeTests: XCTestCase {
    private func acrossFixture() throws -> TransferFixture {
        let f = try TransferFixture()
        f.isSameVolume = { _, _ in false }
        try f.write("a", "src/Tree/a.txt")
        try f.write("b", "src/Tree/Sub/b.txt")
        try f.write("s", "src/Single.txt")
        try f.temp.folder("dst")
        return f
    }

    func testMoveAcrossVolumesCopiesBack() throws {
        let f = try acrossFixture()
        let before = contentSnapshot(f.root)
        let entry = try f.entry(.move, ["src/Tree", "src/Single.txt"], to: "dst")
        let decider = ScriptedDecider()

        let (remaining, outcome) = f.undo(entry, decider: decider)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(contentSnapshot(f.root), before)
        XCTAssertEqual(outcome.keptOriginals, [])
        XCTAssertEqual(Set(outcome.moved.map(\.to)), [f.url("src/Tree"), f.url("src/Single.txt")])
        XCTAssertEqual(outcome.placed, [f.url("src/Single.txt"), f.url("src/Tree")])
        XCTAssertEqual(f.partialLeftovers, [])
        XCTAssertEqual(decider.failures, [])
    }

    func testChangedDuringTheSyncStaysOnTheOtherVolume() throws {
        let f = try acrossFixture()
        let entry = try f.entry(.move, ["src/Tree"], to: "dst")

        let (remaining, outcome) = f.undo(entry) { runner in
            runner.syncVolume = { _ in
                try? Data("edited".utf8).write(to: f.url("dst/Tree/Sub/b.txt"))
                return 0
            }
        }

        XCTAssertNil(remaining)
        XCTAssertEqual(f.text("src/Tree/Sub/b.txt"), "b", "what was copied back")
        XCTAssertEqual(f.text("dst/Tree/Sub/b.txt"), "edited", "the edit stays where it was made")
        XCTAssertFalse(f.exists("dst/Tree/a.txt"), "unchanged entries went")
        XCTAssertEqual(outcome.keptOriginals, [f.url("dst/Tree")])
        XCTAssertEqual(outcome.moved.count, 0)
        XCTAssertEqual(outcome.placed, [f.url("src/Tree")])
    }

    func testFailedSyncKeepsBothAndSaysSo() throws {
        let f = try acrossFixture()
        let entry = try f.entry(.move, ["src/Tree"], to: "dst")

        let (remaining, outcome) = f.undo(entry) { runner in runner.syncVolume = { _ in EIO } }

        XCTAssertNil(remaining, "the item is back at its place")
        XCTAssertEqual(outcome.failure?.reason, .other(EIO))
        XCTAssertEqual(outcome.keptOriginals, [f.url("dst/Tree")])
        XCTAssertEqual(f.text("src/Tree/a.txt"), "a")
        XCTAssertEqual(f.text("dst/Tree/a.txt"), "a")
    }

    func testOccupiedPlaceAcrossVolumesChangesNothing() throws {
        let f = try acrossFixture()
        let entry = try f.entry(.move, ["src/Tree"], to: "dst")
        try f.write("foreign", "src/Tree")
        let before = treeSnapshot(f.root)

        let (remaining, outcome) = f.undo(entry)

        XCTAssertEqual(outcome.failure?.reason, .taken)
        XCTAssertEqual(outcome.failure?.url.path, f.url("src/Tree").path)
        XCTAssertEqual(remaining?.steps, entry.steps)
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    func testPlaceTakenDuringTheCopyLeavesNoPartial() throws {
        let f = try acrossFixture()
        let entry = try f.entry(.move, ["src/Tree"], to: "dst")

        let (remaining, outcome) = f.undo(entry) { runner in
            runner.afterStaging = { _ in try? f.write("foreign", "src/Tree") }
        }

        XCTAssertEqual(outcome.failure?.reason, .taken)
        XCTAssertEqual(outcome.failure?.url.path, f.url("src/Tree").path)
        XCTAssertEqual(remaining?.steps, entry.steps)
        XCTAssertEqual(f.text("src/Tree"), "foreign")
        XCTAssertEqual(f.text("dst/Tree/Sub/b.txt"), "b")
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testReplaceAndMergeAcrossVolumes() throws {
        let f = try acrossFixture()
        try f.write("old", "dst/Single.txt")
        try f.write("foreign", "dst/Tree/Sub/foreign.txt")
        let before = contentSnapshot(f.root)
        let decider = NamedDecider(["Tree": .merge, "Sub": .merge, "Single.txt": .replace])
        let request = TransferRequest(kind: .move, sources: [f.url("src/Tree"), f.url("src/Single.txt")], folder: f.url("dst"))
        let transfer = Transfer(request, environment: f.environment, control: OperationControl(), decider: decider) { _ in }
        try transfer.prepare()
        let done = transfer.run()
        XCTAssertFalse(f.exists("src/Tree"))

        let (remaining, outcome) = f.undo(UndoEntry(action: .move(2), steps: done.undo))

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(contentSnapshot(f.root), before)
        XCTAssertEqual(f.partialLeftovers, [])
    }

    // MARK: - Real volumes (FINDERCHEN_DISK_TESTS=1)

    func testUndoFromOtherDrives() throws {
        try requireDiskTests()
        for fileSystem in ["APFS", "HFS+", "ExFAT"] {
            let f = try TransferFixture()
            try f.write("a", "src/Tree/a.txt")
            try f.write("b", "src/Tree/Sub/b.txt")
            try f.write("s", "src/Single.txt")
            let before = contentSnapshot(f.url("src"))
            try OwnImage.with(size: "50m", fileSystem: fileSystem) { image in
                try image.assertOwn(try image.volume())
                let real = OperationEnvironment(trasher: FakeTrasher(folder: f.trash), partials: f.partials)
                let request = TransferRequest(
                    kind: .move, sources: [f.url("src/Tree"), f.url("src/Single.txt")], folder: image.mountPoint)
                let transfer = Transfer(request, environment: real, control: OperationControl(), decider: ScriptedDecider()) { _ in }
                try transfer.prepare()
                let done = transfer.run()
                XCTAssertEqual(done.moved.count, 2, fileSystem)

                let runner = UndoRunner(environment: real, control: OperationControl(), decider: ScriptedDecider()) { _ in }
                let (remaining, outcome) = runner.run(UndoEntry(action: .move(2), steps: done.undo))

                XCTAssertNil(remaining, fileSystem)
                XCTAssertNil(outcome.failure, fileSystem)
                XCTAssertEqual(outcome.keptOriginals, [], fileSystem)
                if fileSystem == "APFS" {
                    XCTAssertEqual(contentSnapshot(f.url("src")), before, fileSystem)
                } else {
                    // HFS+ keeps whole seconds, ExFAT neither nanoseconds nor modes: lost on the way there already.
                    XCTAssertEqual(namesAndContents(contentSnapshot(f.url("src"))), namesAndContents(before), fileSystem)
                }
                let left = (try? FileManager.default.contentsOfDirectory(atPath: image.mountPoint.path)) ?? ["unreadable"]
                XCTAssertEqual(left.filter { !$0.hasPrefix(".") }, [], fileSystem)
                XCTAssertEqual(left.filter { PartialNames.matches($0) }, [], fileSystem)
            }
        }
    }

    /// Kind and contents by relative path, from a snapshot line.
    private func namesAndContents(_ snapshot: [String: String]) -> [String: String] {
        snapshot.mapValues { line in
            let parts = line.split(separator: " ")
            return mode_t(parts[0]).map { $0 & S_IFMT == S_IFDIR } == true ? "folder" : String(parts.last ?? "")
        }
    }
}
