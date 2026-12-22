import Darwin
import XCTest

@testable import FinderchenKit

/// The user's own "._x" on ExFAT and FAT32, where the system takes that name for the attributes of `x`: every way
/// finderchen gives an item its name, and what the system itself does to such a file. One mount of one small image each.
final class CompanionVolumeTests: XCTestCase {
    private static let note = "meine Notiz"

    func testExFAT() throws { try check("ExFAT", size: "10m") }
    func testFAT32() throws { try check("FAT32", size: "64m") }

    private func check(_ fileSystem: String, size: String) throws {
        try requireDiskTests()
        try OwnImage.with(size: size, fileSystem: fileSystem) { image in
            try image.assertOwn(image.volume())
            let checks: [(String, (Place) throws -> Void)] = [
                ("kernel", checkKernel), ("copy", checkCopy), ("move", checkMove), ("across", checkMoveAcross),
                ("number", checkNumber), ("merge", checkMerge), ("replace", checkReplace), ("forGood", checkReplaceForGood),
                ("rename", checkRename), ("folder", checkNewFolder), ("received", checkReceived), ("undo", checkUndo),
                ("delete", checkDeleteForGood), ("away", checkMoveAway), ("both", checkBoth),
            ]
            for (name, check) in checks {
                let place = try Place(name, on: image, fileSystem)
                do { try check(place) } catch { XCTFail("\(fileSystem) \(name): \(error)") }
            }
        }
    }

    /// A folder on the image, and a fixture beside it on the system's volume.
    private final class Place {
        let f: TransferFixture
        let folder: URL
        let label: String

        init(_ name: String, on image: OwnImage, _ fileSystem: String) throws {
            f = try TransferFixture()
            folder = image.mountPoint.appendingPathComponent(name)
            label = fileSystem + " " + name
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }

        func write(_ text: String, _ name: String) throws {
            try FileManager.default.createDirectory(at: url(name).deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url(name).path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }
            close(fd)
        }

        func note(_ name: String) throws { try write(CompanionVolumeTests.note, name) }
        func text(_ name: String) -> String? { try? String(contentsOf: url(name), encoding: .utf8) }

        func run(_ kind: TransferRequest.Kind, _ sources: [URL], to folder: URL? = nil, _ decider: ScriptedDecider = .init()) throws -> OperationOutcome {
            let transfer = Transfer(
                TransferRequest(kind: kind, sources: sources, folder: folder ?? self.folder), environment: f.environment,
                control: OperationControl(), decider: decider, progress: { _ in })
            try transfer.prepare()
            return transfer.run()
        }

        /// Every item with what it holds; "attributes" for real ones.
        func listing(_ sub: String = "") -> String {
            let folder = sub.isEmpty ? folder : url(sub)
            return (OwnTree.names(in: folder.path) ?? []).sorted().map { name in
                let path = folder.path + "/" + name
                let text = TreeStamp.isAppleDouble(path) ? "attributes" : (try? String(contentsOfFile: path, encoding: .utf8)) ?? "folder"
                return "\(name)=\(text)"
            }.joined(separator: ", ")
        }
    }

    private func assertNote(_ place: Place, _ name: String, line: UInt = #line) {
        XCTAssertEqual(place.text(name), Self.note, "\(place.label): \(name) in [\(place.listing())]", line: line)
    }

    // MARK: - The system itself

    /// What `Companions` protects against. Should the system stop doing this, the rule can go.
    private func checkKernel(_ p: Place) throws {
        try p.write("a", "a")
        try p.note("._neu")
        XCTAssertEqual(rename(p.url("a").path, p.url("neu").path), 0)
        XCTAssertNil(p.text("._neu"), "\(p.label): renamed onto the name")
        try p.note("._b")
        XCTAssertEqual(mkdir(p.url("b").path, 0o755), 0)
        XCTAssertNil(p.text("._b"), "\(p.label): made a folder")
        try p.note("._c")
        try p.write("c", "c")
        XCTAssertNil(p.text("._c"), "\(p.label): made a file")
        // Written after its file, it lies beside it until that goes.
        try p.note("._b")
        try p.note("._c")
        assertNote(p, "._b")
        assertNote(p, "._c")
        XCTAssertEqual(rename(p.url("c").path, p.url("d").path), 0)
        XCTAssertNil(p.text("._c"), p.label)
        assertNote(p, "._d")
        XCTAssertEqual(unlink(p.url("d").path), 0)
        XCTAssertNil(p.text("._d"), "\(p.label): deleted the file")
        XCTAssertEqual(rmdir(p.url("b").path), 0)
        XCTAssertNil(p.text("._b"), "\(p.label): deleted the folder")
    }

    // MARK: - Ways to a name

    private func checkCopy(_ p: Place) throws {
        try p.f.write("neu", "x")
        try p.f.write("neu", "Fotos/bild")
        try p.note("._x")
        try p.note("._Fotos")
        let outcome = try p.run(.copy, [p.f.url("x"), p.f.url("Fotos")])
        XCTAssertNil(outcome.failure)
        assertNote(p, "._x")
        assertNote(p, "._Fotos")
        XCTAssertEqual(outcome.placed.map(\.lastPathComponent), ["x 2", "Fotos 2"], p.label)
        // Attributes left behind by something gone still do not count.
        try Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]).write(to: p.url("._alt"))
        try p.f.write("neu", "alt")
        XCTAssertEqual(try p.run(.copy, [p.f.url("alt")]).placed.map(\.lastPathComponent), ["alt"], p.label)
    }

    private func checkMove(_ p: Place) throws {
        try p.write("neu", "von/x")
        try p.note("._x")
        let outcome = try p.run(.move, [p.url("von/x")])
        XCTAssertNil(outcome.failure)
        assertNote(p, "._x")
        XCTAssertEqual(outcome.placed.map(\.lastPathComponent), ["x 2"], p.label)
    }

    private func checkMoveAcross(_ p: Place) throws {
        try p.f.write("neu", "x")
        try p.note("._x")
        let outcome = try p.run(.move, [p.f.url("x")])
        XCTAssertNil(outcome.failure)
        assertNote(p, "._x")
        XCTAssertEqual(outcome.placed.map(\.lastPathComponent), ["x 2"], p.label)
        XCTAssertFalse(p.f.exists("x"))
    }

    /// The number has to be free of a "._" file as well.
    private func checkNumber(_ p: Place) throws {
        try p.f.write("neu", "x")
        try p.write("alt", "x")
        try p.note("._x 2")
        let outcome = try p.run(.copy, [p.f.url("x")], ScriptedDecider([(.keepBoth, false)]))
        assertNote(p, "._x 2")
        XCTAssertEqual(outcome.placed.map(\.lastPathComponent), ["x 3"], p.label)
        try p.note("._x Kopie")
        XCTAssertEqual(try p.run(.copy, [p.url("x")]).placed.map(\.lastPathComponent), ["x Kopie 2"], p.label)
        assertNote(p, "._x Kopie")
    }

    private func checkMerge(_ p: Place) throws {
        try p.f.write("neu", "Ordner/x")
        try p.note("Ordner/._x")
        let outcome = try p.run(.copy, [p.f.url("Ordner")], ScriptedDecider([(.merge, false)]))
        XCTAssertNil(outcome.failure)
        assertNote(p, "Ordner/._x")
        XCTAssertEqual(p.text("Ordner/x 2"), "neu", p.label)
    }

    private func checkReplace(_ p: Place) throws {
        try FileManager.default.createDirectory(at: p.url("Papierkorb"), withIntermediateDirectories: true)
        p.f.trasher = FakeTrasher(folder: p.url("Papierkorb"))
        try p.f.write("neu", "x")
        try p.write("alt", "x")
        try p.note("._x")
        let outcome = try p.run(.copy, [p.f.url("x")], ScriptedDecider([(.replace, false)]))
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(p.listing("Papierkorb"), "", p.label)
        assertNote(p, "._x")
        XCTAssertEqual(p.text("x"), "alt", p.label)
        XCTAssertEqual(p.text("x 2"), "neu", p.label)
    }

    private func checkReplaceForGood(_ p: Place) throws {
        p.f.trasher = FakeTrasher.unavailable
        try p.f.write("neu", "x")
        try p.write("alt", "x")
        try p.note("._x")
        let outcome = try p.run(.copy, [p.f.url("x")], ScriptedDecider([(.replace, false)], allowsDeletion: true))
        XCTAssertNil(outcome.failure)
        assertNote(p, "._x")
        XCTAssertEqual(p.text("x"), "alt", p.label)
        XCTAssertEqual(p.text("x 2"), "neu", p.label)
        // The place where the old one waits has to be free of a "._" file too.
        try p.f.write("neu", "y")
        try p.write("alt", "y")
        try p.note("._y 2")
        _ = try p.run(.copy, [p.f.url("y")], ScriptedDecider([(.replace, false)], allowsDeletion: true))
        assertNote(p, "._y 2")
        XCTAssertEqual(p.text("y"), "neu", p.label)
    }

    private func checkRename(_ p: Place) throws {
        try p.write("x", "x")
        try p.note("._y")
        let refused = FileJobs.rename(p.url("x"), to: "y").result
        assertNote(p, "._y")
        guard case .failure(let failure) = refused else { return XCTFail("\(p.label): renamed") }
        XCTAssertEqual(failure.reason, .taken)
        // Its own attributes are no obstacle, also when only the case changes.
        guard case .success = FileJobs.rename(p.url("x"), to: "X").result else { return XCTFail("\(p.label): refused") }
    }

    private func checkNewFolder(_ p: Place) throws {
        try p.note("._Neu")
        let made = FileJobs.createFolder(named: "Neu", in: p.folder).result
        assertNote(p, "._Neu")
        guard case .failure(let failure) = made else { return XCTFail("\(p.label): made") }
        XCTAssertEqual(failure.reason, .taken)
    }

    private func checkReceived(_ p: Place) throws {
        let received = try ReceivingFolder.create(in: p.folder, partials: p.f.partials).get()
        received.bind()
        try Data("neu".utf8).write(to: received.url.appendingPathComponent("a"))
        try p.note("._Empfangen")
        let ending = received.finish(giveUp: { _ in false }, as: "Empfangen", trasher: FakeTrasher.unavailable)
        assertNote(p, "._Empfangen")
        guard case .kept(let folder, _, _, _) = ending else { return XCTFail("\(ending)") }
        XCTAssertEqual(folder.lastPathComponent, "Empfangen 2", p.label)
    }

    private func checkUndo(_ p: Place) throws {
        try p.write("x", "von/x")
        let steps = try p.run(.move, [p.url("von/x")]).undo
        try p.note("von/._x")
        let (remaining, outcome) = p.f.undo(UndoEntry(action: .move(1), steps: steps))
        assertNote(p, "von/._x")
        XCTAssertEqual(outcome.failure?.reason, .taken, p.label)
        XCTAssertNotNil(remaining)
        XCTAssertEqual(p.text("x"), "x", p.label)
    }

    // MARK: - An item that leaves its own "._" file

    private func checkDeleteForGood(_ p: Place) throws {
        func trash(_ name: String, with trasher: FakeTrasher) throws -> OperationOutcome {
            p.f.trasher = trasher
            let run = TrashRun(
                [p.url(name)], environment: p.f.environment, control: OperationControl(),
                decider: ScriptedDecider(allowsDeletion: true))
            try run.prepare()
            return run.run()
        }
        // The Trash takes it along, and undo brings it back.
        try FileManager.default.createDirectory(at: p.url("Papierkorb"), withIntermediateDirectories: true)
        try p.write("x", "x")
        try p.note("._x")
        let trashed = try trash("x", with: FakeTrasher(folder: p.url("Papierkorb")))
        assertNote(p, "Papierkorb/._x")
        XCTAssertNil(p.f.undo(UndoEntry(action: .trash(1), steps: trashed.undo)).outcome.failure)
        assertNote(p, "._x")
        // Without a Trash it goes with its file. Known, not solved.
        XCTAssertEqual(try trash("x", with: .unavailable).deletedForGood.count, 1)
        XCTExpectFailure("deleting x for good takes the user's own ._x with it") { assertNote(p, "._x") }
    }

    private func checkMoveAway(_ p: Place) throws {
        try p.f.temp.folder("ziel")
        try p.write("x", "x")
        try p.note("._x")
        try p.write("bild", "Ordner/bild")
        try p.write("y", "Ordner/y")
        try p.note("Ordner/._y")
        let outcome = try p.run(.move, [p.url("x"), p.url("Ordner")], to: p.f.url("ziel"))
        assertNote(p, "._x")
        assertNote(p, "Ordner/._y")
        // Such a file is not copied off the volume: it is asked about, skipped here, and its folder stays whole.
        XCTAssertFalse(p.f.exists("ziel/x"), p.label)
        XCTAssertEqual(p.text("x"), "x", p.label)
        XCTAssertEqual(outcome.keptOriginals, [p.url("Ordner")], p.label)
        XCTAssertEqual(p.f.text("ziel/Ordner/._y"), Self.note, p.label)
        // Within the volume it goes along.
        try FileManager.default.createDirectory(at: p.url("ziel"), withIntermediateDirectories: true)
        _ = try p.run(.move, [p.url("x")], to: p.url("ziel"))
        assertNote(p, "ziel/._x")
        // A folder emptied by a merge stays when a "._" file beside it would go with it.
        try p.write("z", "Baum/z")
        try p.note("._Baum")
        try p.write("w", "ziel/Baum/w")
        _ = try p.run(.move, [p.url("Baum")], to: p.url("ziel"), ScriptedDecider([(.merge, false)]))
        XCTAssertEqual(p.text("ziel/Baum/z"), "z", p.label)
        assertNote(p, "._Baum")
    }

    /// The user's own "._x" and `x` in one job, in both orders and as a whole folder.
    private func checkBoth(_ p: Place) throws {
        try p.f.write(Self.note, "Baum/._x")
        try p.f.write("x", "Baum/x")
        for (folder, names, placed) in [("a", ["._x", "x"], ["._x", "x 2"]), ("b", ["x", "._x"], ["x", "._x 2"])] {
            try FileManager.default.createDirectory(at: p.url(folder), withIntermediateDirectories: true)
            let decider = ScriptedDecider(folder == "a" ? [] : [(.keepBoth, false)])
            let outcome = try p.run(.copy, names.map { p.f.url("Baum/" + $0) }, to: p.url(folder), decider)
            XCTAssertEqual(outcome.placed.map(\.lastPathComponent), placed, p.label)
            assertNote(p, folder + "/" + (folder == "a" ? "._x" : "._x 2"))
        }
        let decider = ScriptedDecider()
        let outcome = try p.run(.copy, [p.f.url("Baum")], decider)
        XCTAssertEqual(decider.failures.map(\.reason), [.taken], p.label)
        XCTAssertEqual(outcome.skipped, [p.f.url("Baum/x")], p.label)
        assertNote(p, "Baum/._x")
    }
}
