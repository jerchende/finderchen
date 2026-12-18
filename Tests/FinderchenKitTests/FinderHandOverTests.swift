import Darwin
import XCTest

@testable import FinderchenKit

/// Stands in for the Finder: records every request, and moves the items it is told to (with the rights the user
/// lacks, which the Finder gets by the system's release) into a folder of its own. Never the real Finder.
final class FakeFinder: FinderTrasher, @unchecked Sendable {
    let requests = Log<[URL]>()
    private let reply: FinderReply
    private let moves: (URL) -> Bool
    private let trash: URL?
    /// Runs on the job's thread when the request comes, before anything is moved.
    var onRequest: (@Sendable ([URL]) -> Void)?

    /// `trash` nil: moves nothing.
    init(reply: FinderReply = .done, into trash: URL?, moves: @escaping (URL) -> Bool = { _ in true }) {
        self.reply = reply
        self.trash = trash
        self.moves = moves
    }

    func trash(_ urls: [URL]) -> FinderReply {
        requests.append(urls)
        onRequest?(urls)
        guard let trash else { return reply }
        for url in urls where moves(url) {
            let folder = url.deletingLastPathComponent().path
            var info = stat()
            guard stat(folder, &info) == 0 else { continue }
            chmod(folder, 0o755)
            rename(url.path, trash.appendingPathComponent(url.lastPathComponent).path)
            chmod(folder, info.st_mode & 0o7777)
        }
        return reply
    }
}

/// A Trash that refuses items whose name starts with "root", as the system does for an item of another owner, and
/// lets the test change the item at that moment.
struct RefusingTrasher: Trasher {
    let inner: FakeTrasher
    var onRefusal: @Sendable (URL) -> Void = { _ in }

    func trash(_ url: URL) throws -> URL {
        guard url.lastPathComponent.hasPrefix("root") else { return try inner.trash(url) }
        onRefusal(url)
        throw FileFailure(url: url, reason: .noPermission)
    }
}

@MainActor
final class FinderHandOverTests: XCTestCase {
    private func refusing(_ f: TransferFixture, onRefusal: @escaping @Sendable (URL) -> Void = { _ in }) -> RefusingTrasher {
        RefusingTrasher(inner: FakeTrasher(folder: f.trash), onRefusal: onRefusal)
    }

    /// A folder the user may not change: its items cannot leave it. Opened again when the test ends.
    private func closed(_ f: TransferFixture, _ folder: String) {
        XCTAssertEqual(chmod(f.url(folder).path, 0o555), 0)
        addTeardownBlock { chmod(f.url(folder).path, 0o755) }
    }

    // MARK: - Refused items go to the Finder

    func testRefusedItemsOfAMixedJobGoToTheFinderInOneRequestAndTheOthersKeepTheirUndo() async throws {
        let finderTrash = try TempFolder()
        let finder = FakeFinder(into: finderTrash.url)
        let f = try CenterFixture(finder: finder)
        try f.files.write("a", "a")
        try f.files.write("b", "closed/b")
        try f.files.write("c", "closed/c")
        closed(f.files, "closed")
        let decider = ScriptedDecider()

        let outcome = await f.center.trash([f.url("a"), f.url("closed/b"), f.url("closed/c")], decider: decider)

        XCTAssertEqual(finder.requests.items, [[f.url("closed/b"), f.url("closed/c")]], "one request for all refused items")
        XCTAssertEqual(decider.failures, [], "no question of our own: the system's prompts are the question")
        XCTAssertEqual(outcome.trashed.map(\.lastPathComponent), ["a"])
        XCTAssertEqual(outcome.finder?.trashed.map(\.lastPathComponent), ["b", "c"])
        XCTAssertEqual(outcome.finder?.reply, .done)
        XCTAssertEqual(outcome.finder?.stayed, [])
        XCTAssertNil(outcome.failure)
        XCTAssertTrue(outcome.skipped.isEmpty)
        XCTAssertFalse(f.files.exists("closed/b") || f.files.exists("closed/c"))
        XCTAssertEqual(f.center.undoAction, .trash(1), "only what we trashed ourselves has a step for ⌘Z")

        let undone = await f.center.undo(decider: ScriptedDecider())
        XCTAssertNil(undone?.failure)
        XCTAssertEqual(f.files.text("a"), "a")
        XCTAssertNil(f.center.undoAction)
    }

    func testTheTruthIsReadFromTheItemsNotFromTheReply() async throws {
        let finderTrash = try TempFolder()
        // Says done, but moves only one of the two.
        let finder = FakeFinder(reply: .done, into: finderTrash.url) { $0.lastPathComponent == "root-b" }
        let f = try refusingCenter(finder)
        try f.files.write("a", "root-a")
        try f.files.write("b", "root-b")

        let outcome = await f.center.trash([f.url("root-a"), f.url("root-b")], decider: ScriptedDecider())

        XCTAssertEqual(outcome.finder?.trashed.map(\.lastPathComponent), ["root-b"])
        XCTAssertEqual(outcome.finder?.stayed.map(\.lastPathComponent), ["root-a"])
        XCTAssertEqual(f.files.text("root-a"), "a")
    }

    /// A center whose Trash refuses "root…" items, with this Finder.
    private func refusingCenter(_ finder: FakeFinder, finderAllowed: @escaping @Sendable () -> Bool = { true }) throws -> CenterFixture {
        let files = try TempFolder()
        let trash = try files.folder("ours")
        return try CenterFixture(
            trasher: RefusingTrasher(inner: FakeTrasher(folder: trash)), finder: finder, finderAllowed: finderAllowed)
    }

    func testACancelledReleaseLeavesTheItemsAndAsksNothing() async throws {
        let finder = FakeFinder(reply: .cancelled, into: nil)
        let f = try refusingCenter(finder)
        try f.files.write("x", "root-x")
        let decider = ScriptedDecider()

        let outcome = await f.center.trash([f.url("root-x")], decider: decider)

        XCTAssertEqual(finder.requests.items.count, 1)
        XCTAssertEqual(outcome.finder?.reply, .cancelled)
        XCTAssertEqual(outcome.finder?.stayed, [f.url("root-x")])
        XCTAssertEqual(outcome.finder?.trashed, [])
        XCTAssertEqual(decider.failures, [])
        XCTAssertNil(outcome.failure)
        XCTAssertFalse(outcome.isCancelled)
        XCTAssertEqual(f.files.text("root-x"), "x")
        XCTAssertNil(f.center.undoAction)
    }

    func testEveryReplyIsKeptForTheMessage() async throws {
        for reply in [FinderReply.notAllowed, .failed(code: -10000, text: "Geschützt."), .failed(code: -1712, text: nil)] {
            let finder = FakeFinder(reply: reply, into: nil)
            let f = try refusingCenter(finder)
            try f.files.write("x", "root-x")
            let outcome = await f.center.trash([f.url("root-x")], decider: ScriptedDecider())
            XCTAssertEqual(outcome.finder?.reply, reply)
            XCTAssertEqual(outcome.finder?.stayed, [f.url("root-x")])
        }
    }

    func testAnItemTheFinderMovedCountsAlsoWhenItsReplySaysOtherwise() async throws {
        let finderTrash = try TempFolder()
        let finder = FakeFinder(reply: .failed(code: -1712, text: nil), into: finderTrash.url)
        let f = try refusingCenter(finder)
        try f.files.write("x", "root-x")
        let outcome = await f.center.trash([f.url("root-x")], decider: ScriptedDecider())
        XCTAssertEqual(outcome.finder?.trashed, [f.url("root-x")])
        XCTAssertEqual(outcome.finder?.stayed, [])
    }

    func testAnItemThatChangedAfterItsRefusalIsNotHandedOver() async throws {
        let finder = FakeFinder(into: nil)
        let files = try TempFolder()
        let trash = try files.folder("ours")
        let f = try CenterFixture(
            trasher: RefusingTrasher(inner: FakeTrasher(folder: trash)) { url in
                guard url.lastPathComponent == "root-swapped" else { return }
                try? FileManager.default.removeItem(at: url)
                try? Data("other".utf8).write(to: url)
            }, finder: finder)
        try f.files.write("s", "root-swapped")
        try f.files.write("k", "root-kept")
        let decider = ScriptedDecider()

        let outcome = await f.center.trash([f.url("root-swapped"), f.url("root-kept")], decider: decider)

        XCTAssertEqual(finder.requests.items, [[f.url("root-kept")]], "only the item the user chose")
        XCTAssertEqual(outcome.finder?.changed, [f.url("root-swapped")])
        XCTAssertEqual(f.files.text("root-swapped"), "other")
        XCTAssertEqual(decider.failures, [])
    }

    func testAnItemGoneAfterItsRefusalIsGoneWithoutARequest() async throws {
        let finder = FakeFinder(into: nil)
        let files = try TempFolder()
        let f = try CenterFixture(
            trasher: RefusingTrasher(inner: FakeTrasher(folder: try files.folder("ours"))) { url in
                try? FileManager.default.removeItem(at: url)
            }, finder: finder)
        try f.files.write("x", "root-x")

        let outcome = await f.center.trash([f.url("root-x")], decider: ScriptedDecider())

        XCTAssertEqual(finder.requests.items, [])
        XCTAssertEqual(outcome.vanished, [f.url("root-x")])
        XCTAssertNil(outcome.finder?.reply)
        XCTAssertEqual(outcome.finder?.stayed ?? [], [])
    }

    func testTheJobAsksWhileTheFinderWaitsForTheUser() async throws {
        let finder = FakeFinder(into: nil)
        let hold = Hold(expectation(description: "the Finder is asked"))
        finder.onRequest = { _ in hold.wait() }
        let f = try refusingCenter(finder)
        try f.files.write("x", "root-x")

        let job = Task { await f.center.trash([f.url("root-x")], decider: ScriptedDecider()) }
        await fulfillment(of: [hold.reached], timeout: 30)
        await reach(f, "the job asks") { f.center.jobs.first?.state == .asking }
        hold.release()
        let outcome = await job.value
        XCTAssertEqual(outcome.finder?.reply, .done)
        await reach(f, "the job ended") { f.center.jobs.isEmpty }
    }

    // MARK: - Nothing else goes to the Finder

    func testWhileTheAppQuitsTheFinderIsNotAsked() async throws {
        let finder = FakeFinder(into: nil)
        let f = try refusingCenter(finder, finderAllowed: { false })
        try f.files.write("x", "root-x")
        let decider = ScriptedDecider()

        let outcome = await f.center.trash([f.url("root-x")], decider: decider)

        XCTAssertEqual(finder.requests.items, [])
        XCTAssertNil(outcome.finder?.reply)
        XCTAssertEqual(outcome.finder?.stayed, [f.url("root-x")])
        XCTAssertEqual(decider.failures, [])
        XCTAssertEqual(f.files.text("root-x"), "x")
    }

    func testAJobCancelledBeforeTheRequestAsksNothing() async throws {
        let finder = FakeFinder(into: nil)
        let files = try TempFolder()
        let f = try CenterFixture(trasher: RefusingTrasher(inner: FakeTrasher(folder: try files.folder("ours"))), finder: finder)
        try f.files.write("x", "root-x")
        try f.files.write("l", "locked")
        XCTAssertEqual(lchflags(f.url("locked").path, UInt32(UF_IMMUTABLE)), 0)
        addTeardownBlock { lchflags(f.url("locked").path, 0) }

        let outcome = await f.center.trash(
            [f.url("root-x"), f.url("locked")], decider: ScriptedDecider(onFailure: { _ in .cancel }))

        XCTAssertTrue(outcome.isCancelled)
        XCTAssertEqual(finder.requests.items, [])
        XCTAssertNil(outcome.finder?.reply)
        XCTAssertEqual(outcome.finder?.stayed, [f.url("root-x")], "the refused item is named as left behind")
    }

    func testALockedItemKeepsItsQuestion() async throws {
        let finder = FakeFinder(into: nil)
        let f = try CenterFixture(finder: finder)
        try f.files.write("a", "a")
        XCTAssertEqual(lchflags(f.url("a").path, UInt32(UF_IMMUTABLE)), 0)
        addTeardownBlock { lchflags(f.url("a").path, 0) }
        let decider = ScriptedDecider()

        let outcome = await f.center.trash([f.url("a")], decider: decider)

        XCTAssertEqual(decider.failures.map(\.reason), [.locked])
        XCTAssertEqual(finder.requests.items, [])
        XCTAssertNil(outcome.finder)
    }

    func testDeletingForGoodWithoutTheRightsIsNoRequest() async throws {
        let finder = FakeFinder(into: nil)
        let f = try CenterFixture(trasher: FakeTrasher.unavailable, finder: finder)
        try f.files.write("x", "closed/x")
        closed(f.files, "closed")
        let decider = ScriptedDecider(allowsDeletion: true)

        let outcome = await f.center.trash([f.url("closed/x")], decider: decider)

        XCTAssertEqual(decider.failures.map(\.reason), [.noPermission], "as before: a question")
        XCTAssertEqual(finder.requests.items, [])
        XCTAssertNil(outcome.finder)
        XCTAssertEqual(f.files.text("closed/x"), "x")
    }

    func testReplacingAnItemWithoutTheRightsIsNoRequest() throws {
        let finder = FakeFinder(into: nil)
        let f = try TransferFixture()
        f.finder = finder
        f.trasher = refusing(f)
        try f.write("new", "src/root.txt")
        try f.write("old", "dst/root.txt")
        let decider = ScriptedDecider([(.replace, false)])

        let outcome = try f.run(.copy, ["src/root.txt"], to: "dst", decider: decider)

        XCTAssertEqual(finder.requests.items, [])
        XCTAssertNil(outcome.finder)
        XCTAssertEqual(f.text("dst/root.txt"), "old")
    }

    func testUndoWithoutTheRightsIsNoRequest() throws {
        let finder = FakeFinder(into: nil)
        let f = try TransferFixture()
        f.finder = finder
        try f.write("x", "src/root.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.copy, ["src/root.txt"], to: "dst")
        f.trasher = refusing(f)

        let (remaining, outcome) = f.undo(entry, decider: ScriptedDecider(onFailure: { _ in .cancel }))

        XCTAssertEqual(finder.requests.items, [])
        XCTAssertNil(outcome.finder)
        XCTAssertNotNil(remaining)
        XCTAssertEqual(f.text("dst/root.txt"), "x")
    }

    func testWithoutAFinderARefusalIsAQuestionAsBefore() async throws {
        let f = try CenterFixture()
        try f.files.write("b", "closed/b")
        closed(f.files, "closed")
        let decider = ScriptedDecider()

        let outcome = await f.center.trash([f.url("closed/b")], decider: decider)

        XCTAssertEqual(decider.failures.map(\.reason), [.noPermission])
        XCTAssertEqual(outcome.skipped, [f.url("closed/b")])
        XCTAssertNil(outcome.finder)
    }
}
