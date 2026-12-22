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
                ("trash A", checkTrashedEarlier), ("trash B", checkTrashedTogether), ("trash C", checkUndoIntoTheTrash),
                ("tags", checkMergeKeepsAttributes),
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

        /// A file without attributes, whatever the system noted about it.
        func writeBare(_ text: String, _ name: String) throws {
            try write(text, name)
            unlink(url((name as NSString).deletingLastPathComponent).appendingPathComponent("._" + url(name).lastPathComponent).path)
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
        let decider = ScriptedDecider()
        let outcome = try p.run(.move, [p.url("x"), p.url("Ordner")], to: p.f.url("ziel"), decider)
        assertNote(p, "._x")
        assertNote(p, "Ordner/._y")
        // The system says ENOATTR to every look at the attributes of such a file, so it is not copied off the volume: it
        // is asked about, skipped here, and its folder stays whole.
        XCTAssertEqual(decider.failures.map(\.reason), [.other(ENOATTR), .other(ENOATTR)], p.label)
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
        XCTAssertEqual(setxattr(p.f.url("Baum/x").path, "org.example.note", "x", 1, 0, 0), 0)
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

    // MARK: - The volume's Trash

    /// The system's real Trash, for items on the image: only on GitHub, where there is no Trash of a user to reach.
    private func realTrasher() throws -> SystemTrasher? {
        guard ProcessInfo.processInfo.environment["CI"] != nil else { return nil }
        return SystemTrasher(trashFolder: SystemTrasher.systemTrashFolder, trashItem: {
            var place: NSURL?
            try FileManager.default.trashItem(at: $0, resultingItemURL: &place)
            return place as URL?
        })
    }

    /// Everything in the Trash of the image, by name.
    private func trashed(beside place: URL) -> String {
        let folder = place.deletingLastPathComponent()
        return (OwnTree.names(in: folder.path) ?? ["unreadable \(errno)"]).sorted().map {
            "\($0)=\((try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8)) ?? "?")"
        }.joined(separator: ", ")
    }

    private func checkTrashedEarlier(_ p: Place) throws {
        guard let trasher = try realTrasher() else { return }
        for withAttributes in [false, true] {
            let name = withAttributes ? "mit A" : "ohne A"
            try p.note("._" + name)
            let place = try trasher.trash(p.url("._" + name))
            try p.writeBare("x", name)
            if withAttributes { setxattr(p.url(name).path, "org.example.note", "x", 1, 0, 0) }
            let second = try trasher.trash(p.url(name))
            XCTAssertEqual(second.lastPathComponent, name + " 2", "\(p.label): \(trashed(beside: place))")
            XCTAssertEqual(try? String(contentsOf: place, encoding: .utf8), Self.note, "\(p.label) \(name)")
            // The system's own way does not look.
            if !withAttributes {
                try p.writeBare("x", name)
                try FileManager.default.trashItem(at: p.url(name), resultingItemURL: nil)
                XCTAssertNil(try? String(contentsOf: place, encoding: .utf8), p.label)
            }
        }
    }

    private func checkTrashedTogether(_ p: Place) throws {
        guard let trasher = try realTrasher() else { return }
        p.f.trasher = trasher
        try p.writeBare("x", "B")
        try p.note("._B")
        let decider = ScriptedDecider()
        let run = TrashRun(
            [p.url("._B"), p.url("B")], environment: p.f.environment, control: OperationControl(), decider: decider)
        try run.prepare()
        let outcome = run.run()
        XCTAssertEqual(outcome.trashed.count, 2, p.label)
        XCTAssertEqual(decider.failures, [], p.label)
        let undone = p.f.undo(UndoEntry(action: .trash(2), steps: outcome.undo)).outcome
        XCTAssertNil(undone.failure, p.label)
        XCTAssertEqual(p.text("B"), "x", p.label)
        assertNote(p, "._B")
    }

    private func checkUndoIntoTheTrash(_ p: Place) throws {
        guard let trasher = try realTrasher() else { return }
        p.f.trasher = trasher
        try p.f.write("x", "C")
        try p.f.write(Self.note, "._C")
        let outcome = try p.run(.copy, [p.f.url("C"), p.f.url("._C")])
        assertNote(p, "._C")
        let (remaining, undone) = p.f.undo(UndoEntry(action: .copy(2), steps: outcome.undo))
        XCTAssertNil(undone.failure, p.label)
        XCTAssertNil(remaining, p.label)
        // Where it lies in the Trash is not said: a further item tells the folder.
        try p.write("y", "C y")
        let list = trashed(beside: try trasher.trash(p.url("C y")))
        XCTAssertTrue(list.contains("._C=" + Self.note), "\(p.label): \(list)")
    }

    // MARK: - Real attributes

    private static let tag = "com.apple.metadata:_kMDItemUserTags"

    /// An empty resource fork: the header, room up to 256 bytes, and a map without types. Others are refused.
    private static let fork: Data = {
        let header: [UInt8] = [0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 30]
        return Data(header + [UInt8](repeating: 0, count: 240) + header + [0, 0, 0, 0, 0, 0, 0, 0, 0, 28, 0, 30, 255, 255])
    }()

    private func set(_ url: URL, _ name: String, _ value: Data) -> Int32 {
        value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, $0.count, 0, 0) } == 0 ? 0 : errno
    }

    private func attribute(_ url: URL, _ name: String) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = getxattr(url.path, name, &bytes, bytes.count, 0, 0)
        return count < 0 ? nil : Data(bytes.prefix(count))
    }

    /// Tags and resource forks of the children of a merged folder, with a name that sorts before "._", and attributes
    /// left alone by their file.
    private func checkMergeKeepsAttributes(_ p: Place) throws {
        let names = ["a", "(1).txt", "Unter"]
        let alone = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])
        let outside = p.f.root
        for (kind, isFromImage, isToImage) in [
            (TransferRequest.Kind.move, true, true), (.copy, true, true), (.move, true, false), (.move, false, true),
        ] {
            let label = "\(p.label) \(kind) \(isFromImage) \(isToImage)"
            let from = (isFromImage ? p.folder : outside).appendingPathComponent("von \(kind) \(isToImage)/Ordner")
            let to = (isToImage ? p.folder : outside).appendingPathComponent("nach \(kind) \(isFromImage)")
            try FileManager.default.createDirectory(at: from.appendingPathComponent("Unter"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: to.appendingPathComponent("Ordner"), withIntermediateDirectories: true)
            for name in names {
                let item = from.appendingPathComponent(name)
                if name != "Unter" { try Data("x".utf8).write(to: item) }
                XCTAssertEqual(set(item, Self.tag, Data("rot".utf8)), 0, label)
                if name != "Unter" { XCTAssertEqual(set(item, "com.apple.ResourceFork", Self.fork), 0, label) }
            }
            if isFromImage { try alone.write(to: from.appendingPathComponent("._weg")) }
            let decider = ScriptedDecider([(.merge, false)])
            let outcome = try p.run(kind, [from], to: to, decider)
            XCTAssertNil(outcome.failure, label)
            XCTAssertEqual(outcome.keptOriginals, [], label)
            XCTAssertEqual(decider.failures, [], label)
            if !isToImage {
                XCTAssertEqual(OwnTree.names(in: to.path + "/Ordner")?.sorted(), ["(1).txt", "._weg", "Unter", "a"], label)
            }
            for name in names {
                let item = to.appendingPathComponent("Ordner/" + name)
                XCTAssertEqual(attribute(item, Self.tag), Data("rot".utf8), "\(label) \(name)")
                if name != "Unter" { XCTAssertEqual(attribute(item, "com.apple.ResourceFork"), Self.fork, "\(label) \(name)") }
            }
            if isFromImage { XCTAssertEqual(try? Data(contentsOf: to.appendingPathComponent("Ordner/._weg")), alone, label) }
            XCTAssertEqual(FileChecks.info(from.path) == nil, kind == .move, label)
        }
        // Both chosen by hand.
        let hand = p.url("Hand")
        try FileManager.default.createDirectory(at: hand, withIntermediateDirectories: true)
        try p.write("h", "h")
        XCTAssertEqual(set(p.url("h"), Self.tag, Data("rot".utf8)), 0)
        let decider = ScriptedDecider()
        _ = try p.run(.move, [p.url("._h"), p.url("h")], to: hand, decider)
        XCTAssertEqual(attribute(hand.appendingPathComponent("h"), Self.tag), Data("rot".utf8), "\(p.label) chosen together")
        XCTAssertEqual(decider.failures, [])
    }
}
