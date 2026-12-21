import Darwin
import XCTest

@testable import FinderchenKit

/// Packing: what goes into the archive, how it is named, and that nothing is overwritten, left behind or changed.
final class PackJobTests: XCTestCase {
    // MARK: - Names

    func testTheArchiveIsNamedAfterASingleItem() throws {
        let cases = [
            ("a.txt", false, "a.zip"), ("x.tar.gz", false, "x.tar.zip"), (".config", false, ".config.zip"),
            ("LIESMICH", false, "LIESMICH.zip"), ("Ordner", true, "Ordner.zip"), ("v1.2", true, "v1.2.zip"),
            ("Programm.app", true, "Programm.app.zip"),
        ]
        for (name, isFolder, archive) in cases {
            let f = try TransferFixture()
            try f.write("Inhalt", isFolder ? "ort/\(name)/innen.txt" : "ort/\(name)")
            let before = treeSnapshot(f.url("ort/\(name)"))

            let outcome = try f.finish(f.packJob(["ort/\(name)"]))

            XCTAssertNil(outcome.failure, name)
            XCTAssertEqual(outcome.placed, [f.url("ort/\(archive)")])
            XCTAssertEqual(f.storedNames("ort"), [name, archive].sorted())
            XCTAssertEqual(try f.entries("ort/\(archive)"), isFolder ? [name, name + "/innen.txt"] : [name])
            XCTAssertEqual(try f.entry(isFolder ? name + "/innen.txt" : name, of: "ort/\(archive)"), "Inhalt")
            XCTAssertEqual(treeSnapshot(f.url("ort/\(name)")), before)
        }
    }

    func testSeveralItemsLieAtTheTop() throws {
        let f = try TransferFixture()
        try f.write("a", "ort/a.txt")
        try f.write("b", "ort/b.txt")
        try f.write("c", "ort/Ordner/c.txt")
        // The folder's own child is marked as well: it is packed once.
        let job = f.packJob(["ort/a.txt", "ort/Ordner/c.txt", "ort/b.txt", "ort/Ordner"])

        let outcome = try f.finish(job)

        XCTAssertEqual(outcome.placed, [f.url("ort/Archiv.zip")])
        XCTAssertEqual(try f.entries("ort/Archiv.zip"), ["a.txt", "b.txt", "Ordner", "Ordner/c.txt"])
        XCTAssertEqual(job.action, .pack(3))
    }

    /// Review Focus 2: a name that is taken, before or in the last moment, is left to its owner.
    func testATakenNameGetsTheNextNumber() throws {
        let f = try TransferFixture()
        try f.write("neu", "ort/a.txt")
        try f.write("fremd 1", "ort/a.zip")
        let first = try f.info("ort/a.zip")
        let second = f.url("ort/a 2.zip")
        let chosen = Log<String>()

        let outcome = try f.finish(f.packJob(["ort/a.txt"]) { hooks in
            hooks.beforeTakingName = { url in
                chosen.append(url.lastPathComponent)
                if chosen.items.count == 1 { try? Data("fremd 2".utf8).write(to: second) }
            }
        })

        XCTAssertEqual(chosen.items, ["a 2.zip", "a 3.zip"])
        XCTAssertEqual(outcome.placed, [f.url("ort/a 3.zip")])
        XCTAssertEqual(try f.entry("a.txt", of: "ort/a 3.zip"), "neu")
        XCTAssertEqual(f.text("ort/a.zip"), "fremd 1")
        XCTAssertEqual(try f.info("ort/a.zip").st_ino, first.st_ino)
        XCTAssertEqual(f.text("ort/a 2.zip"), "fremd 2")
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testATooLongNameFailsBeforeTheStart() throws {
        let f = try TransferFixture()
        let name = String(repeating: "n", count: 253)
        try f.write("x", "ort/\(name)/x")
        let outcome = try f.finish(f.packJob(["ort/\(name)"]))
        XCTAssertEqual(outcome.failure, FileFailure(url: f.url("ort/\(name).zip"), reason: .nameTooLong))
        XCTAssertEqual(f.storedNames("ort"), [name])
    }

    // MARK: - Contents

    func testAWholeTreeWithoutWhatOnlyMacOSNeeds() throws {
        let f = try TransferFixture()
        let root = try SampleTree.make(in: f.root)
        try f.write("Notizen", "Baum/Ordner/.DS_Store")
        try f.write("eigener Ordner", "Baum/Tief/.DS_Store/x")
        let before = treeSnapshot(root)

        let outcome = try f.finish(f.packJob(["Baum"]))

        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.skipped, [])
        var expected = nfc(try treeItems(root))
        expected["Baum/.DS_Store"] = nil
        expected["Baum/Ordner/.DS_Store"] = nil
        let packed = try archiveItems(f.url("Baum.zip"), in: f.root)
        assertSameItems(packed, expected)
        XCTAssertEqual(packed["Baum/Link auf Ordner"]?.kind, .link)
        XCTAssertNotNil(packed["Baum/Tief/.DS_Store/x"], "a folder of that name is the user's")
        XCTAssertFalse(packed.keys.contains { $0.contains("._") || $0.contains("__MACOSX") })
        XCTAssertEqual(treeSnapshot(root), before)
    }

    func testTheOutcomeCountsWhatIsReallyInTheArchive() throws {
        let f = try TransferFixture()
        try f.write("eins", "ort/a.txt")
        try f.write("Notizen", "ort/.DS_Store")
        try f.write("zwei", "ort/b.txt")
        let job = f.packJob(["ort/a.txt", "ort/.DS_Store", "ort/b.txt"])
        let outcome = try f.finish(job)
        XCTAssertEqual(try f.entries("ort/Archiv.zip"), ["a.txt", "b.txt"])
        XCTAssertEqual(outcome.packedCount, 2, "three were chosen, the Finder's note stays out")
        XCTAssertEqual(job.action, .pack(2))
    }

    func testAnEmptyFolderIsAnEntryAndOnlyFinderNotesAreNoArchive() throws {
        let f = try TransferFixture()
        try f.temp.folder("Leer")
        XCTAssertNil(try f.finish(f.packJob(["Leer"])).failure)
        XCTAssertEqual(try f.entries("Leer.zip"), ["Leer"])

        try f.write("Notizen", "ort/.DS_Store")
        let outcome = try f.finish(f.packJob(["ort/.DS_Store"]))
        XCTAssertEqual(outcome.placed, [])
        XCTAssertEqual(outcome.undo, [])
        XCTAssertEqual(outcome.skipped, [f.url("ort/.DS_Store")], "the user learns why there is none")
        XCTAssertEqual(f.storedNames("ort"), [".DS_Store"])
    }

    /// What another job writes at the moment, or a crash left behind, is finderchen's own and hidden from every list:
    /// it does not get into an archive. Received files are the user's, and only the exact form of the name counts.
    func testHalfWrittenFilesOfOtherJobsStayOut() throws {
        let f = try TransferFixture()
        let names = PartialNames(installation: "0a1b2c3d", processID: 4242)
        let (file, folder, received) = (names.make(), names.make(), names.make(receiving: true))
        try f.write("ganz", "ort/a.txt")
        try f.write("halb", "ort/\(file)")
        try f.write("halb", "ort/tief/\(folder)/x.txt")
        try f.write("angekommen", "ort/\(received)/bild.png")
        try f.write("Name", "ort/.finderchen-notizen.partial")

        XCTAssertNil(try f.finish(f.packJob(["ort"])).failure)

        XCTAssertEqual(
            Set(try f.entries("ort.zip")),
            ["ort", "ort/a.txt", "ort/tief", "ort/\(received)", "ort/\(received)/bild.png", "ort/.finderchen-notizen.partial"])
        let total = Int64("ganz".utf8.count + "angekommen".utf8.count + "Name".utf8.count)
        XCTAssertEqual(f.progress.last, TransferProgress(items: 1, totalItems: 1, bytes: total, totalBytes: total))

        // Chosen by itself: as a chosen `.DS_Store`.
        let alone = try f.finish(f.packJob(["ort/\(file)"]))
        XCTAssertEqual(alone.placed, [])
        XCTAssertEqual(alone.skipped, [f.url("ort/\(file)")])
    }

    /// The folder the archive grows in is itself packed.
    func testTheArchiveDoesNotPackItself() throws {
        let f = try TransferFixture()
        try f.write("x", "A/B/x.txt")
        try f.write("y", "A/B/y.txt")
        let outcome = try f.finish(f.packJob(["A/B/x.txt", "A"]))
        XCTAssertEqual(outcome.placed, [f.url("A/B/A.zip")])
        XCTAssertEqual(try f.entries("A/B/A.zip"), ["A", "A/B", "A/B/x.txt", "A/B/y.txt"])
        XCTAssertEqual(f.storedNames("A/B"), ["A.zip", "x.txt", "y.txt"])
    }

    func testTwoItemsOfOneNameAreAskedAbout() throws {
        let f = try TransferFixture()
        try f.write("erste", "a/x.txt")
        try f.write("zweite", "b/x.txt")
        let decider = ScriptedDecider()
        let job = f.packJob(["a/x.txt", "b/x.txt"], decider: decider)
        let outcome = try f.finish(job)
        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("b/x.txt"), reason: .taken)])
        XCTAssertEqual(outcome.skipped, [f.url("b/x.txt")])
        XCTAssertEqual(try f.entries("a/Archiv.zip"), ["x.txt"])
        XCTAssertEqual(try f.entry("x.txt", of: "a/Archiv.zip"), "erste")
        XCTAssertEqual(job.action, .pack(1))
    }

    // MARK: - Questions

    func testAnUnreadableFileIsSkippedOrTriedAgain() throws {
        for retries in [false, true] {
            let f = try TransferFixture()
            try f.write("offen", "Ordner/a.txt")
            try f.write("geheim", "Ordner/b.txt")
            try f.write("offen", "Ordner/c.txt")
            let locked = f.url("Ordner/b.txt")
            chmod(locked.path, 0)
            let decider = ScriptedDecider(onFailure: { _ in
                guard retries else { return .skip }
                chmod(locked.path, 0o600)
                return .retry
            })

            let outcome = try f.finish(f.packJob(["Ordner"], decider: decider))

            XCTAssertEqual(decider.failures, [FileFailure(url: locked, reason: .noPermission)])
            XCTAssertNil(outcome.failure)
            XCTAssertEqual(outcome.skipped, retries ? [] : [locked])
            XCTAssertEqual(try f.entry("Ordner/b.txt", of: "Ordner.zip"), retries ? "geheim" : nil)
            XCTAssertEqual(try f.entries("Ordner.zip").count, retries ? 4 : 3)
            XCTAssertEqual(f.progress.last?.bytes, retries ? 16 : 10)
        }
    }

    func testAllSkippedMakesNoArchive() throws {
        let f = try TransferFixture()
        try f.write("geheim", "ort/a.txt")
        chmod(f.url("ort/a.txt").path, 0)
        let outcome = try f.finish(f.packJob(["ort/a.txt"]))
        XCTAssertEqual(outcome.skipped, [f.url("ort/a.txt")])
        XCTAssertEqual(outcome.placed, [])
        XCTAssertEqual(f.storedNames("ort"), ["a.txt"])
    }

    func testCancelAsAnswerNamesTheFailure() throws {
        let f = try TransferFixture()
        try f.write("geheim", "ort/a.txt")
        chmod(f.url("ort/a.txt").path, 0)
        let outcome = try f.finish(f.packJob(["ort/a.txt"], decider: ScriptedDecider(onFailure: { _ in .cancel })))
        XCTAssertTrue(outcome.isCancelled)
        XCTAssertEqual(outcome.failure, FileFailure(url: f.url("ort/a.txt"), reason: .noPermission))
        XCTAssertEqual(f.storedNames("ort"), ["a.txt"])
    }

    /// A pipe nobody writes to would hold the job for ever if it were opened to read.
    func testPipesAreAskedAboutAndNeverOpened() throws {
        let f = try TransferFixture()
        try f.write("a", "Ordner/a.txt")
        XCTAssertEqual(mkfifo(f.url("Ordner/pipe").path, 0o600), 0)
        let decider = ScriptedDecider()
        let outcome = try f.finish(f.packJob(["Ordner"], decider: decider))
        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("Ordner/pipe"), reason: .unsupportedKind)])
        XCTAssertEqual(outcome.skipped, [f.url("Ordner/pipe")])
        XCTAssertEqual(try f.entries("Ordner.zip"), ["Ordner", "Ordner/a.txt"])
    }

    // MARK: - What changed meanwhile

    func testASourceReplacedWhileTheJobWaitsIsAskedAbout() throws {
        for retries in [false, true] {
            let f = try TransferFixture()
            try f.write("gewählt", "ort/a.txt")
            try f.write("anderes", "anderes.txt")
            let decider = ScriptedDecider(onFailure: { _ in retries ? .retry : .skip })
            let outcome = try f.finish(f.packJob(["ort/a.txt"], decider: decider)) { f.rename("anderes.txt", "ort/a.txt") }
            XCTAssertEqual(decider.failures, [FileFailure(url: f.url("ort/a.txt"), reason: .changed)])
            XCTAssertEqual(outcome.skipped, retries ? [] : [f.url("ort/a.txt")])
            XCTAssertEqual(f.storedNames("ort"), retries ? ["a.txt", "a.zip"] : ["a.txt"])
            if retries { XCTAssertEqual(try f.entry("a.txt", of: "ort/a.zip"), "anderes") }
        }
    }

    /// A folder swapped for a link after it was listed: what lies behind the link never gets into the archive.
    func testAFolderReplacedByALinkIsNotFollowed() throws {
        let f = try TransferFixture()
        try f.write("eigen", "Ordner/z/x.txt")
        try f.write("fremd", "außerhalb/x.txt")
        let (folder, outside) = (f.url("Ordner/z").path, f.url("außerhalb").path)
        let calls = HookCount()
        let decider = ScriptedDecider()
        let outcome = try f.finish(f.packJob(["Ordner"], decider: decider) { hooks in
            hooks.afterItem = {
                guard calls.next() == 2 else { return }  // Ordner, Ordner/z
                XCTAssertEqual(Darwin.rename(folder, folder + " weg"), 0)
                XCTAssertEqual(symlink(outside, folder), 0)
            }
        })
        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("Ordner/z"), reason: .changed)])
        XCTAssertEqual(outcome.skipped, [f.url("Ordner/z/x.txt")])
        XCTAssertEqual(try f.entries("Ordner.zip"), ["Ordner", "Ordner/z"])
    }

    func testAReplacedTargetFolderGetsNothing() throws {
        let f = try TransferFixture()
        try f.write("a", "ort/a.txt")
        // While it waits.
        let waiting = try f.finish(f.packJob(["ort/a.txt"])) {
            f.rename("ort", "alt")
            try f.temp.folder("ort")
        }
        XCTAssertEqual(waiting.failure, FileFailure(url: f.folder(of: "ort/a.txt"), reason: .targetChanged))
        XCTAssertEqual(f.storedNames("ort"), [])
        XCTAssertEqual(f.storedNames("alt"), ["a.txt"])

        // While it runs: the half archive goes from where the folder is now.
        try f.write("b", "platz/b.txt")
        let (place, moved) = (f.url("platz").path, f.url("verschoben").path)
        let running = try f.finish(f.packJob(["platz/b.txt"]) { hooks in
            hooks.beforeTakingName = { _ in
                XCTAssertEqual(Darwin.rename(place, moved), 0)
                XCTAssertEqual(mkdir(place, 0o700), 0)
            }
        })
        XCTAssertEqual(running.failure, FileFailure(url: f.folder(of: "platz/b.txt"), reason: .targetChanged))
        XCTAssertEqual(f.storedNames("platz"), [])
        XCTAssertEqual(f.storedNames("verschoben"), ["b.txt"])
        XCTAssertEqual(running.leftovers, [])
    }

    /// Another program's file under our provisional name never gets the archive's name, and is not removed either.
    func testAForeignFileInPlaceOfOursIsLeftAlone() throws {
        let f = try TransferFixture()
        try f.write("a", "ort/a.txt")
        let root = f.url("ort").path
        let outcome = try f.finish(f.packJob(["ort/a.txt"]) { hooks in
            hooks.beforeTakingName = { _ in
                for name in OwnTree.names(in: root) ?? [] where name.hasPrefix(".finderchen-") {
                    try? Data("fremd".utf8).write(to: URL(fileURLWithPath: "\(root)/neu"))
                    XCTAssertEqual(Darwin.rename("\(root)/neu", "\(root)/\(name)"), 0)
                }
            }
        })
        XCTAssertEqual(outcome.failure, FileFailure(url: f.url("ort/a.zip"), reason: .other(0)))
        XCTAssertEqual(outcome.placed, [])
        let foreign = try XCTUnwrap(f.storedNames("ort").first { $0.hasPrefix(".finderchen-") })
        XCTAssertEqual(f.text("ort/\(foreign)"), "fremd")
        XCTAssertEqual(f.storedNames("ort").count, 2)
    }

    func testAFolderWithoutWriteAccessFailsBeforeTheStart() throws {
        let f = try TransferFixture()
        try f.write("a", "ort/a.txt")
        chmod(f.url("ort").path, 0o500)
        let outcome = try f.finish(f.packJob(["ort/a.txt"]))
        XCTAssertEqual(outcome.failure, FileFailure(url: f.folder(of: "ort/a.txt"), reason: .noPermission))
        XCTAssertEqual(f.storedNames("ort"), ["a.txt"])
    }

    // MARK: - Cancel, clean-up, progress

    func testCancelLeavesNothingAndChangesNoSource() throws {
        for step in ["item", "bytes"] {
            let f = try TransferFixture()
            try f.write("a", "ort/Ordner/a.txt")
            try f.temp.file("ort/Ordner/groß.bin", size: 3 << 20)
            try f.write("z", "ort/Ordner/z.txt")
            let before = treeSnapshot(f.url("ort"))
            let control = f.control
            if step == "bytes" { f.onProgress = { if $0.bytes > 1 << 20 { control.cancel() } } }
            let calls = HookCount()
            let outcome = try f.finish(f.packJob(["ort/Ordner"]) { hooks in
                hooks.afterItem = { if step == "item", calls.next() == 2 { control.cancel() } }
            })
            XCTAssertTrue(outcome.isCancelled, step)
            XCTAssertNil(outcome.failure, step)
            XCTAssertEqual(outcome.placed, [], step)
            XCTAssertEqual(outcome.undo, [], step)
            XCTAssertEqual(outcome.leftovers, [], step)
            XCTAssertEqual(treeSnapshot(f.url("ort")), before, step)
        }
    }

    /// Also when the folder may no longer be looked into, so that nobody can tell whether the file is gone.
    func testWhatCannotBeRemovedIsNamed() throws {
        for mode: mode_t in [0o500, 0] {
            let f = try TransferFixture()
            try f.write("a", "ort/a.txt")
            let (folder, control) = (f.url("ort").path, f.control)
            let outcome = try f.finish(f.packJob(["ort/a.txt"]) { hooks in
                hooks.afterItem = {
                    chmod(folder, mode)
                    control.cancel()
                }
            })
            chmod(folder, 0o700)
            let left = try XCTUnwrap(outcome.leftovers.first)
            XCTAssertEqual(outcome.leftovers.count, 1)
            XCTAssertEqual(f.partialLeftovers, ["/ort/" + left.lastPathComponent])
            XCTAssertFalse(f.partials.isLeftover(left.lastPathComponent, isAlive: { _ in true }), "still in use for this run")
            XCTAssertEqual(f.text("ort/a.txt"), "a")
        }
    }

    func testProgressReachesTheTotals() throws {
        let f = try TransferFixture()
        try f.temp.folder("ort")
        try f.temp.file("ort/groß.bin", size: 5 << 20)
        try f.write("klein", "ort/klein.txt")
        try f.write("Notizen", "ort/.DS_Store")
        try f.finish(f.packJob(["ort"]))
        let total = Int64(5 << 20) + 5
        XCTAssertEqual(f.progress.first, TransferProgress(items: 0, totalItems: 1, bytes: 0, totalBytes: total))
        XCTAssertEqual(f.progress.last, TransferProgress(items: 1, totalItems: 1, bytes: total, totalBytes: total))
        XCTAssertGreaterThan(f.progress.count, 5, "on the way too")

        let empty = try TransferFixture()
        try empty.temp.file("a", size: 0)
        try empty.temp.file("b", size: 0)
        try empty.finish(empty.packJob(["a", "b"]))
        XCTAssertEqual(empty.progress.last, TransferProgress(items: 2, totalItems: 2, bytes: 0, totalBytes: 0))
    }
}

/// Packing as a job of the center: queue, pause, undo.
@MainActor
final class CenterPackTests: XCTestCase {
    private func pack(_ f: CenterFixture, _ items: [String], decider: TransferDecider = ScriptedDecider()) -> Task<OperationOutcome, Never> {
        Task { await f.center.pack(items.map(f.url), severalName: "Archiv", decider: decider) }
    }

    func testUndoTrashesTheArchiveWhileItIsUnchanged() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "ort/a.txt")
        let packed = await within("packed") { await self.pack(f, ["ort/a.txt"]).value }
        XCTAssertEqual(packed?.placed, [f.url("ort/a.zip")])
        XCTAssertEqual(f.folderReports.last?.map(\.path), [f.url("ort").path])
        XCTAssertEqual(f.center.undoAction, .pack(1))

        let bytes = try Data(contentsOf: f.url("ort/a.zip"))
        try (bytes + Data("mehr".utf8)).write(to: f.url("ort/a.zip"))
        let refused = await within("undo refused") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(refused??.failure, FileFailure(url: f.url("ort/a.zip"), reason: .changed))
        XCTAssertEqual(f.files.storedNames("ort"), ["a.txt", "a.zip"])
        XCTAssertEqual(f.files.storedNames("Trash"), [])

        try FileManager.default.removeItem(at: f.url("ort/a.zip"))
        let again = await within("packed again") { await self.pack(f, ["ort/a.txt"]).value }
        XCTAssertEqual(again?.placed, [f.url("ort/a.zip")])
        let undone = await within("undone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(undone??.failure)
        XCTAssertEqual(undone??.undone, .pack(1))
        XCTAssertEqual(f.files.storedNames("ort"), ["a.txt"])
        XCTAssertEqual(f.files.storedNames("Trash"), ["a.zip"])
    }

    func testPackingWaitsBehindATransferAcrossVolumes() async throws {
        let f = try CenterFixture(isSameVolume: { _, _ in false })
        try f.files.write("m", "von/m.txt")
        try f.files.write("a", "ort/a.txt")
        try f.files.temp.folder("nach")
        let hold = Hold(expectation(description: "the move runs"))
        f.center.hooks.beforeRun = { if $0 == 1 { hold.wait() } }
        let request = TransferRequest(kind: .move, sources: [f.url("von/m.txt")], folder: f.url("nach"))
        let move = Task { await f.center.transfer(request, decider: ScriptedDecider(), prepared: {}) }
        await fulfillment(of: [hold.reached], timeout: 30)
        f.center.pause(1)
        hold.release()
        await reach(f, "the move is paused") { f.job(1)?.state == .paused }

        let packing = pack(f, ["ort/a.txt"])
        await reach(f, "packing waits in the queue") { f.job(2)?.state == .waiting && f.job(2)?.isQueued == true }
        XCTAssertEqual(f.job(2)?.action, .pack(1))
        XCTAssertEqual(f.job(2)?.places, [f.url("ort/a.txt"), f.files.folder(of: "ort/a.txt")])
        XCTAssertTrue(f.center.isBusy(on: f.url("ort")))
        XCTAssertEqual(f.files.storedNames("ort"), ["a.txt"], "nothing is written before its turn")
        f.center.resume(1)
        let moved = await within("moved") { await move.value }
        XCTAssertNil(try XCTUnwrap(moved).failure)
        let packed = await within("packed") { await packing.value }
        XCTAssertEqual(packed?.placed, [f.url("ort/a.zip")])
        XCTAssertFalse(f.center.isBusy(on: f.url("ort")))
    }

    func testPauseHoldsTheProgress() async throws {
        let f = try CenterFixture(progressInterval: 0)
        try f.files.temp.folder("ort")
        try f.files.temp.file("ort/groß.bin", size: 4 << 20)
        let hold = Hold(expectation(description: "a first piece was read"))
        let calls = HookCount()
        let mayGoOn = Flag()
        let whilePaused = Log<Int64>()
        f.center.hooks.progressOffered = { _, progress in
            guard progress.bytes > 0 else { return }
            if calls.next() == 1 { hold.wait() } else if !mayGoOn.isSet { whilePaused.append(progress.bytes) }
        }
        let packing = pack(f, ["ort/groß.bin"])
        await fulfillment(of: [hold.reached], timeout: 30)
        // The centre says "paused" at once; only this tells that the writer has stopped.
        let stopped = expectation(description: "the writer waits")
        try XCTUnwrap(f.center.records[1]).control.onWaiting = { stopped.fulfill() }
        f.center.pause(1)
        hold.release()
        await fulfillment(of: [stopped], timeout: 30)
        await reach(f, "paused with the first piece shown") {
            f.job(1)?.state == .paused && (f.job(1)?.progress.bytes ?? 0) > 0
        }
        let paused = try XCTUnwrap(f.job(1)?.progress.bytes)
        XCTAssertLessThan(paused, 4 << 20)
        XCTAssertFalse(f.files.exists("ort/groß.zip"))
        mayGoOn.isSet = true
        f.center.resume(1)
        let outcome = await within("packed") { await packing.value }
        XCTAssertEqual(whilePaused.items, [], "nothing is read until the resume")
        XCTAssertGreaterThan(calls.value, 1)
        XCTAssertEqual(outcome?.placed, [f.url("ort/groß.zip")])
        XCTAssertEqual(f.progressSeen.last?.progress.bytes, 4 << 20)
    }

    func testCancelWhilePreparingEndsAtOnce() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "ort/a.txt")
        try f.files.write("b", "dort/b.txt")
        let hold = Hold(expectation(description: "about to prepare"))
        let prepared = expectation(description: "prepare ended too")
        let run = Log<Int>()
        f.center.hooks.beforePrepare = { if $0 == 1 { hold.wait() } }
        f.center.hooks.afterPrepare = { if $0 == 1 { prepared.fulfill() } }
        f.center.hooks.beforeRun = { run.append($0) }
        let packing = pack(f, ["ort/a.txt"])
        await fulfillment(of: [hold.reached], timeout: 30)
        f.center.cancel(1)
        let outcome = await within("cancelled") { await packing.value }
        XCTAssertEqual(outcome?.isCancelled, true)
        hold.release()
        await fulfillment(of: [prepared], timeout: 30)
        await drainMain()
        // The queue is serial: had the cancelled job got into it, it would be done before this one.
        let next = await within("the next job") { await self.pack(f, ["dort/b.txt"]).value }
        XCTAssertEqual(next?.placed, [f.url("dort/b.zip")])
        XCTAssertEqual(run.items, [2])
        XCTAssertEqual(f.files.storedNames("ort"), ["a.txt"])
        XCTAssertTrue(f.center.jobs.isEmpty)
    }
}
