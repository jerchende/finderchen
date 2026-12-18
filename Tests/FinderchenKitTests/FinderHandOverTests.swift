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
            // The path as the URL spells it, a trailing slash included, as a program that takes it literally: with a
            // slash, `rename` moves what a link points to. So a check that a link's target stayed can fail here.
            rename(url.path(percentEncoded: false), trash.appendingPathComponent(url.lastPathComponent).path)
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

    /// What a request names for `url`: its parent's real path, then its name.
    private func real(_ url: URL) -> URL {
        let parent = url.deletingLastPathComponent().path
        let resolved = parent.withCString { realpath($0, nil) }.map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }
        return SystemFinder.requestURL(forChecked: (resolved ?? "?") + "/" + url.lastPathComponent)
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

        XCTAssertEqual(
            finder.requests.items, [[real(f.url("closed/b")), real(f.url("closed/c"))]], "one request for all refused items")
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

    /// Something else at the path after the request is not "trashed": the checked item itself must be gone.
    func testSomethingElseAtThePathAfterwardsIsSaidAsChangedNotAsTrashed() async throws {
        let finder = FakeFinder(reply: .done, into: nil)
        finder.onRequest = { urls in
            for url in urls {
                let away = url.deletingLastPathComponent().appendingPathComponent("away-" + url.lastPathComponent)
                rename(url.path, away.path)
                try? Data("new".utf8).write(to: url)
            }
        }
        let f = try refusingCenter(finder)
        try f.files.write("x", "root-x")

        let outcome = await f.center.trash([f.url("root-x")], decider: ScriptedDecider())

        XCTAssertEqual(outcome.finder?.trashed, [])
        XCTAssertEqual(outcome.finder?.replaced, [f.url("root-x")])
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

        XCTAssertEqual(finder.requests.items, [[real(f.url("root-kept"))]], "only the item the user chose")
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

    // MARK: - Only the checked item, never a link or a volume

    /// A link is never handed over, whatever it points to: refused for missing rights it is the usual question. A real
    /// folder of the same job goes with exactly its own path, also when the job's URL ends in a slash.
    func testLinksAreNeverHandedOverAndAFolderGoesWithItsOwnPath() async throws {
        let finderTrash = try TempFolder()
        let finder = FakeFinder(into: finderTrash.url)
        let f = try CenterFixture(finder: finder)
        try f.files.write("inner", "elsewhere/Ziel/inner")
        try f.files.write("file", "elsewhere/datei.txt")
        try f.files.write("app", "closed/Root.app/Contents")
        XCTAssertEqual(symlink(f.url("elsewhere/Ziel").path, f.url("closed/Link zum Ordner").path), 0)
        XCTAssertEqual(symlink(f.url("elsewhere/datei.txt").path, f.url("closed/Link zur Datei").path), 0)
        closed(f.files, "closed")
        let decider = ScriptedDecider()
        // As the window builds them: a link to a folder and a folder are folder kinded, with a trailing slash.
        let items = [
            URL(fileURLWithPath: f.url("closed/Link zum Ordner").path, isDirectory: true),
            URL(fileURLWithPath: f.url("closed/Link zur Datei").path, isDirectory: false),
            URL(fileURLWithPath: f.url("closed/Root.app").path, isDirectory: true),
        ]

        let outcome = await f.center.trash(items, decider: decider)

        XCTAssertEqual(finder.requests.items.count, 1)
        let request = try XCTUnwrap(finder.requests.items.first)
        XCTAssertEqual(request.map(\.path), [real(f.url("closed/Root.app")).path], "only the real folder")
        XCTAssertEqual(request.map { $0.absoluteString.hasSuffix("/") }, [false], "no trailing slash")
        XCTAssertEqual(decider.failures.map(\.reason), [.noPermission, .noPermission], "the question the user knows")
        XCTAssertEqual(Set(decider.failures.map(\.url.lastPathComponent)), ["Link zum Ordner", "Link zur Datei"])
        XCTAssertEqual(outcome.skipped.count, 2)
        // Real checks: the fake Finder moves what a slashed path names, and any link it got.
        XCTAssertEqual(f.files.text("elsewhere/Ziel/inner"), "inner", "the link's target is untouched")
        XCTAssertEqual(f.files.text("elsewhere/datei.txt"), "file")
        XCTAssertEqual(FileChecks.info(f.url("closed/Link zum Ordner")).map { $0.st_mode & S_IFMT }, S_IFLNK)
        XCTAssertEqual(FileChecks.info(f.url("closed/Link zur Datei")).map { $0.st_mode & S_IFMT }, S_IFLNK)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: finderTrash.url.path), ["Root.app"])
    }

    /// The root of a volume or a mount point is never handed to the Finder: its delete would be an eject or worse.
    func testAVolumeRootOrMountPointIsNeverHandedOver() throws {
        let temp = try TempFolder()
        try temp.folder("Ordner")
        let path = temp.url.appendingPathComponent("Ordner").path
        let info = try XCTUnwrap(FileChecks.info(path))
        XCTAssertTrue(TrashRun.isHandable(info, path: path))
        var mounted = info
        mounted.st_dev &+= 1
        XCTAssertFalse(TrashRun.isHandable(mounted, path: path), "another device than its folder: a mount point")
        let root = try XCTUnwrap(FileChecks.info("/"))
        XCTAssertFalse(TrashRun.isHandable(root, path: "/"))
        let linkPath = temp.url.appendingPathComponent("Link").path
        XCTAssertEqual(symlink(path, linkPath), 0)
        XCTAssertFalse(TrashRun.isHandable(try XCTUnwrap(FileChecks.info(linkPath)), path: linkPath))
    }

    func testAnItemThatTurnedIntoALinkBeforeTheRequestIsNotHandedOver() async throws {
        let files = try TempFolder()
        let finder = FakeFinder(into: try files.folder("finder"))
        let target = try files.folder("Ziel")
        let f = try CenterFixture(
            trasher: RefusingTrasher(inner: FakeTrasher(folder: try files.folder("ours"))) { url in
                // The second refusal swaps the first refused item for a link to a folder.
                guard url.lastPathComponent == "root-b" else { return }
                let first = url.deletingLastPathComponent().appendingPathComponent("root-a")
                try? FileManager.default.removeItem(at: first)
                symlink(target.path, first.path)
            }, finder: finder)
        try f.files.write("a", "root-a")
        try f.files.write("b", "root-b")

        let outcome = await f.center.trash([f.url("root-a"), f.url("root-b")], decider: ScriptedDecider())

        XCTAssertEqual(finder.requests.items.map { $0.map(\.lastPathComponent) }, [["root-b"]])
        XCTAssertEqual(outcome.finder?.changed, [f.url("root-a")])
        // Real checks: the fake Finder moves what it gets, so a handed link would be gone from its place.
        XCTAssertNotNil(FileChecks.info(target), "the link's target is untouched")
        XCTAssertEqual(FileChecks.info(f.url("root-a")).map { $0.st_mode & S_IFMT }, S_IFLNK, "the link stays")
    }

    /// A folder reached through a link: the request names the item under its parent's real path, and a link
    /// re-pointed while the Finder's prompt is open redirects neither the request nor the look afterwards.
    func testALinkInThePathRepointedDuringThePromptRedirectsNeitherTheRequestNorTheReport() async throws {
        let finderTrash = try TempFolder()
        let finder = FakeFinder(into: finderTrash.url)
        let f = try refusingCenter(finder)
        try f.files.write("mine", "real/root-x")
        try f.files.write("other", "other/root-x")
        let via = f.url("via").path
        let other = f.url("other").path
        XCTAssertEqual(symlink(f.url("real").path, via), 0)
        finder.onRequest = { _ in
            // Someone re-points the link while the prompt is open.
            unlink(via)
            symlink(other, via)
        }

        let outcome = await f.center.trash([f.url("via/root-x")], decider: ScriptedDecider())

        XCTAssertEqual(finder.requests.items, [[real(f.url("real/root-x"))]], "by the real path, not through the link")
        XCTAssertFalse(finder.requests.items.flatMap { $0 }.contains { $0.path.contains("/via/") })
        XCTAssertNil(FileChecks.info(f.url("real/root-x")), "the item the user chose went")
        XCTAssertEqual(f.files.text("other/root-x"), "other", "the item behind the re-pointed link stays")
        XCTAssertEqual(outcome.finder?.trashed, [f.url("via/root-x")])
        XCTAssertEqual(outcome.finder?.stayed, [])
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
