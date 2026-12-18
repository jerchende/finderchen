import Darwin
import XCTest

@testable import FinderchenKit

/// Conflicts: asked before anything changes, answered per pair, replaced only into the Trash.
final class TransferConflictTests: XCTestCase {
    private func names(_ f: TransferFixture, _ folder: String) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: f.url(folder).path)) ?? [])
    }

    // MARK: - Asking

    func testPrepareAsksAllConflictsFirstAndChangesNothing() throws {
        let f = try TransferFixture()
        try f.write("new a", "src/A.txt")
        try f.write("new b", "src/B.txt")
        try f.write("new inner", "src/Folder/inner.txt")
        try f.write("new other", "src/Folder/other.txt")
        try f.write("old a", "dst/A.txt")
        try f.write("old b", "dst/B.txt")
        try f.write("old inner", "dst/Folder/inner.txt")
        let before = treeSnapshot(f.root)
        var unchangedWhileAsking = true
        let decider = ScriptedDecider(
            [(.keepBoth, false), (.skip, false), (.merge, false), (.replace, false)],
            onConflict: { _ in if treeSnapshot(f.root) != before { unchangedWhileAsking = false } })
        let transfer = f.transfer(.copy, ["src/A.txt", "src/B.txt", "src/Folder"], to: "dst", decider: decider)

        try transfer.prepare()

        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertTrue(unchangedWhileAsking)
        XCTAssertEqual(decider.conflicts.map(\.source.url.lastPathComponent), ["A.txt", "B.txt", "Folder", "inner.txt"])
        XCTAssertEqual(decider.conflicts.map(\.pair), [.files, .files, .folders, .files])
        XCTAssertEqual(decider.conflicts.map(\.hasMore), [true, true, false, false])
        XCTAssertEqual(decider.conflicts[0].target.size, 5)
        XCTAssertEqual(decider.conflicts[2].target.kind, .folder)

        let outcome = transfer.run()

        XCTAssertEqual(decider.conflicts.count, 4, "nothing asked twice")
        XCTAssertEqual(f.text("dst/A.txt"), "old a")
        XCTAssertEqual(f.text("dst/A 2.txt"), "new a")
        XCTAssertEqual(f.text("dst/B.txt"), "old b")
        XCTAssertEqual(f.text("dst/Folder/inner.txt"), "new inner")
        XCTAssertEqual(f.text("dst/Folder/other.txt"), "new other")
        XCTAssertEqual(f.text("Trash/inner.txt"), "old inner")
        XCTAssertEqual(outcome.skipped, [f.url("src/B.txt")])
        XCTAssertEqual(outcome.placed, [f.url("dst/A 2.txt"), f.url("dst/Folder")])
    }

    func testCancelAtAConflictChangesNothing() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("new", "src/B.txt")
        try f.write("old", "dst/A.txt")
        try f.write("old", "dst/B.txt")
        let before = treeSnapshot(f.root)
        let decider = ScriptedDecider([(.replace, false), nil])

        XCTAssertThrowsError(try f.run(.move, ["src/A.txt", "src/B.txt"], to: "dst", decider: decider)) {
            XCTAssertTrue($0 is Cancelled)
        }
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    func testForAllHoldsOnlyForTheSamePair() throws {
        let f = try TransferFixture()
        try f.write("new 1", "src/1.txt")
        try f.write("new 2", "src/2.txt")
        try f.write("new", "src/Folder/x.txt")
        try f.write("new 3", "src/3.txt")
        try f.write("old 1", "dst/1.txt")
        try f.write("old 2", "dst/2.txt")
        try f.write("old", "dst/Folder/y.txt")
        try f.write("old 3", "dst/3.txt")
        let decider = ScriptedDecider([(.replace, true), (.keepBoth, false)])

        try f.run(.copy, ["src/1.txt", "src/2.txt", "src/Folder", "src/3.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.conflicts.map(\.pair), [.files, .folders])
        XCTAssertEqual(f.text("dst/2.txt"), "new 2")
        XCTAssertEqual(f.text("dst/3.txt"), "new 3")
        XCTAssertEqual(f.text("dst/Folder/y.txt"), "old", "replacing files never replaces a folder unasked")
        XCTAssertEqual(f.text("dst/Folder 2/x.txt"), "new")
    }

    func testMergeDoesNotFitFilesAndKeepsBoth() throws {
        let f = try TransferFixture()
        try f.write("new 1", "src/1.txt")
        try f.write("new 2", "src/2.txt")
        try f.write("old 1", "dst/1.txt")
        try f.write("old 2", "dst/2.txt")
        let decider = ScriptedDecider([(.merge, true), (.merge, false)])

        try f.run(.copy, ["src/1.txt", "src/2.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.conflicts.count, 2, "merge is not stored for files")
        XCTAssertEqual(names(f, "dst"), ["1.txt", "1 2.txt", "2.txt", "2 2.txt"])
    }

    func testOtherUnicodeFormIsTheSameName() throws {
        let f = try TransferFixture()
        try f.temp.folder("src")
        try f.temp.folder("dst")
        // Written with exact bytes: a URL would turn both into the decomposed form.
        let composed = f.root.path + "/src/\u{00DC}ber.txt"
        let decomposed = f.root.path + "/dst/U\u{0308}ber.txt"
        XCTAssertTrue(FileManager.default.createFile(atPath: composed, contents: Data("new".utf8)))
        let fd = open(decomposed, O_CREAT | O_WRONLY | O_EXCL, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        _ = "old".withCString { write(fd, $0, 3) }
        close(fd)
        let decider = ScriptedDecider([(.skip, false)])

        let outcome = try f.run(.copy, ["src/\u{00DC}ber.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.conflicts.count, 1)
        XCTAssertEqual(names(f, "dst").count, 1)
        XCTAssertEqual(outcome.skipped.count, 1)
    }

    // MARK: - Answers

    func testReplaceTrashesTheOldFile() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let decider = ScriptedDecider([(.replace, false)])

        let outcome = try f.run(.move, ["src/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(f.text("dst/A.txt"), "new")
        XCTAssertEqual(f.text("Trash/A.txt"), "old")
        XCTAssertFalse(f.exists("src/A.txt"))
        XCTAssertEqual(
            outcome.undo,
            [.moveBack(now: f.url("Trash/A.txt"), original: f.url("dst/A.txt"), originalPath: f.url("dst/A.txt").path, stamp: try FileStamp.read(f.url("Trash/A.txt")), folder: FolderIdentity(folderOf: f.url("dst/A.txt").path)),
             .moveBack(now: f.url("dst/A.txt"), original: f.url("src/A.txt"), originalPath: f.url("src/A.txt").path, stamp: try FileStamp.read(f.url("dst/A.txt")), folder: FolderIdentity(folderOf: f.url("src/A.txt").path))])
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testKeepBoth() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("new", "src/Folder/x.txt")
        try f.write("old", "dst/A.txt")
        try f.write("old", "dst/Folder/x.txt")
        let decider = ScriptedDecider([(.keepBoth, false), (.keepBoth, false)])

        let outcome = try f.run(.copy, ["src/A.txt", "src/Folder"], to: "dst", decider: decider)

        XCTAssertEqual(f.text("dst/A.txt"), "old")
        XCTAssertEqual(f.text("dst/A 2.txt"), "new")
        XCTAssertEqual(f.text("dst/Folder/x.txt"), "old")
        XCTAssertEqual(f.text("dst/Folder 2/x.txt"), "new")
        XCTAssertEqual(outcome.placed, [f.url("dst/A 2.txt"), f.url("dst/Folder 2")])
    }

    func testSkipChangesNothing() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let before = treeSnapshot(f.root)

        let outcome = try f.run(.move, ["src/A.txt"], to: "dst", decider: ScriptedDecider([(.skip, false)]))

        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(outcome.skipped, [f.url("src/A.txt")])
        XCTAssertEqual(outcome.undo, [])
    }

    func testMergeKeepsForeignFiles() throws {
        let f = try TransferFixture()
        try f.write("new", "src/Folder/new.txt")
        try f.write("new deep", "src/Folder/Sub/deep.txt")
        try f.write("foreign", "dst/Folder/foreign.txt")
        try f.write("foreign deep", "dst/Folder/Sub/foreign.txt")

        let outcome = try f.run(.move, ["src/Folder"], to: "dst", decider: ScriptedDecider([(.merge, false), (.merge, false)]))

        XCTAssertEqual(names(f, "dst/Folder"), ["foreign.txt", "new.txt", "Sub"])
        XCTAssertEqual(names(f, "dst/Folder/Sub"), ["foreign.txt", "deep.txt"])
        XCTAssertFalse(f.exists("src/Folder"), "the emptied source folder goes")
        XCTAssertEqual(outcome.undo.last, .recreateFolder(f.url("src/Folder"), path: f.url("src/Folder").path))
        XCTAssertEqual(outcome.undo.count, 4, "two files, the emptied Sub and the emptied Folder")
        XCTAssertEqual(Set(outcome.moved.map(\.to.lastPathComponent)), ["new.txt", "deep.txt"])
        XCTAssertEqual(outcome.placed, [f.url("dst/Folder")])
    }

    // MARK: - Replace never loses the source

    func testReplaceNeverTrashesTheSource() throws {
        let f = try TransferFixture()
        try f.write("deep", "top/a/b/a/x.txt")
        try f.write("beside", "top/a/other.txt")
        let before = treeSnapshot(f.root)

        for kind in [TransferRequest.Kind.move, .copy] {
            let decider = ScriptedDecider([(.replace, false)])
            assertFailure(try f.run(kind, ["top/a/b/a"], to: "top", decider: decider), .containsSource)
            XCTAssertEqual(treeSnapshot(f.root), before)
        }
    }

    func testReplacingAFolderThatHoldsAnotherSourceIsRefused() throws {
        let f = try TransferFixture()
        try f.write("new", "src/Folder/x.txt")
        try f.write("inside", "dst/Folder/keep.txt")
        try f.write("other", "elsewhere/A.txt")
        let before = treeSnapshot(f.root)
        let decider = ScriptedDecider([(.replace, false)])

        assertFailure(try f.run(.copy, ["src/Folder", "dst/Folder/keep.txt"], to: "dst", decider: decider), .containsSource)
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    func testFailedCopyLeavesOldFileAlone() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        chmod(f.url("src/A.txt").path, 0)
        let before = treeSnapshot(f.root)
        let decider = ScriptedDecider([(.replace, false)], onFailure: { _ in .skip })

        let outcome = try f.run(.copy, ["src/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.failures.map(\.reason), [.noPermission])
        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(outcome.skipped, [f.url("src/A.txt")])
    }

    func testFailedPlacementBringsTheOldOneBack() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let before = treeSnapshot(f.url("dst"))
        let decider = ScriptedDecider([(.replace, false)], onFailure: { _ in .skip })
        let transfer = f.transfer(.move, ["src/A.txt"], to: "dst", decider: decider)
        // Locked after the checks: the Trash takes the old one, then the new one cannot be renamed.
        transfer.beforeTakingOldName = { _ in lchflags(f.url("src/A.txt").path, UInt32(UF_IMMUTABLE)) }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(decider.failures.map(\.reason), [.locked])
        XCTAssertEqual(treeSnapshot(f.url("dst")), before, "the old file is back where it was")
        XCTAssertEqual(names(f, "Trash"), [])
        XCTAssertEqual(f.text("src/A.txt"), "new")
        XCTAssertEqual(outcome.undo, [])
    }

    func testNoTrashAsksBeforeDeletingForGood() throws {
        for allowed in [true, false] {
            let f = try TransferFixture()
            f.trasher = FakeTrasher.unavailable
            try f.write("new", "src/Folder/new.txt")
            try f.write("old", "dst/Folder/old.txt")
            let before = treeSnapshot(f.root)
            let decider = ScriptedDecider([(.replace, false)], allowsDeletion: allowed)

            let outcome = try f.run(.copy, ["src/Folder"], to: "dst", decider: decider)

            XCTAssertEqual(decider.deletionRequests, [[f.url("dst/Folder")]])
            if allowed {
                XCTAssertEqual(names(f, "dst/Folder"), ["new.txt"])
                XCTAssertEqual(outcome.undo.count, 1, "only the copy can be undone")
            } else {
                XCTAssertEqual(treeSnapshot(f.root), before)
                XCTAssertEqual(outcome.skipped, [f.url("src/Folder")])
            }
            XCTAssertEqual(names(f, "dst"), ["Folder"])
            XCTAssertEqual(f.partialLeftovers, [])
        }
    }

    // MARK: - On the way

    func testConflictAppearingLater() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.temp.folder("dst")
        let decider = ScriptedDecider([(.keepBoth, false)])
        let transfer = f.transfer(.move, ["src/A.txt"], to: "dst", decider: decider)
        try transfer.prepare()
        XCTAssertEqual(decider.conflicts.count, 0)
        try f.write("arrived", "dst/A.txt")

        let outcome = transfer.run()

        XCTAssertEqual(decider.conflicts.map(\.target.url), [f.url("dst/A.txt")])
        XCTAssertEqual(f.text("dst/A.txt"), "arrived")
        XCTAssertEqual(f.text("dst/A 2.txt"), "new")
        XCTAssertEqual(outcome.placed, [f.url("dst/A 2.txt")])
    }

    func testReplacedTargetIsAskedAgain() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("seen", "dst/A.txt")
        let decider = ScriptedDecider([(.replace, false), (.skip, false)])
        let transfer = f.transfer(.copy, ["src/A.txt"], to: "dst", decider: decider)
        try transfer.prepare()
        // Another item takes the name after the user answered for the first one.
        try FileManager.default.removeItem(at: f.url("dst/A.txt"))
        try f.write("someone else's", "dst/A.txt")

        _ = transfer.run()

        XCTAssertEqual(decider.conflicts.count, 2)
        XCTAssertEqual(f.text("dst/A.txt"), "someone else's")
        XCTAssertEqual(names(f, "Trash"), [])
    }
}
