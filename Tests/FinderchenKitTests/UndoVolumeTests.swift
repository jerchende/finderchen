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

    // MARK: - Waiting removals

    func testWaitingRemovalHappensWhenALaterStepStops() throws {
        for cancels in [false, true] {
            let f = try acrossFixture()
            // Undone backwards: Tree is copied back and waits for the sync, then Single stops the run.
            let entry = try f.entry(.move, ["src/Single.txt", "src/Tree"], to: "dst")
            let control = OperationControl()

            let (remaining, outcome) = f.undo(entry, control: control) { runner in
                let start = Date()
                runner.now = { start }
                runner.beforeStep = { step in
                    guard case .moveBack(_, let original, _, _, _) = step, original == f.url("src/Single.txt") else { return }
                    if cancels { control.cancel() } else { try? f.write("foreign", "src/Single.txt") }
                }
            }

            XCTAssertEqual(f.text("src/Tree/Sub/b.txt"), "b", "cancels: \(cancels)")
            XCTAssertFalse(f.exists("dst/Tree"), "the item on the other volume went after the sync, cancels: \(cancels)")
            XCTAssertEqual(remaining?.steps, Array(entry.steps.prefix(1)), "cancels: \(cancels)")
            XCTAssertEqual(outcome.moved.map(\.to), [f.url("src/Tree")], "cancels: \(cancels)")
            XCTAssertEqual(outcome.keptOriginals, [])
            if cancels {
                XCTAssertTrue(outcome.isCancelled)
                XCTAssertNil(outcome.failure)
            } else {
                XCTAssertEqual(outcome.failure?.reason, .taken)
            }
        }
    }

    func testCancelStillReportsAFailedSync() throws {
        let f = try acrossFixture()
        let entry = try f.entry(.move, ["src/Single.txt", "src/Tree"], to: "dst")
        let control = OperationControl()

        let (remaining, outcome) = f.undo(entry, control: control) { runner in
            let start = Date()
            runner.now = { start }
            runner.syncVolume = { _ in EIO }
            runner.beforeStep = { step in
                if case .moveBack(_, let original, _, _, _) = step, original == f.url("src/Single.txt") { control.cancel() }
            }
        }

        XCTAssertTrue(outcome.isCancelled)
        XCTAssertEqual(outcome.failure?.reason, .other(EIO))
        XCTAssertEqual(outcome.keptOriginals, [f.url("dst/Tree")])
        XCTAssertEqual(remaining?.steps, Array(entry.steps.prefix(1)))
    }

    func testFailedSyncInAReplaceAcrossVolumes() throws {
        let f = try acrossFixture()
        try f.write("old", "dst/Single.txt")
        try f.write("foreign", "dst/Tree/Sub/foreign.txt")
        let before = contentSnapshot(f.root)
        let decider = NamedDecider(["Tree": .merge, "Sub": .merge, "Single.txt": .replace])
        let request = TransferRequest(kind: .move, sources: [f.url("src/Tree"), f.url("src/Single.txt")], folder: f.url("dst"))
        let transfer = Transfer(request, environment: f.environment, control: OperationControl(), decider: decider) { _ in }
        try transfer.prepare()
        let entry = UndoEntry(action: .move(2), steps: transfer.run().undo)

        // The new Single.txt is copied back, then the sync before the old one leaves the Trash fails.
        let (remaining, outcome) = f.undo(entry) { runner in runner.syncVolume = { _ in EIO } }

        XCTAssertEqual(outcome.failure?.reason, .other(EIO))
        XCTAssertEqual(outcome.keptOriginals, [f.url("dst/Single.txt")])
        XCTAssertEqual(remaining?.steps, Array(entry.steps.dropLast()))
        XCTAssertEqual(f.text("src/Single.txt"), "s")
        XCTAssertEqual(f.text("dst/Single.txt"), "s", "both stay")

        // The next ⌘Z names the item to remove and changes nothing.
        let stuck = treeSnapshot(f.root)
        let (still, refused) = f.undo(try XCTUnwrap(remaining))
        XCTAssertEqual(refused.failure?.reason, .taken)
        XCTAssertEqual(refused.failure?.url.path, f.url("dst/Single.txt").path)
        XCTAssertEqual(still?.steps, remaining?.steps)
        XCTAssertEqual(treeSnapshot(f.root), stuck)

        // Removed by hand: the next ⌘Z finishes.
        try FileManager.default.removeItem(at: f.url("dst/Single.txt"))
        let (rest, done) = f.undo(try XCTUnwrap(still))
        XCTAssertNil(rest)
        XCTAssertNil(done.failure)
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

    /// R44 (b): a move out of a folder on a drive is undone after the drive was ejected and mounted again, where
    /// the volume gives a lasting identity; where it gives none, the step goes by path.
    func testUndoAfterTheDriveWasMountedAgain() throws {
        try requireDiskTests()
        for fileSystem in ["APFS", "HFS+", "ExFAT"] {
            let f = try TransferFixture()
            try f.temp.folder("here")
            try OwnImage.with(size: "50m", fileSystem: fileSystem) { image in
                try image.assertOwn(try image.volume())
                let folder = image.mountPoint.appendingPathComponent("Ordner")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
                let real = OperationEnvironment(trasher: FakeTrasher(folder: f.trash), partials: f.partials)
                let request = TransferRequest(
                    kind: .move, sources: [folder.appendingPathComponent("a.txt")], folder: f.url("here"))
                let transfer = Transfer(request, environment: real, control: OperationControl(), decider: ScriptedDecider()) { _ in }
                try transfer.prepare()
                let done = transfer.run()
                XCTAssertEqual(done.moved.count, 1, fileSystem)
                guard case .moveBack(_, _, _, _, let bind) = try XCTUnwrap(done.undo.first, fileSystem) else {
                    return XCTFail(fileSystem)
                }
                XCTAssertEqual(bind != nil, fileSystem != "ExFAT", "\(fileSystem): bound where the volume gives ids that last")
                var before = stat()
                XCTAssertEqual(stat(image.mountPoint.path, &before), 0)

                try image.remount()
                try image.assertOwn(try image.volume())
                var after = stat()
                XCTAssertEqual(stat(image.mountPoint.path, &after), 0)
                XCTAssertNotEqual(after.st_dev, before.st_dev, "\(fileSystem): mounted under a new device")

                let runner = UndoRunner(environment: real, control: OperationControl(), decider: ScriptedDecider()) { _ in }
                let (remaining, outcome) = runner.run(UndoEntry(action: .move(1), steps: done.undo))
                XCTAssertNil(remaining, fileSystem)
                XCTAssertNil(outcome.failure, fileSystem)
                XCTAssertEqual(try? String(contentsOf: folder.appendingPathComponent("a.txt"), encoding: .utf8), "a", fileSystem)
            }
        }
    }

    func testUndoCopyOnExFATAfterTagging() throws {
        try requireDiskTests()
        let f = try TransferFixture()
        try f.write("a", "src/Tree/a.txt")
        try OwnImage.with(size: "20m", fileSystem: "ExFAT") { image in
            try image.assertOwn(try image.volume())
            let trash = image.mountPoint.appendingPathComponent("Trash")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
            let real = OperationEnvironment(trasher: FakeTrasher(folder: trash), partials: f.partials)
            let request = TransferRequest(kind: .copy, sources: [f.url("src/Tree")], folder: image.mountPoint)
            let transfer = Transfer(request, environment: real, control: OperationControl(), decider: ScriptedDecider()) { _ in }
            try transfer.prepare()
            let done = transfer.run()
            let copied = image.mountPoint.appendingPathComponent("Tree/a.txt")
            let tag = Array("tagged".utf8)
            XCTAssertEqual(setxattr(copied.path, "com.apple.metadata:_kMDItemUserTags", tag, tag.count, 0, XATTR_NOFOLLOW), 0)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: image.mountPoint.appendingPathComponent("Tree/._a.txt").path),
                "ExFAT keeps the tag in a companion file")

            let runner = UndoRunner(environment: real, control: OperationControl(), decider: ScriptedDecider()) { _ in }
            let (remaining, outcome) = runner.run(UndoEntry(action: .copy(1), steps: done.undo))

            XCTAssertNil(remaining)
            XCTAssertNil(outcome.failure)
            XCTAssertFalse(FileManager.default.fileExists(atPath: image.mountPoint.appendingPathComponent("Tree").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent("Tree/a.txt").path))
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
