import Darwin
import XCTest

@testable import FinderchenKit

/// The user's own "._x" makes the name `x` taken where the volume keeps attributes in "._" files. The volume is
/// pretended: this one leaves such files alone, so what is checked is where finderchen puts things. What the system
/// does to them is in `CompanionVolumeTests`.
final class CompanionTests: XCTestCase {
    private let note = "meine Notiz"
    private static let attributes = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])

    private func fixture(isInFiles: Bool = true) throws -> TransferFixture {
        let f = try TransferFixture()
        f.keepsAttributesInFiles = { _ in isInFiles }
        try f.temp.folder("ziel")
        return f
    }

    private func names(_ outcome: OperationOutcome) -> [String] { outcome.placed.map(\.lastPathComponent) }

    // MARK: - The rule

    func testWhatMakesANameTaken() throws {
        let f = try fixture()
        let path = f.url("ziel/x").path
        let companions = Companions(keepsAttributesInFiles: { _ in true })
        XCTAssertNil(companions.foreign(of: path))
        try Self.attributes.write(to: f.url("ziel/._x"))
        XCTAssertNil(companions.foreign(of: path), "left behind by an x that is gone")
        chmod(f.url("ziel/._x").path, 0)
        XCTAssertEqual(companions.foreign(of: path), f.url("ziel/._x").path, "unreadable: not known as attributes")
        try FileManager.default.removeItem(at: f.url("ziel/._x"))
        try f.write(note, "ziel/._x")
        XCTAssertEqual(companions.foreign(of: path), f.url("ziel/._x").path)
        assertFailure(try companions.requireNone(of: path), .taken)
        XCTAssertNil(Companions(keepsAttributesInFiles: { _ in false }).foreign(of: path))
        XCTAssertNil(Companions().foreign(of: path), "this volume keeps attributes itself")
        // What lies at the name itself is not the business of this rule.
        try f.write("x", "ziel/x")
        XCTAssertNoThrow(try companions.requireNone(of: path))
    }

    /// One question about the volume for a whole job, however many items and folders it has.
    func testTheVolumeIsAskedOnce() throws {
        let f = try fixture()
        let calls = HookCount()
        f.keepsAttributesInFiles = { _ in
            _ = calls.next()
            return false
        }
        for number in 0..<20 { try f.write("x", "von/\(number)/unter/x") }
        XCTAssertNil(try f.run(.copy, (0..<20).map { "von/\($0)" }, to: "ziel").failure)
        XCTAssertEqual(calls.next(), 2)
    }

    // MARK: - Transfers

    func testTheNextFreeNameIsTaken() throws {
        for kind in [TransferRequest.Kind.copy, .move, .receive] {
            for isSameVolume in [true, false] {
                let f = try fixture()
                f.isSameVolume = { _, _ in isSameVolume }
                try f.write("neu", "von/x.txt")
                try f.write("neu", "von/Fotos/bild")
                for name in ["._x.txt", "._x 2.txt", "._Fotos"] { try f.write(note, "ziel/" + name) }
                let decider = ScriptedDecider()
                let outcome = try f.run(kind, ["von/x.txt", "von/Fotos"], to: "ziel", decider: decider)
                XCTAssertNil(outcome.failure)
                XCTAssertEqual(names(outcome), ["x 3.txt", "Fotos 2"], "\(kind) \(isSameVolume)")
                XCTAssertEqual(decider.conflicts.count + decider.failures.count, 0)
                for name in ["._x.txt", "._x 2.txt", "._Fotos"] { XCTAssertEqual(f.text("ziel/" + name), note) }
                XCTAssertEqual(f.exists("von/x.txt"), kind == .copy)
                XCTAssertEqual(f.partialLeftovers, [])
            }
        }
    }

    func testAttributesAndNativeVolumesChangeNothing() throws {
        for isInFiles in [true, false] {
            let f = try fixture(isInFiles: isInFiles)
            try f.write("neu", "x")
            try (isInFiles ? Self.attributes : Data(note.utf8)).write(to: f.url("ziel/._x"))
            XCTAssertEqual(names(try f.run(.copy, ["x"], to: "ziel")), ["x"])
        }
    }

    func testOneThatComesInTheLastMoment() throws {
        let f = try fixture()
        try f.write("neu", "x")
        let transfer = f.transfer(.copy, ["x"], to: "ziel", decider: ScriptedDecider())
        transfer.afterStaging = { [note] _ in try? f.write(note, "ziel/._x") }
        try transfer.prepare()
        XCTAssertEqual(names(transfer.run()), ["x 2"])
    }

    func testACopyBesideItsOriginal() throws {
        let f = try fixture()
        try f.write("x", "ziel/x")
        try f.write(note, "ziel/._x Kopie")
        XCTAssertEqual(names(try f.run(.copy, ["ziel/x"], to: "ziel")), ["x Kopie 2"])
    }

    func testReplaceKeepsBothInstead() throws {
        for hasTrash in [true, false] {
            let f = try fixture()
            if !hasTrash { f.trasher = FakeTrasher.unavailable }
            try f.write("neu", "x")
            try f.write("alt", "ziel/x")
            try f.write(note, "ziel/._x")
            let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true)
            let outcome = try f.run(.copy, ["x"], to: "ziel", decider: decider)
            XCTAssertNil(outcome.failure)
            XCTAssertEqual(names(outcome), ["x 2"])
            XCTAssertEqual(f.text("ziel/x"), "alt")
            XCTAssertEqual(f.text("ziel/._x"), note)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.trash.path), [])
            XCTAssertEqual(decider.deletionRequests, [], "nothing is deleted, so nothing is asked")
        }
    }

    /// The old item is in the Trash already and is not put back over the file: the new one lies beside it.
    func testReplaceWhenOneComesInTheLastMoment() throws {
        let f = try fixture()
        try f.write("neu", "x")
        try f.write("alt", "ziel/x")
        let decider = ScriptedDecider([(.replace, false)])
        let transfer = f.transfer(.copy, ["x"], to: "ziel", decider: decider)
        transfer.beforeTakingOldName = { [note] _ in try? f.write(note, "ziel/._x") }
        try transfer.prepare()
        let outcome = transfer.run()
        XCTAssertEqual(decider.failures, [])
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(names(outcome), ["x 2"])
        XCTAssertFalse(f.exists("ziel/x"))
        XCTAssertEqual(f.text("Trash/x"), "alt")
    }

    /// Without a Trash the old item waits beside its name: the user learns what is in the way and where it lies, and
    /// trying again places the new one.
    func testReplaceForGoodWhenOneComesInTheLastMoment() throws {
        for answer in [FailureChoice.retry, .skip] {
            let f = try fixture()
            f.trasher = FakeTrasher.unavailable
            try f.write("neu", "x")
            try f.write("alt", "ziel/x")
            let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true, onFailure: { _ in answer })
            let transfer = f.transfer(.copy, ["x"], to: "ziel", decider: decider)
            transfer.beforeTakingOldName = { [note] _ in try? f.write(note, "ziel/._x") }
            try transfer.prepare()
            let outcome = transfer.run()
            XCTAssertEqual(decider.failures.map(\.reason), [.taken])
            XCTAssertEqual(decider.failures.first?.url.lastPathComponent, "._x")
            XCTAssertEqual(decider.failures.first?.heldAs?.lastPathComponent, "x 2")
            XCTAssertEqual(names(outcome), answer == .retry ? ["x 3"] : [])
            XCTAssertEqual(f.text("ziel/x 2"), "alt")
            XCTAssertEqual(f.text("ziel/x 3"), answer == .retry ? "neu" : nil)
            XCTAssertEqual(f.text("ziel/._x"), note)
            XCTAssertEqual(f.partialLeftovers, [])
        }
    }

    func testTheOldItemWaitsUnderAFreeName() throws {
        let f = try fixture()
        f.trasher = FakeTrasher.unavailable
        try f.write("neu", "x")
        try f.write("alt", "ziel/x")
        try f.write(note, "ziel/._x 2")
        let transfer = f.transfer(.copy, ["x"], to: "ziel", decider: ScriptedDecider([(.replace, false)], allowsDeletion: true))
        let waits = HookCount()
        transfer.beforeTakingOldName = { _ in if f.text("ziel/x 3") == "alt" { _ = waits.next() } }
        try transfer.prepare()
        XCTAssertEqual(names(transfer.run()), ["x"])
        XCTAssertEqual(waits.next(), 2)
        XCTAssertEqual(f.text("ziel/x"), "neu")
    }

    /// Both cannot lie in one folder there: the user is asked, instead of losing the one copied first.
    func testBothInOneFolder() throws {
        let f = try fixture()
        for name in ["x", "Unter/bild"] { try f.write("neu", "Baum/" + name) }
        for name in ["._x", "._Unter"] { try f.write(note, "Baum/" + name) }
        let decider = ScriptedDecider()
        let outcome = try f.run(.copy, ["Baum"], to: "ziel", decider: decider)
        XCTAssertEqual(decider.failures.map(\.reason), [.taken, .taken])
        XCTAssertEqual(Set(decider.failures.map(\.url.lastPathComponent)), ["._x", "._Unter"])
        XCTAssertEqual(Set(outcome.skipped.map(\.lastPathComponent)), ["x", "Unter"])
        XCTAssertEqual(f.text("ziel/Baum/._x"), note)
    }

    // MARK: - Leaving a place

    /// The system deletes "._x" together with `x`: the original stays when one came after the copy was made.
    func testTheOriginalOfAMoveStaysWithItsForeignFile() throws {
        let f = try fixture()
        f.isSameVolume = { _, _ in false }
        // Only where the items come from: where they go, both could not lie in one folder.
        f.keepsAttributesInFiles = { $0.hasSuffix("/von") }
        for name in ["x", "Ordner/y", "Leer/z"] { try f.write("neu", "von/" + name) }
        let transfer = f.transfer(.move, ["von/x", "von/Ordner", "von/Leer"], to: "ziel", decider: ScriptedDecider())
        transfer.beforeRemovingOriginals = { [note] _ in
            for name in ["._x", "._Leer"] { try? f.write(note, "von/" + name) }
        }
        try transfer.prepare()
        let outcome = transfer.run()
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.keptOriginals, [f.url("von/x"), f.url("von/Leer")])
        XCTAssertEqual(f.text("von/x"), "neu")
        XCTAssertEqual(f.text("ziel/x"), "neu")
        XCTAssertFalse(f.exists("von/Ordner"))
        XCTAssertEqual(f.text("von/Leer/z"), "neu", "the whole original")
        // Undo takes the copies away and brings back what left.
        XCTAssertNil(f.undo(UndoEntry(action: .move(3), steps: outcome.undo)).outcome.failure)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url("ziel").path), [])
        for name in ["x", "Ordner/y", "Leer/z"] { XCTAssertEqual(f.text("von/" + name), "neu", name) }
        for name in ["._x", "._Leer"] { XCTAssertEqual(f.text("von/" + name), note) }
    }

    func testAChildStaysWithItsForeignFile() throws {
        let f = try fixture()
        f.isSameVolume = { _, _ in false }
        try f.write("neu", "von/Ordner/y")
        let transfer = f.transfer(.move, ["von/Ordner"], to: "ziel", decider: ScriptedDecider())
        transfer.beforeRemovingOriginals = { [note] _ in try? f.write(note, "von/Ordner/._y") }
        try transfer.prepare()
        XCTAssertEqual(transfer.run().keptOriginals, [f.url("von/Ordner")])
        XCTAssertEqual(f.text("von/Ordner/y"), "neu")
    }

    func testAnEmptiedFolderStaysWithItsForeignFile() throws {
        let f = try fixture()
        try f.write("neu", "von/Baum/x")
        try f.write("alt", "ziel/Baum/y")
        try f.write(note, "von/._Baum")
        let outcome = try f.run(.move, ["von/Baum"], to: "ziel", decider: ScriptedDecider([(.merge, false)]))
        XCTAssertEqual(outcome.keptOriginals.map(\.path), [f.url("von/Baum").path], "said like other originals that stay")
        XCTAssertEqual(f.text("ziel/Baum/x"), "neu")
        XCTAssertTrue(f.exists("von/Baum"))
    }

    /// Attributes go along with their file: on their own they would be asked about or lost.
    func testAttributesAreNoItemsOfTheirOwn() throws {
        for kind in [TransferRequest.Kind.move, .copy] {
            for isInFiles in [true, false] {
                let f = try fixture(isInFiles: isInFiles)
                try f.temp.folder("ziel/Baum")
                for name in ["x", "Baum/y"] { try f.write("neu", "von/" + name) }
                for name in ["._x", "Baum/._y", "Baum/._weg"] { try Self.attributes.write(to: f.url("von/" + name)) }
                try f.write(note, "von/Baum/._eigenes")
                let decider = ScriptedDecider([(.merge, false)])
                let outcome = try f.run(kind, ["von/._x", "von/x", "von/Baum"], to: "ziel", decider: decider)
                XCTAssertNil(outcome.failure)
                XCTAssertEqual(decider.failures, [])
                XCTAssertEqual(names(outcome), isInFiles ? ["x", "Baum"] : ["._x", "x", "Baum"])
                XCTAssertEqual(f.exists("ziel/Baum/._y"), !isInFiles)
                XCTAssertTrue(f.exists("ziel/Baum/._weg"), "without its file it is an item like others")
                XCTAssertEqual(f.text("ziel/Baum/._eigenes"), note)
            }
        }
    }

    // MARK: - The Trash

    func testTheTrashIsANameToo() throws {
        let f = try fixture()
        let bin = f.trash
        let calls = HookCount()
        let trasher = { (isInFiles: Bool) in
            SystemTrasher(trashFolder: { _ in bin }, keepsAttributesInFiles: { _ in isInFiles }) { url in
                _ = calls.next()
                let place = bin.appendingPathComponent(url.lastPathComponent)
                try FileMover.move(url, to: place)
                return place
            }
        }
        for name in ["a.txt", "b"] { try f.write(name, "von/" + name) }
        for name in ["._a.txt", "._a 2.txt"] { try f.write(note, "Trash/" + name) }
        XCTAssertEqual(try trasher(true).trash(f.url("von/a.txt")).path, f.url("Trash/a 3.txt").path)
        XCTAssertEqual(f.text("Trash/a 3.txt"), "a.txt")
        XCTAssertFalse(f.exists("von/a.txt"))
        XCTAssertEqual(calls.next(), 1, "not through the system")
        // Nothing in the way, or a volume that keeps attributes itself: the system's own way.
        XCTAssertEqual(try trasher(true).trash(f.url("von/b")).path, f.url("Trash/b").path)
        try f.write("a", "von/a.txt")
        XCTAssertEqual(try trasher(false).trash(f.url("von/a.txt")).path, f.url("Trash/a.txt").path)
        XCTAssertEqual(calls.next(), 4)
    }

    // MARK: - Rename, new folder, received files

    func testRenameAndNewFolderAreRefused() throws {
        let f = try fixture()
        try f.write("x", "ziel/x")
        for name in ["._x", "._y"] { try f.write(note, "ziel/" + name) }
        let companions = Companions(keepsAttributesInFiles: { _ in true })
        for result in [
            FileJobs.rename(f.url("ziel/x"), to: "y", companions: companions).result,
            FileJobs.createFolder(named: "y", in: f.url("ziel"), companions: companions).result,
        ] {
            guard case .failure(let failure) = result else { return XCTFail("\(result)") }
            XCTAssertEqual(failure.reason, .taken)
            XCTAssertEqual(failure.url.lastPathComponent, "._y", "names what is in the way")
        }
        XCTAssertFalse(f.exists("ziel/y"))
        // Its own neighbour does not hold back a change of case.
        guard case .success = FileJobs.rename(f.url("ziel/x"), to: "X", companions: companions).result else { return XCTFail() }
        guard case .success = FileJobs.rename(f.url("ziel/X"), to: "y").result else { return XCTFail("a native volume") }
    }

    @MainActor
    func testTheCenterAsksItsEnvironment() async throws {
        let f = try fixture()
        try f.write("x", "ziel/x")
        try f.write(note, "ziel/._y")
        let center = OperationCenter(environment: f.environment)
        let renamed = await center.rename(f.url("ziel/x"), to: "y")
        let made = await center.createFolder(named: "y", in: f.url("ziel"))
        XCTAssertThrowsError(try renamed.get())
        XCTAssertThrowsError(try made.get())
        XCTAssertFalse(f.exists("ziel/y"))
    }

    func testReceivedFilesGetTheNextFreeName() throws {
        let f = try fixture()
        let received = try ReceivingFolder.create(in: f.url("ziel"), partials: f.partials).get()
        received.bind()
        received.companions = Companions(keepsAttributesInFiles: { _ in true })
        try Data("neu".utf8).write(to: received.url.appendingPathComponent("a"))
        try f.write(note, "ziel/._Empfangen")
        let ending = received.finish(giveUp: { _ in false }, as: "Empfangen", trasher: FakeTrasher.unavailable)
        guard case .kept(let folder, _, _, _) = ending else { return XCTFail("\(ending)") }
        XCTAssertEqual(folder.lastPathComponent, "Empfangen 2")
    }

    /// The same after a crash, when the next start makes the folder visible.
    func testAReceivedLeftoverGetsTheNextFreeName() throws {
        let f = try fixture()
        try f.write("neu", "ziel/.verborgen/a")
        try f.write(note, "ziel/._Empfangen")
        let path = f.url("ziel/.verborgen").path
        ReceivedLeftover.reveal(
            path, identity: try XCTUnwrap(Identity(path: path)), in: f.url("ziel"), as: "Empfangen",
            companions: Companions(keepsAttributesInFiles: { _ in true }))
        XCTAssertEqual(f.text("ziel/Empfangen 2/a"), "neu")
        XCTAssertFalse(f.exists("ziel/Empfangen"))
        XCTAssertEqual(f.text("ziel/._Empfangen"), note)
    }

    // MARK: - Undo

    func testUndoIsRefusedBeforeAnythingChanges() throws {
        for isSameVolume in [true, false] {
            let f = try fixture()
            f.isSameVolume = { _, _ in isSameVolume }
            for name in ["a", "b"] { try f.write(name, "von/" + name) }
            let entry = try f.entry(.move, ["von/a", "von/b"], to: "ziel")
            try f.write(note, "von/._a")
            let (remaining, outcome) = f.undo(entry)
            XCTAssertEqual(outcome.failure?.reason, .taken)
            XCTAssertEqual(outcome.failure?.url.lastPathComponent, "._a")
            XCTAssertEqual(remaining?.steps, entry.steps)
            XCTAssertEqual(f.text("ziel/b"), "b", "nothing went back")
        }
    }

    func testUndoLooksAgainBeforeEachStep() throws {
        for isSameVolume in [true, false] {
            let f = try fixture()
            f.isSameVolume = { _, _ in isSameVolume }
            try f.write("a", "von/a")
            let entry = try f.entry(.move, ["von/a"], to: "ziel")
            let (remaining, outcome) = f.undo(entry) { [note] runner in
                runner.beforeStep = { _ in try? f.write(note, "von/._a") }
            }
            XCTAssertEqual(outcome.failure?.reason, .taken)
            XCTAssertNotNil(remaining)
            XCTAssertFalse(f.exists("von/a"))
            XCTAssertEqual(f.text("ziel/a"), "a")
            XCTAssertEqual(f.partialLeftovers, [])
        }
    }

    func testUndoDoesNotMakeAFolderOverIt() throws {
        let f = try fixture()
        try f.write("neu", "von/Baum/x")
        try f.write("alt", "ziel/Baum/y")
        let entry = try f.entry(.move, ["von/Baum"], to: "ziel", decider: ScriptedDecider([(.merge, false)]))
        try f.write(note, "von/._Baum")
        XCTAssertEqual(f.undo(entry).outcome.failure?.reason, .taken)
        XCTAssertFalse(f.exists("von/Baum"))
        // Gone again: undo goes on.
        try FileManager.default.removeItem(at: f.url("von/._Baum"))
        XCTAssertNil(f.undo(entry).outcome.failure)
        XCTAssertEqual(f.text("von/Baum/x"), "neu")
    }
}
