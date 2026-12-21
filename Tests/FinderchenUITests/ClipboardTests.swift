import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The file clipboard on a pasteboard of its own: what it writes, what it reads, and what it knows about cut items.
@MainActor
final class ClipboardTests: XCTestCase {
    private var scratch: Scratch!

    override func setUpWithError() throws {
        scratch = try Scratch()
    }

    override func tearDown() {
        scratch = nil
    }

    private func makeClipboard() -> (FileClipboard, NSPasteboard) {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        return (FileClipboard(pasteboard: pasteboard), pasteboard)
    }

    private func urls(_ names: [String]) throws -> [URL] {
        try names.map { try scratch.file("src/" + $0, size: 3) }
    }

    // MARK: - Writing

    func testCopyWritesOneItemPerFileWithTheNameAsTextLikeFinder() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt", "b.txt"])
        let folder = try scratch.folder("src/dir")
        clipboard.copy(files + [folder])
        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items.compactMap { $0.string(forType: .fileURL) }.compactMap(URL.init(string:)).map(\.path), (files + [folder]).map(\.path))
        XCTAssertEqual(items.compactMap { $0.string(forType: .string) }, ["a.txt", "b.txt", "dir"])
        XCTAssertFalse(items.contains { $0.types.contains(FileClipboard.cutType) })
        XCTAssertFalse(clipboard.isCut)
        XCTAssertFalse(clipboard.isCut(files[0]))
        XCTAssertEqual(FileClipboard.cutType.rawValue, "net.erchen.finderchen.cut")
        // Read back by anything that reads file URLs, as another program does.
        let read = pasteboard.readObjects(forClasses: [NSURL.self], options: [NSPasteboard.ReadingOptionKey.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(read?.map(\.path), (files + [folder]).map(\.path))
    }

    func testCutAddsAMarkWithAValueAndKnowsItsFiles() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt", "b.txt"])
        clipboard.cut([files[0]])
        let item = try XCTUnwrap(pasteboard.pasteboardItems?.first)
        XCTAssertFalse(try XCTUnwrap(item.string(forType: FileClipboard.cutType)).isEmpty)
        XCTAssertNotNil(item.string(forType: .fileURL))
        XCTAssertTrue(clipboard.isCut)
        XCTAssertTrue(clipboard.isCut(files[0]))
        XCTAssertFalse(clipboard.isCut(files[1]))
        XCTAssertEqual(clipboard.cutKeys(below: files[0].deletingLastPathComponent()), ["a.txt"])
        // Below a folder further up the key is the path below it, as a search hit's.
        XCTAssertEqual(clipboard.cutKeys(below: scratch.url), ["src/a.txt"])
        XCTAssertEqual(clipboard.cutKeys(below: files[1]), [])
        XCTAssertEqual(clipboard.read(), [files[0]])
        XCTAssertTrue(clipboard.lastReadIsCut)
        clipboard.copy([files[1]])
        XCTAssertFalse(clipboard.isCut)
        XCTAssertEqual(clipboard.cutKeys(below: files[0].deletingLastPathComponent()), [])
        XCTAssertEqual(clipboard.read(), [files[1]])
        XCTAssertFalse(clipboard.lastReadIsCut)
    }

    func testAnEmptyListWritesNothing() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let before = pasteboard.changeCount
        clipboard.copy([])
        clipboard.cut([])
        XCTAssertEqual(pasteboard.changeCount, before)
    }

    // MARK: - Reading

    func testFileURLsOfOtherProgramsAndFileReferencesCanBeRead() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt", "b.txt"])
        let reference = try XCTUnwrap((NSURL(fileURLWithPath: files[1].path).fileReferenceURL() as NSURL?)?.absoluteString)
        XCTAssertTrue(reference.contains(".file/id="), reference)
        pasteboard.clearContents()
        let first = NSPasteboardItem()
        first.setString(files[0].absoluteString, forType: .fileURL)
        let second = NSPasteboardItem()
        second.setString(reference, forType: .fileURL)
        pasteboard.writeObjects([first, second])
        XCTAssertTrue(clipboard.hasFiles)
        let read = clipboard.read()
        XCTAssertEqual(read.map { $0.resolvingSymlinksInPath().path }, files.map { $0.resolvingSymlinksInPath().path })
        XCTAssertFalse(read[1].absoluteString.contains(".file/id="), "a path now")
        XCTAssertFalse(clipboard.isCut)
        XCTAssertFalse(clipboard.lastReadIsCut, "not ours")
    }

    func testTextAndWebAddressesAreNoFiles() throws {
        let (clipboard, pasteboard) = makeClipboard()
        pasteboard.clearContents()
        pasteboard.setString("/etc/hosts", forType: .string)
        XCTAssertFalse(clipboard.hasFiles)
        XCTAssertEqual(clipboard.read(), [])
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(string: "https://example.com/a.txt")! as NSURL])
        XCTAssertEqual(clipboard.read(), [], "an address of a web page is no file")
        let files = try urls(["a.txt"])
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(string: "https://example.com/a.txt")! as NSURL, files[0] as NSURL])
        XCTAssertTrue(clipboard.hasFiles, "a file in the second item counts")
        XCTAssertEqual(clipboard.read().map(\.path), [files[0].path])
        pasteboard.clearContents()
        XCTAssertFalse(clipboard.hasFiles)
        XCTAssertEqual(clipboard.read(), [])
    }

    func testWhatCarriesTheMarkIsStillCutAfterARestart() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt"])
        clipboard.cut(files)
        let restarted = FileClipboard(pasteboard: pasteboard)
        XCTAssertFalse(restarted.isCut, "nothing is pale after a restart")
        XCTAssertFalse(restarted.isCut(files[0]))
        XCTAssertTrue(restarted.hasFiles)
        XCTAssertEqual(restarted.read(), files)
        XCTAssertTrue(restarted.lastReadIsCut, "yet it still moves")
    }

    // MARK: - What it knows, without reading

    func testRefreshLooksAtTheChangeCountOnlyAndTellsOnce() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt"])
        var changes = 0
        clipboard.onChange = { changes += 1 }
        clipboard.cut(files)
        XCTAssertEqual(changes, 1, "an own write tells")
        clipboard.refresh()
        clipboard.refresh()
        XCTAssertEqual(changes, 1, "an own write is no change")
        XCTAssertTrue(clipboard.isCut)
        // Another program writes.
        pasteboard.clearContents()
        pasteboard.setString("text", forType: .string)
        XCTAssertTrue(clipboard.isCut, "not noticed before refresh")
        clipboard.refresh()
        XCTAssertEqual(changes, 2)
        XCTAssertFalse(clipboard.isCut)
        clipboard.refresh()
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(clipboard.contentReads, 0, "nothing was read")
    }

    func testOnlyThePasteCommandReadsTheContents() throws {
        let (clipboard, _) = makeClipboard()
        let files = try urls(["a.txt"])
        clipboard.copy(files)
        clipboard.cut(files)
        _ = clipboard.hasFiles
        _ = clipboard.isCut
        _ = clipboard.isCut(files[0])
        _ = clipboard.cutKeys(below: scratch.url)
        clipboard.refresh()
        clipboard.copyText("some text")
        XCTAssertEqual(clipboard.contentReads, 0)
        _ = clipboard.read()
        XCTAssertEqual(clipboard.contentReads, 1)
    }

    func testCopyingTextEndsTheCutState() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt"])
        clipboard.cut(files)
        clipboard.copyText("/some/path")
        XCTAssertFalse(clipboard.isCut)
        XCTAssertFalse(clipboard.hasFiles)
        XCTAssertEqual(pasteboard.string(forType: .string), "/some/path")
    }

    // MARK: - Moving once

    func testTakeCutClearsOnlyWhatWasRead() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt", "b.txt"])
        clipboard.cut([files[0]])
        _ = clipboard.read()
        clipboard.takeCut()
        XCTAssertNil(pasteboard.types?.first, "cleared")
        XCTAssertFalse(clipboard.isCut)
        XCTAssertFalse(clipboard.hasFiles)

        clipboard.cut([files[0]])
        _ = clipboard.read()
        // The user copies something else before the answer comes.
        clipboard.copy([files[1]])
        clipboard.takeCut()
        XCTAssertEqual(clipboard.read(), [files[1]], "what was copied meanwhile stays")
        // Another program writes meanwhile.
        _ = clipboard.read()
        pasteboard.clearContents()
        pasteboard.setString("theirs", forType: .string)
        clipboard.takeCut()
        XCTAssertEqual(pasteboard.string(forType: .string), "theirs")
        // Nothing was read: nothing is taken.
        let fresh = FileClipboard(pasteboard: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString("kept", forType: .string)
        fresh.takeCut()
        XCTAssertEqual(pasteboard.string(forType: .string), "kept")
    }

    func testAReservedContentIsReservedForEveryoneUntilItEnds() throws {
        let (clipboard, _) = makeClipboard()
        let files = try urls(["a.txt", "b.txt"])
        clipboard.cut([files[0]])
        XCTAssertNil(clipboard.reserve(), "nothing read yet")
        _ = clipboard.read()
        XCTAssertFalse(clipboard.isReserved)
        let first = try XCTUnwrap(clipboard.reserve())
        XCTAssertTrue(clipboard.isReserved)
        XCTAssertNil(clipboard.reserve())
        // Something else copied meanwhile is free.
        clipboard.copy([files[1]])
        XCTAssertFalse(clipboard.isReserved)
        _ = clipboard.read()
        let second = try XCTUnwrap(clipboard.reserve())
        clipboard.release(first)
        XCTAssertTrue(clipboard.isReserved, "the second still holds its own")
        clipboard.release(second)
        XCTAssertFalse(clipboard.isReserved)
        // A reserved take clears what was reserved, not what came after.
        clipboard.cut([files[0]])
        _ = clipboard.read()
        let held = try XCTUnwrap(clipboard.reserve())
        clipboard.takeCut(held)
        XCTAssertFalse(clipboard.hasFiles)
        clipboard.release(held)
        XCTAssertFalse(clipboard.isReserved)
    }

    // MARK: - Moved in finderchen

    func testWhatMovesInFinderchenIsRewrittenWithTheMarkKept() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt", "b.txt"])
        let folder = try scratch.folder("src/dir")
        let inside = try scratch.file("src/dir/c.txt", size: 3)
        clipboard.cut([files[0], inside])
        var changes = 0
        clipboard.onChange = { changes += 1 }
        let renamed = files[0].deletingLastPathComponent().appendingPathComponent("z.txt")
        clipboard.moved(from: files[0], to: renamed)
        XCTAssertEqual(clipboard.read().map(\.path), [renamed.path, inside.path])
        XCTAssertTrue(clipboard.lastReadIsCut)
        XCTAssertTrue(clipboard.isCut(renamed))
        XCTAssertFalse(clipboard.isCut(files[0]))
        XCTAssertEqual(pasteboard.pasteboardItems?.compactMap { $0.string(forType: .string) }, ["z.txt", "c.txt"])
        XCTAssertEqual(changes, 1)
        // A folder above it.
        let moved = scratch.url.appendingPathComponent("moved", isDirectory: true)
        clipboard.moved(from: folder, to: moved)
        XCTAssertEqual(clipboard.read().map(\.path), [renamed.path, moved.appendingPathComponent("c.txt").path])
        XCTAssertTrue(clipboard.isCut(moved.appendingPathComponent("c.txt")))
        // Something unrelated changes nothing.
        let count = pasteboard.changeCount
        clipboard.moved(from: files[1], to: files[1].deletingLastPathComponent().appendingPathComponent("y.txt"))
        XCTAssertEqual(pasteboard.changeCount, count)
    }

    func testAnotherProgramsContentsAreNeverRewritten() throws {
        let (clipboard, pasteboard) = makeClipboard()
        let files = try urls(["a.txt"])
        clipboard.cut(files)
        pasteboard.clearContents()
        pasteboard.writeObjects([files[0] as NSURL])
        clipboard.refresh()
        let count = pasteboard.changeCount
        clipboard.moved(from: files[0], to: files[0].deletingLastPathComponent().appendingPathComponent("z.txt"))
        XCTAssertEqual(pasteboard.changeCount, count)
        XCTAssertEqual(clipboard.read(), files)
        // A restart: not ours any more, as far as finderchen knows.
        clipboard.cut(files)
        let restarted = FileClipboard(pasteboard: pasteboard)
        let before = pasteboard.changeCount
        restarted.moved(from: files[0], to: files[0].deletingLastPathComponent().appendingPathComponent("z.txt"))
        XCTAssertEqual(pasteboard.changeCount, before)
    }

    func testARewriteKeepsAReservationOfTheSameContents() throws {
        let (clipboard, _) = makeClipboard()
        let files = try urls(["a.txt"])
        clipboard.cut(files)
        _ = clipboard.read()
        let held = try XCTUnwrap(clipboard.reserve())
        clipboard.moved(from: files[0], to: files[0].deletingLastPathComponent().appendingPathComponent("z.txt"))
        XCTAssertTrue(clipboard.isReserved, "still being moved")
        clipboard.takeCut(held)
        XCTAssertFalse(clipboard.hasFiles)
    }
}
