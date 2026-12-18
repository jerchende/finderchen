import Darwin
import XCTest

@testable import FinderchenKit

/// Undo of each kind of action: afterwards the tree looks as before.
final class UndoTests: XCTestCase {
    func testRename() throws {
        let f = try TransferFixture()
        try f.write("a", "dir/Old.txt")
        let before = treeSnapshot(f.root)
        let old = f.url("dir/Old.txt")
        let new = f.url("dir/New.txt")
        try FileMover.move(path: old.path, to: new.path)
        let step = UndoStep.moveBack(now: new, original: old, originalPath: old.path, stamp: try FileStamp.read(new), folder: FolderIdentity(folderOf: old.path))
        let decider = ScriptedDecider()

        let (remaining, outcome) = f.undo(UndoEntry(action: .rename, steps: [step]), decider: decider)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(outcome.moved.map(\.from), [new])
        XCTAssertEqual(outcome.moved.map(\.to), [old])
        XCTAssertEqual(outcome.placed, [old])
        XCTAssertEqual(decider.failures, [], "undo never asks about failures")
    }

    func testRenameOfLetterCaseGoesBack() throws {
        let f = try TransferFixture()
        try f.write("a", "dir/name.txt")
        let old = f.url("dir/name.txt")
        let new = f.url("dir/Name.txt")
        try FileMover.move(path: old.path, to: new.path)
        let step = UndoStep.moveBack(now: new, original: old, originalPath: old.path, stamp: try FileStamp.read(new), folder: FolderIdentity(folderOf: old.path))

        let (remaining, outcome) = f.undo(UndoEntry(action: .rename, steps: [step]))

        XCTAssertNil(remaining, "the same item under another letter case does not occupy its own place")
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(FileChecks.names(atPath: f.url("dir").path), ["name.txt"])
    }

    func testMove() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write("b", "src/Tree/Sub/b.txt")
        try f.temp.folder("dst")
        let before = treeSnapshot(f.root)
        let entry = try f.entry(.move, ["src/A.txt", "src/Tree"], to: "dst")

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(outcome.moved.map(\.to), [f.url("src/Tree"), f.url("src/A.txt")])
        XCTAssertEqual(outcome.placed, [f.url("src/Tree"), f.url("src/A.txt")])
    }

    /// Ruling R42: a move goes back only into the folder it came from, not into another folder at that path.
    func testMoveIsNotUndoneIntoAnotherFolderOfTheSameName() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/A.txt"], to: "dst")
        // The user renames the folder the item came from and makes a new one under the old name.
        try FileMover.move(path: f.url("src").path, to: f.url("renamed").path)
        try f.temp.folder("src")
        let before = treeSnapshot(f.root)

        let (remaining, outcome) = f.undo(entry)

        XCTAssertEqual(remaining, entry, "the step stays")
        XCTAssertEqual(outcome.failure?.reason.stayingItem, f.url("dst/A.txt").path)
        XCTAssertEqual(outcome.failure?.url.path, f.url("src").path)
        XCTAssertEqual(treeSnapshot(f.root), before, "nothing touched")
    }

    /// The folder is replaced after the check, while an earlier step runs: the step refuses all the same.
    func testMoveChecksItsFolderAgainWhenItRuns() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write("b", "other/B.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/A.txt", "other/B.txt"], to: "dst")
        let (remaining, outcome) = f.undo(entry) { runner in
            runner.beforeStep = { step in
                guard case .moveBack(_, let original, _, _, _) = step, original == f.url("src/A.txt") else { return }
                try? FileMover.move(path: f.url("src").path, to: f.url("renamed").path)
                try? FileManager.default.createDirectory(at: f.url("src"), withIntermediateDirectories: false)
            }
        }

        XCTAssertEqual(outcome.failure?.reason.stayingItem, f.url("dst/A.txt").path)
        XCTAssertEqual(outcome.failure?.url.path, f.url("src").path)
        XCTAssertEqual(remaining?.steps.count, 1, "the step of A.txt stays")
        XCTAssertTrue(f.exists("dst/A.txt"))
        XCTAssertEqual(FileChecks.names(atPath: f.url("src").path), [])
        XCTAssertTrue(f.exists("other/B.txt"), "the step before went back")
    }

    /// Ruling R44 (b): the bind survives a remount, which changes `st_dev`: it is the volume's UUID with the file id.
    func testTheBindIsTheVolumeAndTheFileIDNotTheDevice() throws {
        let f = try TransferFixture()
        try f.temp.folder("dir")
        let identity = try XCTUnwrap(FolderIdentity.read(folder: f.url("dir").path), "the test volume gives one")
        var info = stat()
        XCTAssertEqual(stat(f.url("dir").path, &info), 0)
        XCTAssertEqual(identity.fileID, UInt64(info.st_ino))
        let uuid = try f.url("dir").resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        XCTAssertEqual(identity.volume, uuid)
    }

    /// A volume that gives no lasting identity binds nothing: the undo goes by path, as before.
    func testAVolumeWithoutIdentityIsNotBound() throws {
        let f = try TransferFixture()
        f.folderIdentity = { _ in nil }
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/A.txt"], to: "dst")
        guard case .moveBack(_, _, _, _, let folder) = try XCTUnwrap(entry.steps.first) else { return XCTFail() }
        XCTAssertNil(folder)
        try FileMover.move(path: f.url("src").path, to: f.url("renamed").path)
        try f.temp.folder("src")

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(f.text("src/A.txt"), "a")
    }

    /// Rule 2 (R47): a step bound to a folder goes back only when the folder there now is shown to be that one. One
    /// whose identity cannot be read now is not, so the step is refused and nothing is touched.
    func testAFolderWhoseIdentityCannotBeReadNowIsRefused() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/A.txt"], to: "dst")
        f.folderIdentity = { _ in nil }
        let before = treeSnapshot(f.root)

        let (remaining, outcome) = f.undo(entry)

        XCTAssertEqual(remaining, entry, "the step stays")
        XCTAssertEqual(outcome.failure?.reason.stayingItem, f.url("dst/A.txt").path)
        XCTAssertEqual(outcome.failure?.url.path, f.url("src").path)
        XCTAssertEqual(treeSnapshot(f.root), before, "nothing touched")
    }

    /// A folder that undo creates again is the folder of the steps that go into it.
    func testMoveGoesBackIntoAFolderUndoCreatesAgain() throws {
        let f = try TransferFixture()
        try f.write("a", "dir/A.txt")
        let original = f.url("dir/A.txt")
        let now = f.url("A.txt")
        let step = UndoStep.moveBack(
            now: now, original: original, originalPath: original.path, stamp: try FileStamp.read(original),
            folder: FolderIdentity(folderOf: original.path))
        try FileMover.move(path: original.path, to: now.path)
        XCTAssertEqual(rmdir(f.url("dir").path), 0)
        // As recorded: the folder was removed after its item moved; undo runs backwards.
        let entry = UndoEntry(action: .move(1), steps: [step, .recreateFolder(f.url("dir"), path: f.url("dir").path)])

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertTrue(f.exists("dir/A.txt"))
    }

    /// The same when the identity of the folder undo made cannot be read: it is still the folder this undo made, so
    /// its steps go back into it by path.
    func testMoveGoesBackIntoAFolderUndoCreatesAgainAlsoWhenItsIdentityCannotBeRead() throws {
        let f = try TransferFixture()
        try f.write("a", "dir/A.txt")
        let original = f.url("dir/A.txt")
        let now = f.url("A.txt")
        let step = UndoStep.moveBack(
            now: now, original: original, originalPath: original.path, stamp: try FileStamp.read(original),
            folder: FolderIdentity(folderOf: original.path))
        try FileMover.move(path: original.path, to: now.path)
        XCTAssertEqual(rmdir(f.url("dir").path), 0)
        let entry = UndoEntry(action: .move(1), steps: [step, .recreateFolder(f.url("dir"), path: f.url("dir").path)])
        f.folderIdentity = { _ in nil }

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertTrue(f.exists("dir/A.txt"))
    }

    func testTrash() throws {
        let f = try TransferFixture()
        try f.write("a", "dir/A.txt")
        try f.write("b", "dir/Folder/b.txt")
        let before = treeSnapshot(f.root)
        let trasher = FakeTrasher(folder: f.trash)
        let steps = try ["dir/A.txt", "dir/Folder"].map { relative in
            let trashed = try trasher.trash(f.url(relative))
            return UndoStep.moveBack(
                now: trashed, original: f.url(relative), originalPath: f.url(relative).path, stamp: try FileStamp.read(trashed),
                folder: FolderIdentity(folderOf: f.url(relative).path))
        }

        let (remaining, outcome) = f.undo(UndoEntry(action: .trash(2), steps: steps))

        XCTAssertNil(remaining)
        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(outcome.placed, [f.url("dir/Folder"), f.url("dir/A.txt")])
    }

    func testCopyGoesToTheTrash() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write("b", "src/Tree/b.txt")
        try f.temp.folder("dst")
        let before = treeSnapshot(f.root)
        let entry = try f.entry(.copy, ["src/A.txt", "src/Tree"], to: "dst")

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(withoutTrash(treeSnapshot(f.root)), before)
        XCTAssertEqual(f.text("Trash/A.txt"), "a", "never deleted, only moved to the Trash")
        XCTAssertEqual(f.text("Trash/Tree/b.txt"), "b")
        XCTAssertEqual(outcome.moved.count, 0)
    }

    func testNewFolder() throws {
        let f = try TransferFixture()
        try f.temp.folder("dir")
        let before = treeSnapshot(f.root)
        let folder = f.url("dir/New")
        XCTAssertEqual(mkdir(folder.path, 0o755), 0)
        let entry = UndoEntry(action: .newFolder, steps: [.trashCreated(folder, stamp: try TreeStamp.read(folder))])

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(withoutTrash(treeSnapshot(f.root)), before)
        XCTAssertTrue(f.exists("Trash/New"))
    }

    func testWithoutTrashAsksBeforeDeleting() throws {
        for allows in [false, true] {
            let f = try TransferFixture()
            f.trasher = FakeTrasher.unavailable
            try f.temp.folder("dir")
            let folder = f.url("dir/New")
            XCTAssertEqual(mkdir(folder.path, 0o755), 0)
            let entry = UndoEntry(action: .newFolder, steps: [.trashCreated(folder, stamp: try TreeStamp.read(folder))])
            let before = treeSnapshot(f.root)
            let decider = ScriptedDecider(allowsDeletion: allows)

            let (remaining, outcome) = f.undo(entry, decider: decider)

            XCTAssertEqual(decider.deletionRequests, [[folder]])
            if allows {
                XCTAssertNil(remaining)
                XCTAssertFalse(f.exists("dir/New"))
            } else {
                XCTAssertEqual(remaining?.steps, entry.steps, "the step stays for a later try")
                XCTAssertEqual(remaining?.action, .newFolder)
                XCTAssertEqual(treeSnapshot(f.root), before)
                XCTAssertTrue(outcome.isCancelled)
                XCTAssertEqual(outcome.failure?.reason, .noTrash)
            }
        }
    }

    func testReplaceOnAMove() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let before = treeSnapshot(f.root)
        let entry = try f.entry(.move, ["src/A.txt"], to: "dst", decider: ScriptedDecider([(.replace, false)]))

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(treeSnapshot(f.root), before, "the new file is back at its place, the old one out of the Trash")
    }

    func testReplaceOnACopy() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let before = treeSnapshot(f.root)
        let entry = try f.entry(.copy, ["src/A.txt"], to: "dst", decider: ScriptedDecider([(.replace, false)]))

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(withoutTrash(treeSnapshot(f.root)), before)
        XCTAssertEqual(f.text("Trash/A 2.txt"), "new", "the copy went to the Trash beside the old one")
    }

    func testMerge() throws {
        let f = try TransferFixture()
        try f.write("moved", "src/Folder/moved.txt")
        try f.write("new x", "src/Folder/x.txt")
        try f.write("new y", "src/Folder/y.txt")
        try f.write("deep", "src/Folder/Sub/deep.txt")
        try f.write("old x", "dst/Folder/x.txt")
        try f.write("old y", "dst/Folder/y.txt")
        try f.write("foreign", "dst/Folder/Sub/foreign.txt")
        let before = contentSnapshot(f.root)
        let decider = NamedDecider(["Folder": .merge, "Sub": .merge, "x.txt": .replace, "y.txt": .keepBoth])
        let outcome = try {
            let request = TransferRequest(kind: .move, sources: [f.url("src/Folder")], folder: f.url("dst"))
            let merge = Transfer(request, environment: f.environment, control: OperationControl(), decider: decider) { _ in }
            try merge.prepare()
            return merge.run()
        }()
        XCTAssertFalse(f.exists("src/Folder"), "emptied source folders went")
        XCTAssertEqual(f.text("dst/Folder/y 2.txt"), "new y")
        XCTAssertEqual(f.text("Trash/x.txt"), "old x")

        let (remaining, result) = f.undo(UndoEntry(action: .move(1), steps: outcome.undo))

        XCTAssertNil(remaining)
        XCTAssertNil(result.failure)
        XCTAssertEqual(contentSnapshot(f.root), before)
    }

    func testReplaceFailingInTheMiddleContinuesWithRemaining() throws {
        let f = try TransferFixture()
        for name in ["A", "B"] {
            try f.write("new " + name, "src/\(name).txt")
            try f.write("old " + name, "dst/\(name).txt")
        }
        let before = treeSnapshot(f.root)
        let entry = try f.entry(.move, ["src/A.txt", "src/B.txt"], to: "dst", decider: ScriptedDecider([(.replace, true)]))
        XCTAssertEqual(entry.steps.count, 4)
        let intruder = f.url("src/A.txt")

        let (remaining, outcome) = f.undo(entry) { runner in
            // After the check: B goes back, then A finds its old place taken.
            runner.beforeStep = { step in
                if case .moveBack(_, let original, _, _, _) = step, original == intruder {
                    try? Data("foreign".utf8).write(to: intruder)
                }
            }
        }

        XCTAssertEqual(outcome.failure?.reason, .taken)
        XCTAssertEqual(outcome.failure?.url.path, intruder.path)
        XCTAssertEqual(remaining?.steps, Array(entry.steps.prefix(2)), "the steps of A, in their order")
        XCTAssertEqual(remaining?.action, .move(2))
        XCTAssertEqual(f.text("src/B.txt"), "new B")
        XCTAssertEqual(f.text("dst/B.txt"), "old B")
        XCTAssertEqual(f.text("dst/A.txt"), "new A", "A untouched")
        XCTAssertEqual(f.text("src/A.txt"), "foreign", "never overwritten")

        try FileManager.default.removeItem(at: intruder)
        let (rest, again) = f.undo(try XCTUnwrap(remaining))

        XCTAssertNil(rest)
        XCTAssertNil(again.failure)
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    /// Only the check before acting can refuse here: the copy whose step runs last was edited (same size). The step
    /// itself would refuse it too, but only after the other copy had gone to the Trash.
    func testAnEditedCopyStopsTheWholeEntryBeforeAnythingMoves() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write("b", "src/B.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.copy, ["src/A.txt", "src/B.txt"], to: "dst")
        XCTAssertEqual(entry.steps.count, 2)
        // The steps run from the end: the one of A, the first, runs last.
        guard case .trashCreated(let last, _) = entry.steps[0] else { return XCTFail("\(entry.steps)") }
        XCTAssertEqual(last.path, f.url("dst/A.txt").path)
        try Data("x".utf8).write(to: last)
        var steps = 0

        let (remaining, outcome) = f.undo(entry) { runner in runner.beforeStep = { _ in steps += 1 } }

        XCTAssertEqual(outcome.failure?.reason, .changed)
        XCTAssertEqual(outcome.failure?.url.path, last.path)
        XCTAssertEqual(steps, 0, "no step began")
        XCTAssertEqual(remaining?.steps, entry.steps)
        XCTAssertEqual(f.text("dst/A.txt"), "x")
        XCTAssertEqual(f.text("dst/B.txt"), "b", "untouched")
        XCTAssertFalse(f.exists("Trash/B.txt"))
    }

    /// Only the check at run time can refuse here: the copy is edited after the check, right before its step.
    func testACopyEditedAfterTheCheckIsLeftAlone() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.copy, ["src/A.txt"], to: "dst")
        let copy = f.url("dst/A.txt")

        let (remaining, outcome) = f.undo(entry) { runner in
            runner.beforeStep = { step in
                if case .trashCreated(let url, _) = step, url.path == copy.path { try? Data("x".utf8).write(to: copy) }
            }
        }

        XCTAssertEqual(outcome.failure?.reason, .changed)
        XCTAssertEqual(outcome.failure?.url.path, copy.path)
        XCTAssertEqual(remaining?.steps, entry.steps)
        XCTAssertEqual(f.text("dst/A.txt"), "x")
        XCTAssertFalse(f.exists("Trash/A.txt"))
    }

    func testCancelInTheMiddleKeepsTheRest() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.write("b", "src/B.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/A.txt", "src/B.txt"], to: "dst")
        let control = OperationControl()

        let (remaining, outcome) = f.undo(entry, control: control) { runner in
            var seen = 0
            runner.beforeStep = { _ in
                seen += 1
                if seen == 2 { control.cancel() }
            }
        }

        XCTAssertTrue(outcome.isCancelled)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(remaining?.steps, Array(entry.steps.prefix(1)))
        XCTAssertEqual(f.text("src/B.txt"), "b")
        XCTAssertEqual(f.text("dst/A.txt"), "a")
    }

    func testComposedNamesComeBackByteForByte() throws {
        let f = try TransferFixture()
        let root = f.root.path
        let composed = "\u{00DC}ber"
        for folder in ["src", "dst", "src/" + composed, "dst/" + composed] { mkdir(root + "/" + folder, 0o755) }
        f.rawFile(root + "/src/" + composed + ".txt", "file")
        f.rawFile(root + "/src/" + composed + "/" + composed + " inner.txt", "inner")
        let rawBefore = rawTree(root)
        let sources = [composed + ".txt", composed].map { f.root.appendingPathComponent("src/" + $0) }
        let transfer = Transfer(
            TransferRequest(kind: .move, sources: sources, folder: f.url("dst")), environment: f.environment,
            control: OperationControl(), decider: ScriptedDecider([(.merge, false)])) { _ in }
        try transfer.prepare()
        let outcome = transfer.run()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/src/" + composed), "the merged folder was emptied")

        let (remaining, result) = f.undo(UndoEntry(action: .move(2), steps: outcome.undo))

        XCTAssertNil(remaining)
        XCTAssertNil(result.failure)
        XCTAssertEqual(rawTree(root), rawBefore, "file, recreated folder and child keep their composed names")
    }

    /// Relative paths of everything below `root` as raw bytes.
    private func rawTree(_ root: String) -> Set<[UInt8]> {
        var result: Set<[UInt8]> = []
        var pending = [""]
        while let relative = pending.popLast() {
            for name in FileChecks.names(atPath: root + relative) ?? [] {
                let path = relative + "/" + name
                result.insert(Array(path.utf8))
                if let info = FileChecks.info(root + path), FileChecks.isFolder(info) { pending.append(path) }
            }
        }
        return result
    }

    // MARK: - History

    func testHistoryKeepsTheNewestHundred() {
        var history = UndoHistory()
        for index in 0..<105 {
            history.push(UndoEntry(action: .move(index), steps: [.recreateFolder(URL(fileURLWithPath: "/x"), path: "/x")]))
        }
        history.push(UndoEntry(action: .copy(1), steps: []))

        XCTAssertEqual(history.last?.action, .move(104), "an entry without steps is never stored")
        var count = 0
        var oldest: UndoEntry.Action?
        while let entry = history.takeLast() {
            count += 1
            oldest = entry.action
        }
        XCTAssertEqual(count, 100)
        XCTAssertEqual(oldest, .move(5))
        XCTAssertNil(history.last)
    }
}
