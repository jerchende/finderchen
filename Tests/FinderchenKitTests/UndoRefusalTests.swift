import Darwin
import XCTest

@testable import FinderchenKit

/// Undo after somebody else changed things: refused before anything changes, with the reason.
final class UndoRefusalTests: XCTestCase {
    private func moved(_ f: TransferFixture) throws -> UndoEntry {
        try f.write("a", "src/A.txt")
        try f.write("b", "src/B.txt")
        try f.temp.folder("dst")
        return try f.entry(.move, ["src/A.txt", "src/B.txt"], to: "dst")
    }

    /// Undoes and checks that it was refused for `reason` at `url` and nothing changed.
    private func assertRefused(
        _ f: TransferFixture, _ entry: UndoEntry, _ reason: FileFailure.Reason, at url: URL,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let before = treeSnapshot(f.root)
        let decider = ScriptedDecider()

        let (remaining, outcome) = f.undo(entry, decider: decider)

        XCTAssertEqual(outcome.failure?.reason, reason, file: file, line: line)
        XCTAssertEqual(outcome.failure?.url.path, url.path, file: file, line: line)
        XCTAssertEqual(remaining?.steps, entry.steps, "the whole entry stays", file: file, line: line)
        XCTAssertEqual(remaining?.action, entry.action, file: file, line: line)
        XCTAssertEqual(treeSnapshot(f.root), before, "nothing changed", file: file, line: line)
        XCTAssertTrue(outcome.moved.isEmpty && outcome.placed.isEmpty, file: file, line: line)
        XCTAssertEqual(decider.failures, [], file: file, line: line)
        XCTAssertEqual(f.partialLeftovers, [], file: file, line: line)
    }

    func testOccupiedPlaceOfTheLastStepStopsTheFirst() throws {
        let f = try TransferFixture()
        let entry = try moved(f)
        // B is undone first and would be fine; A is checked before anything moves.
        try f.write("foreign", "src/A.txt")

        assertRefused(f, entry, .taken, at: f.url("src/A.txt"))
        XCTAssertEqual(f.text("dst/B.txt"), "b")
    }

    func testGoneItem() throws {
        let f = try TransferFixture()
        let entry = try moved(f)
        try FileManager.default.removeItem(at: f.url("dst/B.txt"))

        assertRefused(f, entry, .gone, at: f.url("dst/B.txt"))
    }

    func testReplacedItemIsChanged() throws {
        let f = try TransferFixture()
        let entry = try moved(f)
        var created = birthTime(f.url("dst/B.txt"))
        try FileManager.default.removeItem(at: f.url("dst/B.txt"))
        try f.write("b", "dst/B.txt")  // same name and contents, another inode
        created.tv_sec -= 1  // and created at another time: not a saved version of B
        setBirthTime(f.url("dst/B.txt"), created)

        assertRefused(f, entry, .changed, at: f.url("dst/B.txt"))
    }

    func testEditedCopyIsChanged() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.copy, ["src/A.txt"], to: "dst")
        let handle = try FileHandle(forWritingTo: f.url("dst/A.txt"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" edited".utf8))
        try handle.close()

        assertRefused(f, entry, .changed, at: f.url("dst/A.txt"))
    }

    func testFilledNewFolderIsChanged() throws {
        let f = try TransferFixture()
        try f.temp.folder("dir")
        let folder = f.url("dir/New")
        XCTAssertEqual(mkdir(folder.path, 0o755), 0)
        let entry = UndoEntry(action: .newFolder, steps: [.trashCreated(folder, stamp: try TreeStamp.read(folder))])
        try f.write("mine", "dir/New/note.txt")

        assertRefused(f, entry, .changed, at: folder)
    }

    func testEditedMovedDocumentStillGoesBack() throws {
        let f = try TransferFixture()
        let entry = try moved(f)
        try Data("edited and longer".utf8).write(to: f.url("dst/A.txt"))

        let (remaining, outcome) = f.undo(entry)

        XCTAssertNil(remaining)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(f.text("src/A.txt"), "edited and longer")
        XCTAssertEqual(f.text("src/B.txt"), "b")
    }

    func testRenamedFolderAboveIsRefused() throws {
        let f = try TransferFixture()
        try f.write("a", "src/Tree/a.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/Tree"], to: "dst")
        try FileMover.move(f.url("dst"), to: f.url("dst2"))

        assertRefused(f, entry, .gone, at: f.url("dst/Tree"))
    }

    func testMissingOldFolderIsGone() throws {
        let f = try TransferFixture()
        try f.write("a", "src/Inner/A.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/Inner/A.txt"], to: "dst")
        try FileManager.default.removeItem(at: f.url("src/Inner"))

        assertRefused(f, entry, .gone, at: f.url("src/Inner"))
    }

    func testRecreatedFolderPlaceTaken() throws {
        let f = try TransferFixture()
        try f.write("x", "src/Folder/x.txt")
        try f.temp.folder("dst/Folder")
        let entry = try f.entry(.move, ["src/Folder"], to: "dst", decider: ScriptedDecider([(.merge, false)]))
        XCTAssertFalse(f.exists("src/Folder"))
        try f.write("foreign", "src/Folder")  // a file where the emptied folder was

        assertRefused(f, entry, .taken, at: f.url("src/Folder"))
    }

    func testLockedItemIsRefused() throws {
        let f = try TransferFixture()
        let entry = try moved(f)
        XCTAssertEqual(lchflags(f.url("dst/A.txt").path, UInt32(UF_IMMUTABLE)), 0)

        assertRefused(f, entry, .locked, at: f.url("dst/A.txt"))
    }
}
