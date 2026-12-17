import AppKit
import Darwin
import XCTest

@testable import FinderchenKit

/// A document moved and then saved by an app still goes back: most apps save by swapping in a new file,
/// which keeps the creation date but not the inode.
final class UndoSaveTests: XCTestCase {
    private final class TextDocument: NSDocument {
        var text = ""
        override func data(ofType typeName: String) throws -> Data { Data(text.utf8) }
        override func read(from data: Data, ofType typeName: String) throws { text = String(decoding: data, as: UTF8.self) }
    }

    private enum Save: CaseIterable {
        case inPlace, replaceItem, document
    }

    /// Saves `text` into the file the way an app would.
    @MainActor
    private func save(_ text: String, to url: URL, by save: Save, scratch: URL) throws {
        switch save {
        case .inPlace:
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: Data(text.utf8))
            try handle.truncate(atOffset: UInt64(text.utf8.count))
            try handle.close()
        case .replaceItem:
            try Data(text.utf8).write(to: scratch)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: scratch)
        case .document:
            let document = TextDocument()
            document.text = text
            try document.writeSafely(to: url, ofType: "public.plain-text", for: .saveOperation)
        }
    }

    @MainActor
    func testSavedDocumentGoesBack() throws {
        for across in [false, true] {
            for way in Save.allCases {
                let f = try TransferFixture()
                if across { f.isSameVolume = { _, _ in false } }
                try f.write("a", "src/A.txt")
                try f.temp.folder("dst")
                // Finer than a millisecond for sure: about one real creation date in a thousand is not.
                setBirthTime(f.url("src/A.txt"), timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789))
                let entry = try f.entry(.move, ["src/A.txt"], to: "dst")
                let inode = try FileStamp.read(f.url("dst/A.txt")).inode
                try save("saved by an app", to: f.url("dst/A.txt"), by: way, scratch: f.url("scratch.txt"))
                if way != .inPlace {
                    XCTAssertNotEqual(try FileStamp.read(f.url("dst/A.txt")).inode, inode, "\(way): a new file")
                }

                let (remaining, outcome) = f.undo(entry)

                XCTAssertNil(remaining, "\(way) across: \(across)")
                XCTAssertNil(outcome.failure, "\(way) across: \(across)")
                XCTAssertEqual(f.text("src/A.txt"), "saved by an app", "\(way) across: \(across)")
                XCTAssertFalse(f.exists("dst/A.txt"), "\(way) across: \(across)")
                XCTAssertEqual(outcome.keptOriginals, [])
                XCTAssertEqual(f.partialLeftovers, [])
            }
        }
    }

    func testForeignFileWithOtherCreationDateIsChanged() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/A.txt"], to: "dst")
        var created = birthTime(f.url("dst/A.txt"))
        try FileManager.default.removeItem(at: f.url("dst/A.txt"))
        try f.write("a", "dst/A.txt")
        created.tv_nsec = (created.tv_nsec + 2_000_000) % 1_000_000_000  // two milliseconds apart
        setBirthTime(f.url("dst/A.txt"), created)
        let before = treeSnapshot(f.root)

        let (remaining, outcome) = f.undo(entry)

        XCTAssertEqual(outcome.failure?.reason, .changed)
        XCTAssertEqual(remaining?.steps, entry.steps)
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    func testFolderWithTheSameCreationDateIsChanged() throws {
        let f = try TransferFixture()
        try f.write("a", "src/Tree/a.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.move, ["src/Tree"], to: "dst")
        let created = birthTime(f.url("dst/Tree"))
        try FileManager.default.removeItem(at: f.url("dst/Tree"))
        try f.write("a", "dst/Tree/a.txt")
        setBirthTime(f.url("dst/Tree"), created)
        let before = treeSnapshot(f.root)

        let (remaining, outcome) = f.undo(entry)

        XCTAssertEqual(outcome.failure?.reason, .changed, "folders keep the inode rule")
        XCTAssertEqual(remaining?.steps, entry.steps)
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    func testWholeSecondCreationDatesIdentifyNothing() throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        let second = timespec(tv_sec: 1_700_000_000, tv_nsec: 0)  // as HFS+ or an unpacked archive leaves it
        setBirthTime(f.url("src/A.txt"), second)
        let entry = try f.entry(.move, ["src/A.txt"], to: "dst")
        try FileManager.default.removeItem(at: f.url("dst/A.txt"))
        try f.write("another file", "dst/A.txt")
        setBirthTime(f.url("dst/A.txt"), second)
        let before = treeSnapshot(f.root)

        let (remaining, outcome) = f.undo(entry)

        XCTAssertEqual(outcome.failure?.reason, .changed)
        XCTAssertEqual(remaining?.steps, entry.steps)
        XCTAssertEqual(treeSnapshot(f.root), before)
    }

    /// A foreign file at the moved file's place, whose creation date is set to `foreign` after the move, with the
    /// moved file's creation date set to `own` before it.
    private func assertForeignFileRefused(own: timespec, foreign: timespec, file: StaticString = #filePath, line: UInt = #line) throws {
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try f.temp.folder("dst")
        setBirthTime(f.url("src/A.txt"), own)
        let entry = try f.entry(.move, ["src/A.txt"], to: "dst")
        try FileManager.default.removeItem(at: f.url("dst/A.txt"))
        try f.write("another file", "dst/A.txt")
        setBirthTime(f.url("dst/A.txt"), foreign)
        let before = treeSnapshot(f.root)

        let (remaining, outcome) = f.undo(entry)

        XCTAssertEqual(outcome.failure?.reason, .changed, file: file, line: line)
        XCTAssertEqual(remaining?.steps, entry.steps, file: file, line: line)
        XCTAssertEqual(treeSnapshot(f.root), before, file: file, line: line)
    }

    func testSameTenMillisecondStepIdentifiesNothing() throws {
        // ExFAT keeps creation dates in 10 ms steps; files written in one burst share one.
        let step = timespec(tv_sec: 1_700_000_000, tv_nsec: 770_000_000)
        try assertForeignFileRefused(own: step, foreign: step)
    }

    func testCreationDatesTwoMicrosecondsApartAreDifferentFiles() throws {
        try assertForeignFileRefused(
            own: timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789),
            foreign: timespec(tv_sec: 1_700_000_000, tv_nsec: 123_458_789))
    }

    /// Known limitation: HFS+ keeps creation dates in whole seconds, so a document saved by swapping is refused.
    func testSavedDocumentOnHFSIsRefused() throws {
        try requireDiskTests()
        try OwnImage.with(size: "10m", fileSystem: "HFS+") { image in
            try image.assertOwn(try image.volume())
            let work = image.mountPoint.appendingPathComponent("work")
            for folder in ["src", "dst"] {
                try FileManager.default.createDirectory(
                    at: work.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            let source = work.appendingPathComponent("src/A.txt")
            try Data("a".utf8).write(to: source)
            let environment = OperationEnvironment(
                trasher: FakeTrasher(folder: work), partials: PartialNames(installation: "0badc0de"))
            let request = TransferRequest(kind: .move, sources: [source], folder: work.appendingPathComponent("dst"))
            let transfer = Transfer(request, environment: environment, control: OperationControl(), decider: ScriptedDecider()) { _ in }
            try transfer.prepare()
            let entry = UndoEntry(action: .move(1), steps: transfer.run().undo)
            let scratch = work.appendingPathComponent("scratch.txt")
            try Data("saved".utf8).write(to: scratch)
            _ = try FileManager.default.replaceItemAt(work.appendingPathComponent("dst/A.txt"), withItemAt: scratch)
            let before = treeSnapshot(work)

            let runner = UndoRunner(environment: environment, control: OperationControl(), decider: ScriptedDecider()) { _ in }
            let (remaining, outcome) = runner.run(entry)

            XCTAssertEqual(outcome.failure?.reason, .changed)
            XCTAssertEqual(remaining?.steps, entry.steps)
            XCTAssertEqual(treeSnapshot(work), before, "nothing changed")
        }
    }

    // MARK: - Without a Trash

    func testWithoutTrashAsksOnceAndRechecksEach() throws {
        let f = try TransferFixture()
        f.trasher = FakeTrasher.unavailable
        for name in ["A", "B", "C"] { try f.write(name, "src/\(name).txt") }
        try f.temp.folder("dst")
        let entry = try f.entry(.copy, ["src/A.txt", "src/B.txt", "src/C.txt"], to: "dst")
        let decider = ScriptedDecider(allowsDeletion: true, onDeletion: { _ in
            try? Data("B edited".utf8).write(to: f.url("dst/B.txt"))
        })

        let (remaining, outcome) = f.undo(entry, decider: decider)

        XCTAssertEqual(decider.deletionRequests, [[f.url("dst/C.txt"), f.url("dst/B.txt"), f.url("dst/A.txt")]])
        XCTAssertFalse(f.exists("dst/C.txt"))
        XCTAssertEqual(f.text("dst/B.txt"), "B edited", "edited during the question: it stays")
        XCTAssertEqual(f.text("dst/A.txt"), "A")
        XCTAssertEqual(outcome.failure?.reason, .changed)
        XCTAssertEqual(remaining?.steps, Array(entry.steps.prefix(2)))
    }
}
