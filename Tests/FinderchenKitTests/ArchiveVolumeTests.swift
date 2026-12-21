import Darwin
import XCTest

@testable import FinderchenKit

/// Packing and unpacking on ExFAT: no exclusive rename, inode numbers that change, attributes in "._" files.
/// Everything shares one mount of one small image.
final class ArchiveVolumeTests: XCTestCase {
    private typealias A = HostileArchives

    private func job(
        _ f: TransferFixture, unpack archives: [URL], decider: ScriptedDecider = ScriptedDecider(), hooks: ArchiveJob.Hooks = .init()
    ) throws -> OperationOutcome {
        try f.finish(
            UnpackJob(
                archives, environment: f.environment, control: OperationControl(), decider: decider, hooks: hooks, progress: { _ in }))
    }

    private func names(_ folder: URL) -> [String] { (OwnTree.names(in: folder.path) ?? []).sorted() }

    /// Without the "._" files the volume keeps beside every file the system noted something about.
    private func ownNames(_ folder: URL) -> [String] { names(folder).filter { !$0.hasPrefix("._") } }

    private func folder(_ name: String, on image: OwnImage) throws -> URL {
        let url = image.mountPoint.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func archive(_ name: String, in folder: URL, _ entries: [ZipBuilder.Entry], isMarked: Bool = false) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(A.bytes(entries)).write(to: url)
        if isMarked { setQuarantine(url) }
        return url
    }

    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    func testExFAT() throws {
        try requireDiskTests()
        try OwnImage.with(fileSystem: "ExFAT") { image in
            try image.assertOwn(image.volume())
            let f = try TransferFixture()
            try checkTakenNames(f, image)
            try checkPackingWithoutAttributeFiles(f, image)
            try checkAttributeFiles(f, image)
            try checkDittoArchives(f, image)
            try checkResourceForkName(image)
            try checkLinks(f, image)
            let partials = FileManager.default.enumerator(atPath: image.mountPoint.path)?.compactMap { $0 as? String }
                .filter { $0.contains(".partial") }
            XCTAssertEqual(partials, [])
        }
    }

    private func checkTakenNames(_ f: TransferFixture, _ image: OwnImage) throws {
        let place = try folder("Namen", on: image)
        let source = place.appendingPathComponent("a.txt")
        try Data("neu".utf8).write(to: source)
        try Data("fremd 1".utf8).write(to: place.appendingPathComponent("a.zip"))
        // Without RENAME_EXCL as well: the name taken in the last moment is left alone.
        let calls = HookCount()
        var hooks = ArchiveJob.Hooks()
        hooks.beforeTakingName = { if calls.next() == 1 { try? Data("fremd 2".utf8).write(to: $0) } }
        let packed = try f.finish(
            PackJob(
                [source], severalName: "Archiv", environment: f.environment, control: OperationControl(),
                decider: ScriptedDecider(), hooks: hooks, progress: { _ in }))
        XCTAssertNil(packed.failure)
        XCTAssertEqual(packed.placed.map(\.lastPathComponent), ["a 3.zip"])
        XCTAssertEqual(ownNames(place), ["a 2.zip", "a 3.zip", "a.txt", "a.zip"])
        XCTAssertEqual(text(place.appendingPathComponent("a.zip")), "fremd 1")
        XCTAssertEqual(text(place.appendingPathComponent("a 2.zip")), "fremd 2")
        let own = try OpenArchive(place.appendingPathComponent("a 3.zip"))
        XCTAssertEqual(try own.directory().entries.map(\.path), ["a.txt"])

        let several = try archive("Fotos.zip", in: place, [A.file("x"), A.file("y")])
        let single = try archive("Paket.zip", in: place, [A.file("Ordner/z", "z")])
        for name in ["Fotos", "Ordner"] { try Data("fremd".utf8).write(to: place.appendingPathComponent(name)) }
        let unpacked = try job(f, unpack: [several, single])
        XCTAssertNil(unpacked.failure)
        XCTAssertEqual(unpacked.placed.map(\.lastPathComponent), ["Fotos 2", "Ordner 2"])
        XCTAssertEqual(ownNames(place.appendingPathComponent("Fotos 2")), ["x", "y"])
        XCTAssertEqual(text(place.appendingPathComponent("Ordner 2/z")), "z")
        for name in ["Fotos", "Ordner"] { XCTAssertEqual(text(place.appendingPathComponent(name)), "fremd") }
        // Undo still knows them on this volume.
        for step in packed.undo + unpacked.undo {
            guard case .trashCreated(let url, let stamp) = step else { return XCTFail("\(step)") }
            XCTAssertEqual(try TreeStamp.read(url), stamp, url.lastPathComponent)
        }
    }

    /// The volume's own "._" files are attributes, which no archive of ours keeps; a lone one is a file.
    private func checkPackingWithoutAttributeFiles(_ f: TransferFixture, _ image: OwnImage) throws {
        let place = try folder("Packen/Ordner", on: image)
        let file = place.appendingPathComponent("x")
        try Data("x".utf8).write(to: file)
        XCTAssertEqual(setxattr(file.path, "org.example.note", "x", 1, 0, 0), 0)
        try Data("allein".utf8).write(to: place.appendingPathComponent("._waise"))
        XCTAssertTrue(names(place).contains("._x"))
        let outcome = try f.finish(
            PackJob(
                [place], severalName: "Archiv", environment: f.environment, control: OperationControl(),
                decider: ScriptedDecider(), progress: { _ in }))
        XCTAssertNil(outcome.failure)
        let packed = try XCTUnwrap(outcome.placed.first)
        XCTAssertEqual(try OpenArchive(packed).directory().entries.map(\.path), ["Ordner", "Ordner/._waise", "Ordner/x"])
    }

    /// Question (a): what the bare extractor meets, and what the job makes of it.
    private func checkAttributeFiles(_ f: TransferFixture, _ image: OwnImage) throws {
        let attributes = String(decoding: [0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00], as: UTF8.self)
        let orders = [
            "x first": [A.file("x"), A.file("._x", attributes), A.folder("o/"), A.file("o/._y", attributes), A.file("o/y")],
            "._x first": [A.file("._x", attributes), A.file("x"), A.file("o/._y", attributes), A.file("o/y")],
        ]
        for (order, entries) in orders.sorted(by: { $0.key < $1.key }) {
            let place = try folder("Attribute " + order, on: image)
            let zip = try archive("a.zip", in: place, entries, isMarked: true)
            XCTAssertEqual(readQuarantine(zip), testQuarantine)

            let bare = try OwnPartial.folder(
                in: ItemPath(place), partials: f.partials, retry: f.environment.ownStepRetry(OperationControl()), shown: zip)
            XCTAssertTrue(FileChecks.keepsAttributesInFiles(bare.fd))
            let open = try OpenArchive(zip)
            do {
                try ArchiveExtractor(control: OperationControl(), onBytes: { _ in }).extract(
                    ArchivePlan.make(open.directory(), free: nil), archive: open.fd, into: bare.fd, quarantine: testQuarantine)
                print("EXFAT (a) \(order): the bare extractor worked, \(names(bare.item.url))")
            } catch {
                print("EXFAT (a) \(order): the bare extractor threw \(error), \(names(bare.item.url))")
            }
            XCTAssertNil(bare.discard())

            let outcome = try job(f, unpack: [zip])
            print("EXFAT (a) \(order): job \(outcome.archiveRefusals) \(String(describing: outcome.failure)) \(names(place.appendingPathComponent("a")))")
            XCTAssertNil(outcome.failure)
            XCTAssertEqual(outcome.archiveRefusals, [])
            for item in ["a", "a/x", "a/o", "a/o/y"] {
                XCTAssertEqual(readQuarantine(place.appendingPathComponent(item)), testQuarantine, item)
            }
            XCTAssertEqual(text(place.appendingPathComponent("a/o/y")), "Inhalt")
        }

        // What is not attributes is refused, not left out.
        let place = try folder("Fremdes", on: image)
        let own = try archive("b.zip", in: place, [A.file("x"), A.file("._x", "eigener Text")], isMarked: true)
        XCTAssertEqual(try job(f, unpack: [own]).archiveRefusals.map(\.reason), [.attributeName("._x")])
        // Also without the mark: the system notes something about every new file, and that takes the name.
        let plain = try archive("c.zip", in: place, [A.file("x"), A.file("._x", "eigener Text")])
        XCTAssertEqual(try job(f, unpack: [plain]).archiveRefusals.map(\.reason), [.attributeName("._x")])
        // Alone it can only not carry the mark.
        for isMarked in [false, true] {
            let alone = try archive("d\(isMarked).zip", in: place, [A.file("z"), A.file("._x", "eigener Text")], isMarked: isMarked)
            let outcome = try job(f, unpack: [alone])
            print("EXFAT (a) lone ._x, marked \(isMarked): \(outcome.archiveRefusals) \(String(describing: outcome.failure))")
            XCTAssertNil(outcome.failure)
            XCTAssertEqual(outcome.archiveRefusals.map(\.reason), isMarked ? [.attributeName("._x")] : [])
            XCTAssertEqual(text(place.appendingPathComponent("d\(isMarked)/._x")), isMarked ? nil : "eigener Text")
        }
    }

    /// Question (d): ordinary archives of the system's own packers.
    private func checkDittoArchives(_ f: TransferFixture, _ image: OwnImage) throws {
        let source = try f.temp.folder("Quelle/Ordner")
        try Data("eins".utf8).write(to: source.appendingPathComponent("eins.txt"))
        try Data("zwei".utf8).write(to: source.appendingPathComponent("zwei.txt"))
        setxattr(source.appendingPathComponent("eins.txt").path, "org.example.note", "x", 1, 0, 0)
        setxattr(source.path, "org.example.note", "x", 1, 0, 0)
        let place = try folder("Ditto", on: image)
        for (name, options) in [("schlicht", []), ("wie Finder", ["--sequesterRsrc"])] {
            for isMarked in [false, true] {
                let zip = place.appendingPathComponent("\(name) \(isMarked).zip")
                let result = try runTool("/usr/bin/ditto", ["-c", "-k", "--keepParent"] + options + [source.path, zip.path])
                XCTAssertEqual(result.status, 0, result.output)
                if isMarked { setQuarantine(zip) }
                let entries = try OpenArchive(zip).directory().entries.map(\.path)
                let outcome = try job(f, unpack: [zip])
                print("EXFAT (d) \(name), marked \(isMarked): \(entries) -> \(outcome.placed.map(\.lastPathComponent)) \(outcome.archiveRefusals) \(String(describing: outcome.failure))")
                XCTAssertNil(outcome.failure)
                XCTAssertEqual(outcome.archiveRefusals, [])
                let placed = try XCTUnwrap(outcome.placed.first)
                let inner = placed.lastPathComponent.hasPrefix("Ordner") ? placed : placed.appendingPathComponent("Ordner")
                XCTAssertEqual(text(inner.appendingPathComponent("eins.txt")), "eins")
                XCTAssertEqual(text(inner.appendingPathComponent("zwei.txt")), "zwei")
                XCTAssertEqual(readQuarantine(inner.appendingPathComponent("eins.txt")), isMarked ? testQuarantine : nil)
            }
        }
    }

    /// Question (b): whether the volume strips a trailing dot, which would turn a harmless name into a resource fork.
    private func checkResourceForkName(_ image: OwnImage) throws {
        let place = try folder("Punkt", on: image)
        for name in ["x.", "..namedfork."] {
            let status = mkdir(place.appendingPathComponent(name).path, 0o700)
            print("EXFAT (b) mkdir \(name): \(status == 0 ? "ok" : String(cString: strerror(errno))), stored \(names(place))")
        }
        let file = place.appendingPathComponent("a")
        try Data("a".utf8).write(to: file)
        let fd = open(file.path + "/..namedfork./rsrc", O_WRONLY | O_CREAT | O_EXCL, 0o600)
        print("EXFAT (b) a/..namedfork./rsrc of a file: \(fd >= 0 ? "opened" : String(cString: strerror(errno)))")
        XCTAssertLessThan(fd, 0, "a name the plan lets through must not reach a resource fork")
        if fd >= 0 { close(fd) }
    }

    /// Question (c): a link's date.
    private func checkLinks(_ f: TransferFixture, _ image: OwnImage) throws {
        let place = try folder("Links", on: image)
        let link = place.appendingPathComponent("probe").path
        let made = symlink("ziel", link)
        print("EXFAT (c) symlink: \(made == 0 ? "ok" : String(cString: strerror(errno)))")
        var times = [timespec(tv_sec: 1_000_000_000, tv_nsec: 0), timespec(tv_sec: 1_000_000_000, tv_nsec: 0)]
        let dated = utimensat(AT_FDCWD, link, &times, AT_SYMLINK_NOFOLLOW)
        print("EXFAT (c) utimensat of a link: \(dated == 0 ? "ok" : String(cString: strerror(errno))), date \(FileChecks.info(link)?.st_mtimespec.tv_sec ?? -1)")
        for isMarked in [false, true] {
            let zip = try archive("l\(isMarked).zip", in: place, [A.file("ziel"), A.link("link", to: "ziel")], isMarked: isMarked)
            let outcome = try job(f, unpack: [zip])
            print("EXFAT (c) archive with a link, marked \(isMarked): \(outcome.placed.map(\.lastPathComponent)) \(outcome.archiveRefusals) \(String(describing: outcome.failure))")
            XCTAssertNil(outcome.failure)
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: place.appendingPathComponent("l\(isMarked)/link").path)
            XCTAssertEqual(target, "ziel")
        }
    }
}
