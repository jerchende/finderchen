import Darwin
import XCTest

@testable import FinderchenKit

/// Transfers without conflicts: copy, move, receive, sources that cannot go, doubles, progress, cancel.
final class TransferTests: XCTestCase {
    func testCopyIntoOtherFolder() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write("inner", "src/Tree/sub/b.txt")
        try f.temp.folder("dst")
        let before = treeSnapshot(f.url("src"))

        let outcome = try f.run(.copy, ["src/A.txt", "src/Tree"], to: "dst")

        XCTAssertEqual(treeSnapshot(f.url("src")), before, "sources stay as they were")
        XCTAssertEqual(f.text("dst/A.txt"), "a")
        XCTAssertEqual(f.text("dst/Tree/sub/b.txt"), "inner")
        XCTAssertEqual(outcome.placed, [f.url("dst/A.txt"), f.url("dst/Tree")])
        XCTAssertEqual(outcome.undo.count, 2)
        if case .trashCreated(let url, _) = outcome.undo.first { XCTAssertEqual(url, f.url("dst/A.txt")) } else { XCTFail() }
        XCTAssertTrue(outcome.moved.isEmpty)
        XCTAssertFalse(outcome.isCancelled)
        XCTAssertEqual(f.partialLeftovers, [])
        XCTAssertEqual(f.progress.last, TransferProgress(items: 2, totalItems: 2, bytes: 6, totalBytes: 6))
    }

    func testCopyIntoSameFolderMakesCopyName() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write("x", "src/Folder/x.txt")

        try f.run(.copy, ["src/A.txt", "src/Folder"], to: "src")
        let second = try f.run(.copy, ["src/A.txt"], to: "src")

        XCTAssertEqual(f.text("src/A Kopie.txt"), "a")
        XCTAssertEqual(f.text("src/A Kopie 2.txt"), "a")
        XCTAssertEqual(f.text("src/Folder Kopie/x.txt"), "x")
        XCTAssertEqual(f.text("src/A.txt"), "a")
        XCTAssertEqual(second.placed, [f.url("src/A Kopie 2.txt")])
    }

    func testMoveIntoSameFolderDoesNothing() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        let before = treeSnapshot(f.root)

        let outcome = try f.run(.move, ["src/A.txt"], to: "src")

        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(outcome.undo, [])
        XCTAssertTrue(outcome.moved.isEmpty)
        XCTAssertEqual(outcome.placed, [f.url("src/A.txt")])
    }

    func testMoveWithinVolume() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write("b", "src/Tree/b.txt")
        try f.temp.folder("dst")
        let inode = try FileStamp.read(f.url("src/A.txt")).inode

        let outcome = try f.run(.move, ["src/A.txt", "src/Tree"], to: "dst")

        XCTAssertFalse(f.exists("src/A.txt"))
        XCTAssertFalse(f.exists("src/Tree"))
        XCTAssertEqual(try FileStamp.read(f.url("dst/A.txt")).inode, inode, "renamed, not copied")
        XCTAssertEqual(f.text("dst/Tree/b.txt"), "b")
        XCTAssertEqual(outcome.moved.map(\.from), [f.url("src/A.txt"), f.url("src/Tree")])
        XCTAssertEqual(outcome.moved.map(\.to), [f.url("dst/A.txt"), f.url("dst/Tree")])
        XCTAssertEqual(
            outcome.undo,
            [.moveBack(now: f.url("dst/A.txt"), original: f.url("src/A.txt"), originalPath: f.url("src/A.txt").path, stamp: try FileStamp.read(f.url("dst/A.txt")), folder: FolderIdentity(folderOf: f.url("src/A.txt").path)),
             .moveBack(now: f.url("dst/Tree"), original: f.url("src/Tree"), originalPath: f.url("src/Tree").path, stamp: try FileStamp.read(f.url("dst/Tree")), folder: FolderIdentity(folderOf: f.url("src/Tree").path))])
        XCTAssertEqual(f.progress.last, TransferProgress(items: 2, totalItems: 2, bytes: 0, totalBytes: 0))
    }

    func testReceiveUndoTrashesWhatCame() throws {
        let f = try TransferFixture()
        try f.write("promised", "incoming/P.txt")
        try f.temp.folder("dst")

        let outcome = try f.run(.receive, ["incoming/P.txt"], to: "dst")

        XCTAssertEqual(f.text("dst/P.txt"), "promised")
        XCTAssertFalse(f.exists("incoming/P.txt"))
        XCTAssertEqual(outcome.undo, [.trashCreated(f.url("dst/P.txt"), stamp: try TreeStamp.read(f.url("dst/P.txt")))])
        XCTAssertTrue(outcome.moved.isEmpty)
    }

    func testSymlinkSourceIsTheLink() throws {
        let f = try TransferFixture()
        try f.write("target", "src/real.txt")
        try FileManager.default.createSymbolicLink(atPath: f.url("src/link").path, withDestinationPath: "real.txt")
        try f.temp.folder("dst")

        try f.run(.copy, ["src/link"], to: "dst")

        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: f.url("dst/link").path), "real.txt")
    }

    // MARK: - Sources that cannot go

    func testFolderIntoItselfIsRefused() throws {
        let f = try TransferFixture()
        try f.write("x", "Outer/Inner/x.txt")
        try FileManager.default.createSymbolicLink(at: f.url("shortcut"), withDestinationURL: f.url("Outer/Inner"))
        let before = treeSnapshot(f.root)

        for kind in [TransferRequest.Kind.copy, .move] {
            for folder in ["Outer", "Outer/Inner", "shortcut", "OUTER/inner", "outer"] {
                let transfer = f.transfer(kind, ["Outer"], to: folder, decider: ScriptedDecider())
                assertFailure(try transfer.prepare(), .intoItself)
            }
        }
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    func testDoublesAndChildrenOfSourcesGoOnce() throws {
        let f = try TransferFixture()
        try f.write("x", "src/Folder/x.txt")
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")

        let outcome = try f.run(
            .copy, ["src/Folder", "src/A.txt", "src/Folder/x.txt", "src/A.txt", "src/../src/Folder"], to: "dst")

        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: f.url("dst").path)), ["Folder", "A.txt"])
        XCTAssertEqual(outcome.placed.count, 2)
        XCTAssertEqual(f.progress.last?.totalItems, 2)
    }

    func testVanishedSourceAsks() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        let decider = ScriptedDecider(onFailure: { _ in .skip })

        let outcome = try f.run(.copy, ["src/gone.txt", "src/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("src/gone.txt"), reason: .gone)])
        XCTAssertEqual(outcome.skipped, [f.url("src/gone.txt")])
        XCTAssertEqual(f.text("dst/A.txt"), "a")
        XCTAssertNil(outcome.failure)
    }

    func testTargetFolderThatCannotTakeItems() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("closed")
        chmod(f.url("closed").path, 0o555)
        try f.write("file", "plain.txt")
        let before = treeSnapshot(f.root)

        assertFailure(try f.run(.copy, ["src/A.txt"], to: "missing"), .gone)
        assertFailure(try f.run(.copy, ["src/A.txt"], to: "closed"), .noPermission)
        assertFailure(try f.run(.copy, ["src/A.txt"], to: "plain.txt"), .other(ENOTDIR))
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    func testMoveOutOfFolderThatCannotLoseItems() throws {
        let f = try TransferFixture()
        try f.write("a", "closed/A.txt")
        try f.write("b", "open/B.txt")
        try f.temp.folder("dst")
        chmod(f.url("closed").path, 0o555)
        let before = treeSnapshot(f.root)

        // Checked before anything moves, also when another source could go.
        assertFailure(try f.run(.move, ["open/B.txt", "closed/A.txt"], to: "dst"), .noPermission)
        XCTAssertEqual(treeSnapshot(f.root), before)

        // Copying out of it is fine.
        try f.run(.copy, ["closed/A.txt"], to: "dst")
        XCTAssertEqual(f.text("dst/A.txt"), "a")
    }

    func testLockedSourceOfAMoveIsAskedFirst() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        XCTAssertEqual(lchflags(f.url("src/A.txt").path, UInt32(UF_IMMUTABLE)), 0)
        let before = treeSnapshot(f.root)
        let decider = ScriptedDecider(onFailure: { _ in .skip })

        let outcome = try f.run(.move, ["src/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("src/A.txt"), reason: .locked)])
        XCTAssertEqual(decider.conflicts.count, 0, "nothing asked about an item that cannot go")
        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(outcome.skipped, [f.url("src/A.txt")])

        // Copying it is fine, lock included.
        try f.run(.copy, ["src/A.txt"], to: "src")
        XCTAssertEqual(f.text("src/A Kopie.txt"), "new")
    }

    func testHardLinksAreTwoItems() throws {
        let f = try TransferFixture()
        try f.write("shared", "src/x.txt")
        XCTAssertEqual(link(f.url("src/x.txt").path, f.url("src/y.txt").path), 0)
        try f.temp.folder("dst")

        let outcome = try f.run(.copy, ["src/x.txt", "src/y.txt"], to: "dst")

        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: f.url("dst").path)), ["x.txt", "y.txt"])
        XCTAssertEqual(outcome.skipped, [])
    }

    // MARK: - Cancel

    func testCancelKeepsFinishedItemsAndLeavesNoPartial() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write(String(repeating: "b", count: 1000), "src/B.txt")
        try f.temp.folder("dst")
        f.onProgress = { [control = f.control] in if $0.items == 1 { control.cancel() } }

        let outcome = try f.run(.copy, ["src/A.txt", "src/B.txt"], to: "dst")

        XCTAssertTrue(outcome.isCancelled)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(f.text("dst/A.txt"), "a")
        XCTAssertFalse(f.exists("dst/B.txt"))
        XCTAssertEqual(outcome.undo.count, 1)
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testCancelAnswerToAFailureIsTheFailure() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        chmod(f.url("src/A.txt").path, 0)
        let decider = ScriptedDecider(onFailure: { _ in .cancel })

        let outcome = try f.run(.copy, ["src/A.txt"], to: "dst", decider: decider)

        XCTAssertTrue(outcome.isCancelled)
        XCTAssertEqual(outcome.failure?.reason, .noPermission)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url("dst").path), [])
    }
}
