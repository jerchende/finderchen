import Darwin
import XCTest

@testable import FinderchenKit

/// Transfers never act on items they placed themselves, on sources or targets that changed after `prepare`,
/// and keep names and held old items as they are.
final class TransferSafetyTests: XCTestCase {
    private func names(_ f: TransferFixture, _ folder: String) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: f.url(folder).path)) ?? [])
    }

    // MARK: - Items placed by the same transfer

    func testSourcesWithTheSameNameAreKeptBeside() throws {
        for across in [false, true] {
            let f = try TransferFixture()
            if across { f.isSameVolume = { _, _ in false } }
            try f.write("one", "s1/A.txt")
            try f.write("two", "s2/A.txt")
            try f.write("new b", "s3/B.txt")
            try f.write("old b", "dst/B.txt")
            // A "replace for all" given for an unrelated file must never reach the first A.
            let decider = ScriptedDecider([(.replace, true)])

            let outcome = try f.run(across ? .move : .copy, ["s1/A.txt", "s2/A.txt", "s3/B.txt"], to: "dst", decider: decider)

            XCTAssertEqual(decider.conflicts.count, 1)
            XCTAssertEqual(f.text("dst/A.txt"), "one")
            XCTAssertEqual(f.text("dst/A 2.txt"), "two")
            XCTAssertEqual(f.text("dst/B.txt"), "new b")
            XCTAssertEqual(names(f, "Trash"), ["B.txt"], "only the old B went to the Trash")
            XCTAssertEqual(outcome.placed.map(\.lastPathComponent), ["A.txt", "A 2.txt", "B.txt"])
            if across {
                XCTAssertFalse(f.exists("s1/A.txt"))
                XCTAssertFalse(f.exists("s2/A.txt"))
            }
        }
    }

    func testSameNamedSourcesWithAnOldItemInTheTarget() throws {
        let f = try TransferFixture()
        try f.write("one", "s1/A.txt")
        try f.write("two", "s2/A.txt")
        try f.write("old", "dst/A.txt")
        let decider = ScriptedDecider([(.replace, false), (.replace, false)])

        try f.run(.copy, ["s1/A.txt", "s2/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.conflicts.count, 2, "both were asked about the old item")
        XCTAssertEqual(f.text("dst/A.txt"), "one")
        XCTAssertEqual(f.text("dst/A 2.txt"), "two")
        XCTAssertEqual(f.text("Trash/A.txt"), "old")
        XCTAssertEqual(names(f, "Trash"), ["A.txt"])
    }

    func testFoldersWithTheSameName() throws {
        let f = try TransferFixture()
        try f.write("one", "s1/X/a.txt")
        try f.write("two", "s2/X/a.txt")
        try f.temp.folder("dst")

        try f.run(.copy, ["s1/X", "s2/X"], to: "dst", decider: ScriptedDecider())

        XCTAssertEqual(f.text("dst/X/a.txt"), "one")
        XCTAssertEqual(f.text("dst/X 2/a.txt"), "two")

        // Both merge into a folder that was there before; their children follow the same rule.
        try f.write("old", "into/X/old.txt")
        try f.run(.copy, ["s1/X", "s2/X"], to: "into", decider: ScriptedDecider([(.merge, false), (.merge, false)]))
        XCTAssertEqual(names(f, "into/X"), ["old.txt", "a.txt", "a 2.txt"])
        XCTAssertEqual(f.text("into/X/a.txt"), "one")
        XCTAssertEqual(f.text("into/X/a 2.txt"), "two")
    }

    // MARK: - Changed between prepare and run

    func testSourceFolderReplacedByALinkBeforeRun() throws {
        let f = try TransferFixture()
        try f.write("x", "src/X/x.txt")
        try f.write("old", "dst/X/old.txt")
        try f.write("not chosen", "elsewhere/Other/o.txt")
        let decider = ScriptedDecider([(.merge, false)], onFailure: { _ in .skip })
        let transfer = f.transfer(.move, ["src/X"], to: "dst", decider: decider)
        try transfer.prepare()
        try FileManager.default.moveItem(at: f.url("src/X"), to: f.url("src/X moved"))
        try FileManager.default.createSymbolicLink(at: f.url("src/X"), withDestinationURL: f.url("elsewhere/Other"))
        let before = treeSnapshot(f.root)

        let outcome = transfer.run()

        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("src/X"), reason: .changed)])
        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(outcome.skipped, [f.url("src/X")])
        XCTAssertTrue(outcome.moved.isEmpty)
    }

    func testVanishedSourceWithAReplaceAnswer() throws {
        let f = try TransferFixture()
        let trashed = TrashLog(FakeTrasher(folder: f.trash))
        f.trasher = trashed
        f.isSameVolume = { _, _ in true }  // as planned: a rename on one volume
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let decider = ScriptedDecider([(.replace, false)], onFailure: { _ in .skip })
        let transfer = f.transfer(.move, ["src/A.txt"], to: "dst", decider: decider)
        try transfer.prepare()
        try FileManager.default.removeItem(at: f.url("src/A.txt"))
        let before = treeSnapshot(f.root)

        _ = transfer.run()

        XCTAssertEqual(decider.failures.map(\.reason), [.gone])
        XCTAssertEqual(treeSnapshot(f.root), before)
        XCTAssertEqual(trashed.urls, [], "the old target never moved")
    }

    func testMergeTargetReplacedByALink() throws {
        let f = try TransferFixture()
        try f.write("x", "src/X/x.txt")
        try f.write("old", "dst/X/old.txt")
        try f.write("foreign", "elsewhere/Y/y.txt")
        let decider = ScriptedDecider([(.merge, false), (.skip, false)], onFailure: { _ in .skip })
        let transfer = f.transfer(.copy, ["src/X"], to: "dst", decider: decider)
        try transfer.prepare()
        try FileManager.default.moveItem(at: f.url("dst/X"), to: f.url("dst/X moved"))
        try FileManager.default.createSymbolicLink(at: f.url("dst/X"), withDestinationURL: f.url("elsewhere/Y"))
        let before = treeSnapshot(f.root)

        _ = transfer.run()

        XCTAssertEqual(treeSnapshot(f.root), before, "nothing went through the link")
        XCTAssertEqual(decider.conflicts.count, 2, "asked again about the item that is there now")
    }

    // MARK: - Names keep their bytes

    private let composed = "\u{00DC}ber"
    private let decomposed = "U\u{0308}ber"

    private func rawFile(_ path: String, _ text: String) {
        let fd = open(path, O_CREAT | O_WRONLY | O_EXCL, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0, path)
        _ = text.withCString { write(fd, $0, strlen($0)) }
        close(fd)
    }

    private func rawNames(_ path: String) -> Set<[UInt8]> {
        Set((FileChecks.names(atPath: path) ?? []).map { Array($0.utf8) })
    }

    func testNamesKeepTheirBytes() throws {
        let f = try TransferFixture()
        let root = f.root.path
        for folder in ["src", "dst", "copies", "src/M"] { mkdir(root + "/" + folder, 0o755) }
        rawFile(root + "/src/" + composed + ".txt", "c")
        rawFile(root + "/src/" + decomposed + " d.txt", "d")
        rawFile(root + "/src/M/" + composed + " inner.txt", "m")
        let sources = [composed + ".txt", decomposed + " d.txt"].map { f.root.appendingPathComponent("src/" + $0) }

        for kind in [TransferRequest.Kind.copy, .move] {
            let target = kind == .copy ? "copies" : "dst"
            let transfer = Transfer(
                TransferRequest(kind: kind, sources: sources, folder: f.url(target)), environment: f.environment,
                control: OperationControl(), decider: ScriptedDecider()) { _ in }
            try transfer.prepare()
            _ = transfer.run()
            XCTAssertEqual(
                rawNames(root + "/" + target), [Array((composed + ".txt").utf8), Array((decomposed + " d.txt").utf8)], "\(kind)")
        }
        // Into the folder it lies in, and the children of a merge.
        try f.run(.copy, ["dst/" + composed + ".txt"], to: "dst")
        XCTAssertTrue(rawNames(root + "/dst").contains(Array((composed + " Kopie.txt").utf8)))
        mkdir(root + "/dst/M", 0o755)
        try f.run(.move, ["src/M"], to: "dst", decider: ScriptedDecider([(.merge, false)]))
        XCTAssertEqual(rawNames(root + "/dst/M"), [Array((composed + " inner.txt").utf8)])
    }

    // MARK: - On the way

    func testNoTrashOnAMove() throws {
        let f = try TransferFixture()
        f.trasher = FakeTrasher.unavailable
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true)

        let outcome = try f.run(.move, ["src/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(f.text("dst/A.txt"), "new")
        XCTAssertFalse(f.exists("src/A.txt"))
        XCTAssertEqual(names(f, "dst"), ["A.txt"])
        XCTAssertEqual(outcome.undo.count, 1, "the old item cannot come back")
    }

    func testFinishedCopyIsAskedAboutAtTheFinalName() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.temp.folder("dst")
        let decider = ScriptedDecider([(.keepBoth, false)])
        let transfer = f.transfer(.copy, ["src/A.txt"], to: "dst", decider: decider)
        // The source goes away and the name gets taken while the copy is finished but not yet named.
        transfer.afterStaging = { _ in
            try? FileManager.default.removeItem(at: f.url("src/A.txt"))
            try? Data("arrived".utf8).write(to: f.url("dst/A.txt"))
        }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(decider.conflicts.map(\.source.size), [3], "asked with the finished copy")
        XCTAssertEqual(f.text("dst/A.txt"), "arrived")
        XCTAssertEqual(f.text("dst/A 2.txt"), "new")
        XCTAssertEqual(decider.failures, [])
        XCTAssertFalse(outcome.isCancelled)
    }

    func testUnreadableFolderInAMergeEndsOnlyThatItem() throws {
        let f = try TransferFixture()
        try f.write("a", "src/X/a.txt")
        try f.write("hidden", "src/X/Sub/h.txt")
        try f.write("old", "dst/X/Sub/old.txt")
        chmod(f.url("src/X/Sub").path, 0)
        let decider = ScriptedDecider([(.merge, false), (.merge, false)], onFailure: { _ in .skip })

        let outcome = try f.run(.copy, ["src/X"], to: "dst", decider: decider)

        XCTAssertEqual(decider.failures.map(\.reason), [.noPermission])
        XCTAssertEqual(f.text("dst/X/a.txt"), "a")
        XCTAssertEqual(names(f, "dst/X/Sub"), ["old.txt"])
        XCTAssertEqual(outcome.skipped, [f.url("src/X/Sub")])
        XCTAssertFalse(outcome.isCancelled)
    }

    // MARK: - Without Trash

    func testHeldOldItemStaysVisibleWhenItCannotComeBack() throws {
        let f = try TransferFixture()
        f.trasher = FakeTrasher.unavailable
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true, onFailure: { _ in .skip })
        let transfer = f.transfer(.copy, ["src/A.txt"], to: "dst", decider: decider)
        // Someone takes the name in the moment between: the new item cannot go there, the old cannot come back.
        transfer.beforeTakingOldName = { _ in try? Data("foreign".utf8).write(to: f.url("dst/A.txt")) }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(f.text("dst/A.txt"), "foreign")
        XCTAssertEqual(f.text("dst/A 2.txt"), "old", "the old item lies beside it under a visible name")
        XCTAssertEqual(decider.failures.map(\.url), [f.url("dst/A.txt")], "the item the user knows")
        XCTAssertEqual(decider.failures.map(\.heldAs), [f.url("dst/A 2.txt")], "the failure says where")
        XCTAssertEqual(names(f, "dst"), ["A.txt", "A 2.txt"])
        XCTAssertEqual(f.partialLeftovers, [])
        XCTAssertEqual(outcome.skipped, [f.url("src/A.txt")])
    }

    func testSourceSwappedDuringAQuestionIsNotActedOn() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.temp.folder("dst")
        let decider = ScriptedDecider([(.replace, false)], onConflict: { _ in
            try? FileManager.default.removeItem(at: f.url("src/A.txt"))
            try? Data("other".utf8).write(to: f.url("src/A.txt"))
        }, onFailure: { _ in .skip })
        let transfer = f.transfer(.move, ["src/A.txt"], to: "dst", decider: decider)
        try transfer.prepare()
        try f.write("old", "dst/A.txt")  // a conflict met on the way
        let old = try FileStamp.read(f.url("dst/A.txt"))

        let outcome = transfer.run()

        XCTAssertEqual(decider.failures.map(\.reason), [.changed])
        XCTAssertEqual(try FileStamp.read(f.url("dst/A.txt")), old, "the old item stays")
        XCTAssertEqual(f.text("src/A.txt"), "other", "the swapped source stays")
        XCTAssertEqual(names(f, "Trash"), [])
        XCTAssertEqual(outcome.skipped, [f.url("src/A.txt")])
    }
}

/// A Trash that remembers what it was given.
final class TrashLog: Trasher, @unchecked Sendable {
    private let inner: any Trasher
    private let lock = NSLock()
    private var given: [URL] = []

    init(_ inner: any Trasher) { self.inner = inner }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return given
    }

    func trash(_ url: URL) throws -> URL {
        lock.lock()
        given.append(url)
        lock.unlock()
        return try inner.trash(url)
    }
}
