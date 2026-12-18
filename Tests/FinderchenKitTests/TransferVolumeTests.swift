import Darwin
import XCTest

@testable import FinderchenKit

/// Moves across volumes: the original goes only once the copy is complete and only what is unchanged.
/// Without images the other volume is pretended with `isSameVolume`; the disk tests use real images.
final class TransferVolumeTests: XCTestCase {
    private func acrossFixture() throws -> TransferFixture {
        let f = try TransferFixture()
        f.isSameVolume = { _, _ in false }
        try f.write("a", "src/Tree/a.txt")
        try f.write("b", "src/Tree/Sub/b.txt")
        try f.write("c", "src/Tree/Sub/c.txt")
        try f.temp.folder("dst")
        return f
    }

    private func move(
        _ f: TransferFixture, _ sources: [String] = ["src/Tree"], decider: ScriptedDecider = ScriptedDecider(),
        before: ((URL) -> Void)? = nil
    ) throws -> OperationOutcome {
        let transfer = f.transfer(.move, sources, to: "dst", decider: decider)
        transfer.beforeRemovingOriginals = before
        try transfer.prepare()
        return transfer.run()
    }

    func testMoveAcrossVolumesRemovesOriginals() throws {
        let f = try acrossFixture()
        let inode = try FileStamp.read(f.url("src/Tree/a.txt")).inode

        let outcome = try move(f)

        XCTAssertFalse(f.exists("src/Tree"))
        XCTAssertEqual(f.text("dst/Tree/Sub/c.txt"), "c")
        XCTAssertNotEqual(try FileStamp.read(f.url("dst/Tree/a.txt")).inode, inode, "copied, not renamed")
        XCTAssertEqual(outcome.moved.map(\.to), [f.url("dst/Tree")])
        XCTAssertEqual(outcome.keptOriginals, [])
        XCTAssertEqual(
            outcome.undo,
            [.moveBack(now: f.url("dst/Tree"), original: f.url("src/Tree"), originalPath: f.url("src/Tree").path, stamp: try FileStamp.read(f.url("dst/Tree")), folder: FolderIdentity(folderOf: f.url("src/Tree").path))])
        XCTAssertEqual(f.progress.last, TransferProgress(items: 1, totalItems: 1, bytes: 3, totalBytes: 3))
        XCTAssertEqual(f.partialLeftovers, [])
    }

    /// An edit in place of the same size: same inode, same size, only the stamp (here the modification date) tells.
    func testChangedOriginalSurvives() throws {
        let f = try acrossFixture()
        let path = f.url("src/Tree/Sub/b.txt").path
        let before = try FileStamp.read(f.url("src/Tree/Sub/b.txt"))

        let outcome = try move(f) { _ in
            guard let handle = FileHandle(forWritingAtPath: path) else { return }
            handle.write(Data("B".utf8))
            try? handle.close()
            // A date of its own, so that a coarse clock cannot leave the stamp as it was.
            var times = [timeval(tv_sec: 1_000_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000_000, tv_usec: 0)]
            utimes(path, &times)
        }

        let after = try FileStamp.read(f.url("src/Tree/Sub/b.txt"))
        XCTAssertEqual(after.inode, before.inode, "the same file")
        XCTAssertEqual(after.size, before.size, "of the same size")
        XCTAssertEqual(f.text("src/Tree/Sub/b.txt"), "B")
        XCTAssertEqual(f.text("dst/Tree/Sub/b.txt"), "b")
        XCTAssertFalse(f.exists("src/Tree/a.txt"), "unchanged ones went")
        XCTAssertEqual(outcome.keptOriginals, [f.url("src/Tree")])
        XCTAssertTrue(outcome.moved.isEmpty)
    }

    func testNewFileInSourceFolderSurvives() throws {
        let f = try acrossFixture()

        let outcome = try move(f) { _ in try? Data("new".utf8).write(to: f.url("src/Tree/Sub/new.txt")) }

        XCTAssertEqual(f.text("src/Tree/Sub/new.txt"), "new")
        XCTAssertFalse(f.exists("dst/Tree/Sub/new.txt"))
        XCTAssertEqual(outcome.keptOriginals, [f.url("src/Tree")])
    }

    func testSkippedFileKeepsWholeOriginal() throws {
        let f = try acrossFixture()
        chmod(f.url("src/Tree/Sub/c.txt").path, 0)
        let before = treeSnapshot(f.url("src"))
        let decider = ScriptedDecider(onFailure: { _ in .skip })

        let outcome = try move(f, decider: decider)

        XCTAssertEqual(treeSnapshot(f.url("src")), before)
        XCTAssertEqual(f.text("dst/Tree/Sub/b.txt"), "b")
        XCTAssertEqual(outcome.skipped, [f.url("src/Tree/Sub/c.txt")])
        XCTAssertEqual(outcome.keptOriginals, [f.url("src/Tree")])
        XCTAssertEqual(outcome.undo, [.trashCreated(f.url("dst/Tree"), stamp: try TreeStamp.read(f.url("dst/Tree")))])
    }

    func testCancelKeepsOriginals() throws {
        let f = try acrossFixture()
        let before = treeSnapshot(f.url("src"))
        f.onProgress = { [control = f.control] in if $0.bytes > 0 { control.cancel() } }

        let outcome = try move(f)

        XCTAssertTrue(outcome.isCancelled)
        XCTAssertEqual(treeSnapshot(f.url("src")), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url("dst").path), [])
        XCTAssertEqual(outcome.undo, [])
    }

    func testLockedOriginalIsReported() throws {
        let f = try acrossFixture()
        XCTAssertEqual(lchflags(f.url("src/Tree/Sub/b.txt").path, UInt32(UF_IMMUTABLE)), 0)

        let outcome = try move(f)

        XCTAssertEqual(f.text("src/Tree/Sub/b.txt"), "b")
        XCTAssertEqual(f.text("dst/Tree/Sub/b.txt"), "b")
        XCTAssertEqual(outcome.keptOriginals, [f.url("src/Tree")])
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.undo, [], "with a part of the original left, there is nothing to undo")
    }

    func testOriginalThatCannotGoIsRefusedBeforeCopying() throws {
        let f = try acrossFixture()
        chmod(f.url("src").path, 0o555)
        let before = treeSnapshot(f.root)

        assertFailure(try move(f), .noPermission)
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    func testMergeAcrossVolumes() throws {
        let f = try acrossFixture()
        try f.write("foreign", "dst/Tree/Sub/foreign.txt")

        let outcome = try move(f, decider: ScriptedDecider([(.merge, false), (.merge, false)]))

        XCTAssertFalse(f.exists("src/Tree"))
        XCTAssertEqual(f.text("dst/Tree/Sub/foreign.txt"), "foreign")
        XCTAssertEqual(f.text("dst/Tree/Sub/b.txt"), "b")
        XCTAssertEqual(Set(outcome.moved.map(\.to.lastPathComponent)), ["a.txt", "b.txt", "c.txt"])
        XCTAssertEqual(outcome.undo.last, .recreateFolder(f.url("src/Tree"), path: f.url("src/Tree").path))
        XCTAssertEqual(f.progress.last?.totalItems, 3)
    }

    func testReplaceAcrossVolumes() throws {
        let f = try acrossFixture()
        try f.write("old", "dst/Tree/old.txt")

        let outcome = try move(f, decider: ScriptedDecider([(.replace, false)]))

        XCTAssertFalse(f.exists("src/Tree"))
        XCTAssertEqual(f.text("dst/Tree/a.txt"), "a")
        XCTAssertEqual(f.text("Trash/Tree/old.txt"), "old")
        XCTAssertEqual(outcome.undo.count, 2)
    }

    // MARK: - Real volumes (FINDERCHEN_DISK_TESTS=1)

    private func moveTree(from source: URL, to folder: URL, environment: OperationEnvironment, file: StaticString = #filePath, line: UInt = #line) throws -> OperationOutcome {
        let transfer = Transfer(
            TransferRequest(kind: .move, sources: [source], folder: folder), environment: environment,
            control: OperationControl(), decider: ScriptedDecider(onFailure: { failure in
                XCTFail("\(failure)", file: file, line: line)
                return .cancel
            }), progress: { _ in })
        try transfer.prepare()
        return transfer.run()
    }

    func testMovesToOtherDrives() throws {
        try requireDiskTests()
        for fileSystem in ["APFS", "HFS+", "ExFAT"] {
            let f = try TransferFixture()
            try f.write("a", "src/Tree/a.txt")
            try f.write("b", "src/Tree/Sub/b.txt")
            try f.write("x", "src/Single.txt")
            try OwnImage.with(size: "50m", fileSystem: fileSystem) { image in
                try image.assertOwn(try image.volume())
                let real = OperationEnvironment(trasher: FakeTrasher(folder: f.trash), partials: f.partials)
                XCTAssertFalse(real.isSameVolume(f.url("src/Tree"), image.mountPoint), fileSystem)

                let there = try moveTree(from: f.url("src/Tree"), to: image.mountPoint, environment: real)
                XCTAssertFalse(f.exists("src/Tree"), fileSystem)
                XCTAssertEqual(try String(contentsOf: image.mountPoint.appendingPathComponent("Tree/Sub/b.txt"), encoding: .utf8), "b")
                XCTAssertEqual(there.keptOriginals, [], fileSystem)
                XCTAssertEqual(there.moved.count, 1, fileSystem)

                // And back again.
                let back = try moveTree(from: image.mountPoint.appendingPathComponent("Tree"), to: f.url("src"), environment: real)
                XCTAssertEqual(f.text("src/Tree/a.txt"), "a", fileSystem)
                XCTAssertEqual(back.keptOriginals, [], fileSystem)
                XCTAssertFalse(FileManager.default.fileExists(atPath: image.mountPoint.appendingPathComponent("Tree").path))

                // A wrong "same volume" answer: the rename fails with EXDEV and it copies instead.
                var wrong = real
                wrong.isSameVolume = { _, _ in true }
                let fallback = try moveTree(from: f.url("src/Single.txt"), to: image.mountPoint, environment: wrong)
                XCTAssertFalse(f.exists("src/Single.txt"), fileSystem)
                XCTAssertEqual(try String(contentsOf: image.mountPoint.appendingPathComponent("Single.txt"), encoding: .utf8), "x")
                XCTAssertEqual(fallback.moved.count, 1, fileSystem)
                XCTAssertEqual(
                    (try? FileManager.default.contentsOfDirectory(atPath: image.mountPoint.path))?
                        .filter { PartialNames.matches($0) }, [], fileSystem)
            }
        }
    }

    func testFullDriveLeavesNothingAndRetryWorks() throws {
        try requireDiskTests()
        let f = try TransferFixture()
        let big = f.url("big.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: Data(repeating: 7, count: 40 << 20)))
        try OwnImage.with(size: "20m", fileSystem: "ExFAT") { image in
            let environment = OperationEnvironment(trasher: FakeTrasher(folder: f.trash), partials: f.partials)
            let request = TransferRequest(kind: .copy, sources: [big], folder: image.mountPoint)
            let decider = ScriptedDecider(onFailure: { _ in .skip })
            let transfer = Transfer(request, environment: environment, control: OperationControl(), decider: decider) { _ in }
            try transfer.prepare()
            let outcome = transfer.run()

            XCTAssertEqual(decider.failures.map(\.reason), [.volumeFull])
            XCTAssertEqual(outcome.skipped, [big])
            let left = try FileManager.default.contentsOfDirectory(atPath: image.mountPoint.path).filter { !$0.hasPrefix(".") || PartialNames.matches($0) }
            XCTAssertEqual(left, [], "no rest on the drive")
        }

        // Retry after making room: a filler takes the space, the handler removes it and retries.
        let small = f.url("small.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: small.path, contents: Data(repeating: 3, count: 8 << 20)))
        try OwnImage.with(size: "20m", fileSystem: "ExFAT") { image in
            let filler = image.mountPoint.appendingPathComponent("filler.bin")
            XCTAssertTrue(FileManager.default.createFile(atPath: filler.path, contents: Data(repeating: 1, count: 14 << 20)))
            let environment = OperationEnvironment(trasher: FakeTrasher(folder: f.trash), partials: f.partials)
            let decider = ScriptedDecider(onFailure: { failure in
                guard failure.reason == .volumeFull else { return .cancel }
                try? FileManager.default.removeItem(at: filler)
                return .retry
            })
            let transfer = Transfer(
                TransferRequest(kind: .copy, sources: [small], folder: image.mountPoint), environment: environment,
                control: OperationControl(), decider: decider) { _ in }
            try transfer.prepare()
            let outcome = transfer.run()

            XCTAssertEqual(decider.failures.map(\.reason), [.volumeFull])
            XCTAssertFalse(outcome.isCancelled)
            let copied = image.mountPoint.appendingPathComponent("small.bin")
            XCTAssertEqual(FileManager.default.contents(atPath: copied.path), Data(repeating: 3, count: 8 << 20))
        }
    }

    func testForcedEjectDuringCopyFailsAndKeepsOriginal() throws {
        try requireDiskTests()
        let f = try TransferFixture()
        let big = f.url("big.bin")
        let content = Data((0..<(64 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: content))
        try OwnImage.with(size: "100m", fileSystem: "HFS+") { image in
            try image.assertOwn(try image.volume())
            let device = image.device
            let environment = OperationEnvironment(trasher: FakeTrasher(folder: f.trash), partials: f.partials)
            let decider = ScriptedDecider(onFailure: { _ in .cancel })
            var ejected = false
            let transfer = Transfer(
                TransferRequest(kind: .move, sources: [big], folder: image.mountPoint), environment: environment,
                control: OperationControl(), decider: decider
            ) { progress in
                guard !ejected, progress.bytes > 0 else { return }
                ejected = true
                _ = try? OwnImage.hdiutil(["detach", "-force", "/dev/" + device])
            }
            try transfer.prepare()
            let done = expectation(description: "transfer ends")
            nonisolated(unsafe) var outcome = OperationOutcome()
            Thread.detachNewThread {
                outcome = transfer.run()
                done.fulfill()
            }
            wait(for: [done], timeout: 120)

            XCTAssertTrue(ejected)
            XCTAssertFalse(image.isAttached)
            XCTAssertTrue(outcome.isCancelled)
            XCTAssertNotNil(outcome.failure)
            XCTAssertEqual(FileManager.default.contents(atPath: big.path), content, "original complete")
        }
    }
}
