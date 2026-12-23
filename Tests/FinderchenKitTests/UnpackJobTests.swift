import Darwin
import XCTest

@testable import FinderchenKit

/// Unpacking: whole or not at all, beside the archive, under a name of its own, and nothing left of what failed.
final class UnpackJobTests: XCTestCase {
    private typealias A = HostileArchives

    private func damaged(_ name: String) -> ZipBuilder.Entry {
        var entry = A.file(name, "wird nicht stimmen")
        entry.crc ^= 1
        return entry
    }

    private func encrypted(_ name: String) -> ZipBuilder.Entry {
        var entry = A.file(name)
        entry.flags |= 1
        return entry
    }

    // MARK: - Where things go

    func testSeveralItemsGoIntoAFolderWithTheUsualRights() throws {
        let f = try TransferFixture()
        let archive = try f.archive("ort/Fotos.zip", [A.file("a.txt", "a"), A.file("b/c.txt", "c"), A.file("__MACOSX/._a.txt")])
        setQuarantine(archive)
        let before = try Data(contentsOf: archive)
        try f.temp.folder("üblich")

        let job = f.unpackJob(["ort/Fotos.zip"])
        let outcome = try f.finish(job)

        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.placed, [f.url("ort/Fotos")])
        XCTAssertEqual(f.storedNames("ort"), ["Fotos", "Fotos.zip"])
        XCTAssertEqual(f.storedNames("ort/Fotos"), ["a.txt", "b"])
        XCTAssertEqual(f.text("ort/Fotos/b/c.txt"), "c")
        XCTAssertEqual(try f.info("ort/Fotos").st_mode, try f.info("üblich").st_mode)
        for item in ["ort/Fotos", "ort/Fotos/a.txt", "ort/Fotos/b", "ort/Fotos/b/c.txt"] {
            XCTAssertEqual(readQuarantine(f.url(item)), testQuarantine, item)
        }
        XCTAssertEqual(try Data(contentsOf: archive), before)
        XCTAssertEqual(job.action, .unpack(1))
    }

    func testASingleItemGoesBesideTheArchive() throws {
        let f = try TransferFixture()
        setQuarantine(try f.archive("ort/Paket.zip", [A.folder("Ordner/"), A.file("Ordner/x.txt", "x")]))
        try f.archive("ort/Text.ZIP", [A.file("Brief.txt", "Hallo")])
        let outcome = try f.finish(f.unpackJob(["ort/Paket.zip", "ort/Text.ZIP"]))
        XCTAssertEqual(outcome.placed, [f.url("ort/Ordner"), f.url("ort/Brief.txt")])
        XCTAssertEqual(f.storedNames("ort"), ["Brief.txt", "Ordner", "Paket.zip", "Text.ZIP"])
        XCTAssertEqual(f.text("ort/Ordner/x.txt"), "x")
        XCTAssertEqual(f.text("ort/Brief.txt"), "Hallo")
        XCTAssertEqual(readQuarantine(f.url("ort/Ordner")), testQuarantine)
        XCTAssertNil(readQuarantine(f.url("ort/Brief.txt")), "its archive has no mark")
    }

    /// Only the first ones stay open while the job waits; the others are opened again and still recognised.
    func testMoreArchivesThanAreKeptOpen() throws {
        let f = try TransferFixture()
        let numbers = Array(1...35)
        for number in numbers { try f.archive("ort/\(number).zip", [A.file("Text \(number)", "\(number)")]) }
        let decider = ScriptedDecider()
        let job = f.unpackJob(numbers.map { "ort/\($0).zip" }, decider: decider)
        let outcome = try f.finish(job) {
            try f.archive("neu.zip", [A.file("anderes")])
            f.rename("neu.zip", "ort/35.zip")
        }
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.placed, numbers.dropLast().map { f.url("ort/Text \($0)") })
        XCTAssertEqual(f.text("ort/Text 34"), "34")
        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("ort/35.zip"), reason: .changed)])
    }

    func testTheNameOfTheFolder() throws {
        let cases = [
            ("Fotos.zip", "Fotos"), ("Fotos.ZIP", "Fotos"), ("v1.2.zip", "v1.2"), ("ohne", "ohne"), (".zip", ".zip"),
            ("..zip", "..zip"), ("...zip", "...zip"), ("..namedfork.zip", "..namedfork.zip"), ("Töne.zip", "Töne"),
        ]
        for (archive, folder) in cases { XCTAssertEqual(UnpackJob.folderName(for: archive), folder) }

        // The archive has the whole name itself, so the folder gets a number.
        let f = try TransferFixture()
        for (index, name) in [".zip", "..zip", "..namedfork.zip"].enumerated() {
            let archive = try f.archive("\(index)/\(name)", [A.file("a"), A.file("b")])
            let before = try Data(contentsOf: archive)
            let outcome = try f.finish(f.unpackJob(["\(index)/\(name)"]))
            XCTAssertNil(outcome.failure, name)
            let placed = try XCTUnwrap(outcome.placed.first, name)
            XCTAssertEqual(placed.deletingLastPathComponent().path, f.url("\(index)").path)
            XCTAssertEqual(Set(f.storedNames("\(index)")), [name, placed.lastPathComponent])
            XCTAssertEqual(f.storedNames("\(index)/\(placed.lastPathComponent)"), ["a", "b"])
            XCTAssertEqual(try Data(contentsOf: archive), before)
        }
    }

    /// Review Focus 2: before and in the last moment.
    func testATakenNameGetsTheNextNumber() throws {
        for (entries, name) in [([A.file("a"), A.file("b")], "Fotos"), ([A.file("Ordner/a")], "Ordner")] {
            let f = try TransferFixture()
            try f.archive("ort/Fotos.zip", entries)
            try f.write("fremd 1", "ort/\(name)/fremd.txt")
            let second = f.url("ort/\(name) 2")
            let chosen = Log<String>()
            let outcome = try f.finish(f.unpackJob(["ort/Fotos.zip"]) { hooks in
                hooks.beforeTakingName = { url in
                    chosen.append(url.lastPathComponent)
                    if chosen.items.count == 1 { try? Data("fremd 2".utf8).write(to: second) }
                }
            })
            XCTAssertEqual(chosen.items, ["\(name) 2", "\(name) 3"])
            XCTAssertEqual(outcome.placed, [f.url("ort/\(name) 3")])
            XCTAssertTrue(f.exists("ort/\(name) 3/a"))
            XCTAssertEqual(f.storedNames("ort/\(name)"), ["fremd.txt"])
            XCTAssertEqual(f.text("ort/\(name)/fremd.txt"), "fremd 1")
            XCTAssertEqual(f.text("ort/\(name) 2"), "fremd 2")
            XCTAssertEqual(f.partialLeftovers, [])
        }
    }

    // MARK: - Refused archives

    func testRefusedArchivesAreNamedAndTheOthersUnpacked() throws {
        let f = try TransferFixture()
        try f.archive("ort/geheim.zip", [encrypted("x")])
        try f.archive("ort/kaputt.zip", [A.file("gut"), damaged("schlecht")])
        try f.archive("ort/gut.zip", [A.file("Brief.txt", "Hallo")])
        let decider = ScriptedDecider()
        let job = f.unpackJob(["ort/geheim.zip", "ort/kaputt.zip", "ort/gut.zip"], decider: decider)
        let outcome = try f.finish(job)
        XCTAssertNil(outcome.failure)
        XCTAssertFalse(outcome.isCancelled)
        XCTAssertEqual(outcome.archiveRefusals, [
            ArchiveRefusal(archive: f.url("ort/geheim.zip"), reason: .encrypted),
            ArchiveRefusal(archive: f.url("ort/kaputt.zip"), reason: .damaged),
        ])
        XCTAssertEqual(outcome.placed, [f.url("ort/Brief.txt")])
        XCTAssertEqual(outcome.undo.count, 1)
        XCTAssertEqual(job.action, .unpack(1))
        XCTAssertEqual(decider.failures, [], "one report at the end, no questions")
        XCTAssertEqual(f.storedNames("ort"), ["Brief.txt", "geheim.zip", "gut.zip", "kaputt.zip"])
    }

    func testWhenAllAreRefusedNothingIsLeftToRun() throws {
        let f = try TransferFixture()
        try f.write("kein Archiv", "ort/a.zip")
        try f.archive("ort/b.zip", [A.file("../b")])
        let job = f.unpackJob(["ort/a.zip", "ort/b.zip"])
        XCTAssertThrowsError(try job.prepare()) { error in
            XCTAssertTrue(error is ArchiveJob.NothingLeft)
            let outcome = job.outcome(endedBy: error)
            XCTAssertEqual(outcome.archiveRefusals.map(\.reason), [.damaged, .unsafeName("../b")])
            XCTAssertNil(outcome.failure)
        }
        XCTAssertEqual(f.storedNames("ort"), ["a.zip", "b.zip"])
    }

    func testSpaceIsLookedAtAgainWhenTheJobRuns() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("x", "12345678")])
        let job = f.unpackJob(["ort/a.zip"])
        job.freeBytes = { _ in 1 << 30 }
        let outcome = try f.finish(job) { job.freeBytes = { _ in 10 } }
        XCTAssertEqual(outcome.archiveRefusals.map(\.reason), [.needsSpace(8 + ArchivePlan.bytesPerItem, free: 10)])
        XCTAssertEqual(f.storedNames("ort"), ["a.zip"])
    }

    func testALinkToAnArchiveIsAskedAbout() throws {
        let f = try TransferFixture()
        try f.archive("wo anders/a.zip", [A.file("x")])
        try f.temp.folder("ort")
        f.link("ort/a.zip", to: "../wo anders/a.zip")
        XCTAssertEqual(mkfifo(f.url("ort/p.zip").path, 0o600), 0)
        let decider = ScriptedDecider()
        let outcome = try f.finish(f.unpackJob(["ort/a.zip", "ort/p.zip"], decider: decider))
        XCTAssertEqual(decider.failures, ["ort/a.zip", "ort/p.zip"].map { FileFailure(url: f.url($0), reason: .unsupportedKind) })
        XCTAssertEqual(outcome.skipped, [f.url("ort/a.zip"), f.url("ort/p.zip")])
        XCTAssertEqual(f.storedNames("ort"), ["a.zip", "p.zip"])
    }

    // MARK: - What changed meanwhile

    func testAnArchiveChangedWhileTheJobWaitsWritesNothing() throws {
        for retries in [false, true] {
            let f = try TransferFixture()
            try f.archive("ort/a.zip", [A.file("alt.txt")])
            try f.archive("neu.zip", [A.file("neu.txt", "neu")])
            let made = HookCount()
            let decider = ScriptedDecider(onFailure: { _ in retries ? .retry : .skip })
            let job = f.unpackJob(["ort/a.zip"], decider: decider) { $0.afterItem = { made.next() } }
            let outcome = try f.finish(job) { f.rename("neu.zip", "ort/a.zip") }
            XCTAssertEqual(decider.failures, [FileFailure(url: f.url("ort/a.zip"), reason: .changed)])
            XCTAssertEqual(outcome.skipped, retries ? [] : [f.url("ort/a.zip")])
            XCTAssertEqual(f.storedNames("ort"), retries ? ["a.zip", "neu.txt"] : ["a.zip"])
            XCTAssertEqual(made.value, retries ? 1 : 0, "nothing was written before the question")
        }
    }

    /// Same file, same size, other bytes and date.
    func testAnArchiveWrittenToWhileItIsUnpackedLeavesNothing() throws {
        let f = try TransferFixture()
        let archive = try f.archive("ort/a.zip", [A.file("a", "a"), A.file("b", "b")])
        let decider = ScriptedDecider()
        let calls = HookCount()
        let outcome = try f.finish(f.unpackJob(["ort/a.zip"], decider: decider) { hooks in
            hooks.afterItem = {
                guard calls.next() == 1 else { return }
                var times = [timespec(tv_sec: 1_234_567, tv_nsec: 0), timespec(tv_sec: 1_234_567, tv_nsec: 0)]
                XCTAssertEqual(utimensat(AT_FDCWD, archive.path, &times, 0), 0)
            }
        })
        XCTAssertEqual(decider.failures, [FileFailure(url: archive, reason: .changed)])
        XCTAssertEqual(outcome.placed, [])
        XCTAssertEqual(outcome.skipped, [archive])
        XCTAssertEqual(f.storedNames("ort"), ["a.zip"])
        XCTAssertEqual(f.progress.last?.bytes, 0, "what was thrown away does not count")
    }

    func testAReplacedTargetFolderGetsNothing() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("x"), A.file("y")])
        let waiting = try f.finish(f.unpackJob(["ort/a.zip"])) {
            f.rename("ort", "alt")
            try f.temp.folder("ort")
        }
        XCTAssertEqual(waiting.failure, FileFailure(url: f.folder(of: "ort/a.zip"), reason: .targetChanged))
        XCTAssertEqual(f.storedNames("ort"), [])
        XCTAssertEqual(f.storedNames("alt"), ["a.zip"])

        // In the last moment: what is half-made goes from where the folder is now.
        try FileManager.default.removeItem(at: f.url("ort"))
        f.rename("alt", "ort")
        let (place, moved) = (f.url("ort").path, f.url("verschoben").path)
        let running = try f.finish(f.unpackJob(["ort/a.zip"]) { hooks in
            hooks.beforeTakingName = { _ in
                XCTAssertEqual(Darwin.rename(place, moved), 0)
                XCTAssertEqual(mkdir(place, 0o700), 0)
            }
        })
        XCTAssertEqual(running.failure, FileFailure(url: f.folder(of: "ort/a.zip"), reason: .targetChanged))
        XCTAssertEqual(f.storedNames("ort"), [])
        XCTAssertEqual(f.storedNames("verschoben"), ["a.zip"])
        XCTAssertEqual(running.leftovers, [])
    }

    // MARK: - Cancel, failures, clean-up

    /// The first archive stays, as the finished items of a transfer do; the second leaves nothing, although its
    /// folders and files are read-only by then.
    func testCancelKeepsWhatIsDoneAndLeavesNothingElse() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("fertig.txt", "fertig")])
        try f.archive("ort/b.zip", [
            A.folder("nur lesen/", mode: 0o040555), A.file("nur lesen/x", mode: 0o100444),
            A.folder("offen/"), A.file("offen/y"),
        ])
        let archives = ["ort/a.zip", "ort/b.zip"].map { try? Data(contentsOf: f.url($0)) }
        let control = f.control
        let root = f.url("ort").path
        let calls = HookCount()
        let job = f.unpackJob(["ort/a.zip", "ort/b.zip"]) { hooks in
            hooks.afterItem = {
                guard calls.next() == 5 else { return }  // all of b, before it gets its name
                for name in OwnTree.names(in: root) ?? [] where name.hasPrefix(".finderchen-") {
                    for folder in ["nur lesen", "offen"] { XCTAssertEqual(chmod("\(root)/\(name)/\(folder)", 0o500), 0) }
                }
                control.cancel()
            }
        }
        let outcome = try f.finish(job)
        XCTAssertEqual(calls.value, 5)
        XCTAssertTrue(outcome.isCancelled)
        XCTAssertEqual(outcome.placed, [f.url("ort/fertig.txt")])
        XCTAssertEqual(outcome.undo.count, 1)
        XCTAssertEqual(job.action, .unpack(1), "the history says what was really placed")
        XCTAssertEqual(outcome.leftovers, [])
        XCTAssertEqual(f.storedNames("ort"), ["a.zip", "b.zip", "fertig.txt"])
        XCTAssertEqual(["ort/a.zip", "ort/b.zip"].map { try? Data(contentsOf: f.url($0)) }, archives)
    }

    /// Another program puts its own folder in the place of one of ours.
    func testAFailureInTheMiddleRemovesWhatIsOurs() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("o/x"), A.file("p/z"), A.file("o/y")])
        let (root, taken) = (f.url("ort").path, f.url("weggenommen").path)
        let calls = HookCount()
        let outcome = try f.finish(f.unpackJob(["ort/a.zip"]) { hooks in
            hooks.afterItem = {
                guard calls.next() == 2 else { return }
                for name in OwnTree.names(in: root) ?? [] where name.hasPrefix(".finderchen-") {
                    XCTAssertEqual(Darwin.rename("\(root)/\(name)/o", taken), 0)
                    XCTAssertEqual(mkdir("\(root)/\(name)/o", 0o700), 0)
                }
            }
        })
        XCTAssertEqual(outcome.failure, FileFailure(url: f.url("ort/a.zip"), reason: .other(0)))
        XCTAssertEqual(outcome.placed, [])
        XCTAssertEqual(outcome.leftovers, [])
        XCTAssertEqual(f.storedNames("ort"), ["a.zip"])
        XCTAssertTrue(f.exists("weggenommen"), "what was taken out of our folder is no longer ours to delete")
    }

    func testWhatCannotBeRemovedIsNamed() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("x"), A.file("y")])
        let (folder, control) = (f.url("ort").path, f.control)
        let outcome = try f.finish(f.unpackJob(["ort/a.zip"]) { hooks in
            hooks.afterItem = {
                chmod(folder, 0o500)
                control.cancel()
            }
        })
        XCTAssertTrue(outcome.isCancelled)
        XCTAssertEqual(f.partialLeftovers.count, 1)
        XCTAssertEqual(outcome.leftovers.map { "/ort/" + $0.lastPathComponent }, f.partialLeftovers)
    }

    func testANameTooLongForTheVolumeIsRefusedByThatName() throws {
        let f = try TransferFixture()
        let long = String(repeating: "n", count: 300)
        try f.archive("ort/a.zip", [A.file("o/kurz"), A.file("o/" + long)])
        let outcome = try f.finish(f.unpackJob(["ort/a.zip"]))
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.archiveRefusals.map(\.reason), [.nameTooLong("o/" + long)])
        XCTAssertEqual(f.storedNames("ort"), ["a.zip"])
    }

    /// A name the volume does not take is the fault of that archive: the next one is unpacked (decision 25).
    func testAnUnusableNameRefusesOnlyItsArchive() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("o/x"), A.file("o/y")])
        try f.archive("ort/b.zip", [A.file("Brief.txt", "Hallo")])
        let root = f.url("ort").path
        let calls = HookCount()
        let outcome = try f.finish(f.unpackJob(["ort/a.zip", "ort/b.zip"]) { hooks in
            hooks.afterItem = {
                guard calls.next() == 2 else { return }  // o, o/x
                for name in OwnTree.names(in: root) ?? [] where name.hasPrefix(".finderchen-") {
                    XCTAssertEqual(mkdir("\(root)/\(name)/o/y", 0o700), 0)  // as if the volume took two names for one
                }
            }
        })
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.archiveRefusals, [ArchiveRefusal(archive: f.url("ort/a.zip"), reason: .nameNotStorable("o/y"))])
        XCTAssertEqual(outcome.placed, [f.url("ort/Brief.txt")])
        XCTAssertEqual(f.storedNames("ort"), ["Brief.txt", "a.zip", "b.zip"])
    }

    /// A link that the volume cannot make (`ENOTSUP` from `symlinkat`) is the fault of that archive: the next one is
    /// unpacked (decision 25). The call is replaced here: no volume at hand refuses links.
    func testALinkTheVolumeCannotMakeRefusesOnlyItsArchive() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("o/x"), A.link("o/l", to: "x")])
        try f.archive("ort/b.zip", [A.file("Brief.txt", "Hallo")])
        let outcome = try f.finish(f.unpackJob(["ort/a.zip", "ort/b.zip"]) { hooks in
            hooks.makeLink = { _, _, _ in
                errno = ENOTSUP
                return -1
            }
        })
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.archiveRefusals, [ArchiveRefusal(archive: f.url("ort/a.zip"), reason: .linkNotStorable("o/l"))])
        XCTAssertEqual(outcome.placed, [f.url("ort/Brief.txt")])
        XCTAssertEqual(outcome.notUnpacked, [])
        XCTAssertEqual(f.storedNames("ort"), ["Brief.txt", "a.zip", "b.zip"])
        XCTAssertEqual(f.partialLeftovers, [])
    }

    /// Only that code of that call: any other error of it ends the job as before.
    func testAnotherErrorOfTheLinkCallStillEndsTheJob() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.link("l", to: "x")])
        try f.archive("ort/b.zip", [A.file("Brief.txt", "Hallo")])
        let outcome = try f.finish(f.unpackJob(["ort/a.zip", "ort/b.zip"]) { hooks in
            hooks.makeLink = { _, _, _ in
                errno = EIO
                return -1
            }
        })
        XCTAssertEqual(outcome.archiveRefusals, [])
        XCTAssertEqual(outcome.failure?.reason, .other(EIO))
        XCTAssertEqual(outcome.notUnpacked, [f.url("ort/a.zip"), f.url("ort/b.zip")])
        XCTAssertEqual(f.storedNames("ort"), ["a.zip", "b.zip"])
    }

    /// Its own name has 255 bytes: with a number it does not fit any more.
    func testATakenNameThatFitsNoNumberRefusesOnlyItsArchive() throws {
        let f = try TransferFixture()
        let long = String(repeating: "n", count: 255)
        try f.archive("ort/a.zip", [A.file(long, "neu")])
        try f.archive("ort/b.zip", [A.file("Brief.txt")])
        try f.write("fremd", "ort/" + long)
        let outcome = try f.finish(f.unpackJob(["ort/a.zip", "ort/b.zip"]))
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.archiveRefusals.map(\.reason), [.nameTooLong(long + " 2")])
        XCTAssertEqual(outcome.placed, [f.url("ort/Brief.txt")])
        XCTAssertEqual(f.text("ort/" + long), "fremd")
        XCTAssertEqual(f.partialLeftovers, [])
    }

    /// Every archive is in exactly one place of the outcome, however the job ends.
    func testTheOutcomeNamesWhatWasNotUnpacked() throws {
        for ending in ["cancel", "failure", "prepare"] {
            let f = try TransferFixture()
            try f.archive("ort/kaputt.zip", [damaged("x")])
            try f.archive("ort/gut.zip", [A.file("Brief.txt")])
            try f.archive("ort/mitte.zip", [A.file("m"), A.file("n")])
            try f.archive("letzter/rest.zip", [A.file("r")])
            let names = ["ort/kaputt.zip", "ort/gut.zip", "ort/mitte.zip", "letzter/rest.zip"]
            let (root, control, calls) = (f.url("ort").path, f.control, HookCount())
            if ending == "prepare" { chmod(f.url("letzter").path, 0o500) }
            let outcome = try f.finish(f.unpackJob(names) { hooks in
                hooks.afterItem = {
                    guard calls.next() == 3 else { return }  // the damaged one too, then Brief.txt, then m
                    if ending == "cancel" { return control.cancel() }
                    for name in OwnTree.names(in: root) ?? [] where name.hasPrefix(".finderchen-") {
                        XCTAssertEqual(Darwin.rename("\(root)/\(name)", root + "/weg"), 0)
                    }
                }
            })
            XCTAssertEqual(outcome.isCancelled, ending == "cancel", ending)
            XCTAssertEqual(outcome.failure == nil, ending == "cancel", ending)
            let isEarly = ending == "prepare"
            XCTAssertEqual(outcome.placed, isEarly ? [] : [f.url("ort/Brief.txt")], ending)
            XCTAssertEqual(outcome.archiveRefusals.map(\.archive), isEarly ? [] : [f.url("ort/kaputt.zip")], ending)
            XCTAssertEqual(outcome.notUnpacked, (isEarly ? names : Array(names.suffix(2))).map(f.url), ending)
        }
    }

    // MARK: - Companions of the final name

    /// The kernel puts our "._Fotos" over one that lies there, or removes it, when "Fotos" gets its name on a volume that
    /// keeps attributes in files: one that is no attributes makes the name taken, also in the last moment.
    func testTheUsersOwnCompanionMakesANameTaken() throws {
        let attributes = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])
        let cases: [(content: Data, mode: mode_t, isInFiles: Bool, isLate: Bool, name: String)] = [
            (Data("meine Notiz".utf8), 0o600, true, false, "Fotos 2"), (Data("meine Notiz".utf8), 0o600, true, true, "Fotos 2"),
            (attributes, 0, true, false, "Fotos 2"), (attributes, 0o600, true, false, "Fotos"),
            (Data("meine Notiz".utf8), 0o600, false, false, "Fotos"),
        ]
        for (index, test) in cases.enumerated() {
            let f = try TransferFixture()
            try f.archive("ort/Fotos.zip", [A.file("x"), A.file("y")])
            let companion = f.url("ort/._Fotos")
            let write: @Sendable () -> Void = {
                FileManager.default.createFile(
                    atPath: companion.path, contents: test.content, attributes: [.posixPermissions: Int(test.mode)])
            }
            if !test.isLate { write() }
            let calls = HookCount()
            let job = f.unpackJob(["ort/Fotos.zip"]) { $0.beforeTakingName = { _ in if test.isLate, calls.next() == 1 { write() } } }
            job.keepsAttributesInFiles = { _ in test.isInFiles }
            let outcome = try f.finish(job)
            XCTAssertEqual(outcome.placed, [f.url("ort/" + test.name)], "case \(index)")
            chmod(companion.path, 0o600)
            XCTAssertEqual(try Data(contentsOf: companion), test.content, "case \(index)")
        }
    }

    /// A folder or file of ours that was made but could neither be opened nor removed.
    func testWhatWasMadeAndCannotBeOpenedIsNamed() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("x"), A.file("y")])
        try f.write("a", "ort/a.txt")
        let folder = f.url("ort").path
        let lock = {
            for rule in ["everyone deny read,file_inherit,directory_inherit,only_inherit", "everyone deny delete_child"] {
                XCTAssertEqual(try runTool("/bin/chmod", ["+a", rule, folder]).status, 0)
            }
        }
        for job in [f.unpackJob(["ort/a.zip"]), f.packJob(["ort/a.txt"])] {
            let outcome = try f.finish(job, between: lock)
            // Each by name: since macOS 27.3.1 `chmod -R` gives up at a folder it may not read.
            let inside = try FileManager.default.contentsOfDirectory(atPath: folder).map { folder + "/" + $0 }
            XCTAssertEqual(try runTool("/bin/chmod", ["-N", folder] + inside).status, 0)
            XCTAssertEqual(outcome.failure?.reason, .noPermission)
            XCTAssertEqual(outcome.leftovers.map { "/ort/" + $0.lastPathComponent }, f.partialLeftovers)
            XCTAssertEqual(f.partialLeftovers.count, 1)
            for left in f.partialLeftovers { try FileManager.default.removeItem(at: f.url(left)) }
        }
    }

    /// A folder just made that cannot be opened is empty: it goes with `rmdir`, and is not named as a leftover when that
    /// works. Only the read right is denied here, so a removal that has to look into the folder first would fail.
    func testAFolderJustMadeAndNotUsableIsRemovedAtOnce() throws {
        let f = try TransferFixture()
        try f.archive("ort/a.zip", [A.file("x"), A.file("y")])
        let folder = f.url("ort").path
        let outcome = try f.finish(f.unpackJob(["ort/a.zip"])) {
            XCTAssertEqual(
                try runTool("/bin/chmod", ["+a", "everyone deny read,file_inherit,directory_inherit,only_inherit", folder]).status, 0)
        }
        XCTAssertEqual(try runTool("/bin/chmod", ["-R", "-N", folder]).status, 0)
        XCTAssertEqual(outcome.failure?.reason, .noPermission)
        XCTAssertEqual(outcome.leftovers, [])
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testProgressReachesTheTotals() throws {
        let f = try TransferFixture()
        try f.archive("a.zip", [A.file("x", "12345"), A.file("y", "678")])
        try f.archive("b.zip", [A.file("leer 1", ""), A.file("leer 2", "")])
        try f.finish(f.unpackJob(["a.zip", "b.zip"]))
        XCTAssertEqual(f.progress.first, TransferProgress(items: 0, totalItems: 2, bytes: 0, totalBytes: 8))
        XCTAssertEqual(f.progress.last, TransferProgress(items: 2, totalItems: 2, bytes: 8, totalBytes: 8))

        let empty = try TransferFixture()
        try empty.archive("b.zip", [A.file("leer 1", ""), A.file("leer 2", "")])
        try empty.finish(empty.unpackJob(["b.zip"]))
        XCTAssertEqual(empty.progress.last, TransferProgress(items: 1, totalItems: 1, bytes: 0, totalBytes: 0))
    }

    // MARK: - Attributes beside their file

    /// What is left out on a volume that keeps attributes in "._" files, and what is refused there.
    func testOnlyAttributesWithTheirFileAreLeftOut() throws {
        let f = try TransferFixture()
        func plan(_ entries: [ZipBuilder.Entry]) throws -> ArchivePlan {
            try ArchivePlan.make(OpenArchive(try f.archive("a.zip", entries)).directory(), free: nil)
        }
        let whole = try plan([A.file("x", "123"), A.file("._X", "45"), A.file("o/._y", "6"), A.file("o/y", "7")])
        let left = try whole.withoutAttributeFiles(isMarked: false) { _ in true }
        XCTAssertEqual(left.items.map { $0.components.joined(separator: "/") }, ["x", "o", "o/y"])
        XCTAssertEqual(left.totalBytes, 4)
        XCTAssertEqual(left.topLevel, whole.topLevel)
        XCTAssertThrowsError(try whole.withoutAttributeFiles(isMarked: false) { _ in false }) {
            XCTAssertEqual($0 as? ArchiveRefusal.Reason, .attributeName("._X"))
        }
        // A folder is no attributes, and `y` takes its name with or without the mark.
        for isMarked in [false, true] {
            XCTAssertThrowsError(
                try plan([A.file("y"), A.folder("._y/")]).withoutAttributeFiles(isMarked: isMarked) { _ in true })
        }
        for alone in [[A.file("o/._y")], [A.file("y"), A.file("o/._y")]] {
            XCTAssertThrowsError(try plan(alone).withoutAttributeFiles(isMarked: true) { _ in true })
            XCTAssertEqual(
                try plan(alone).withoutAttributeFiles(isMarked: false) { _ in true }.items.count, try plan(alone).items.count)
        }
        XCTAssertEqual(try plan([A.file("a"), A.file("_b")]).withoutAttributeFiles(isMarked: true) { _ in false }.items.count, 2)
    }

    func testTheStartOfAnEntry() throws {
        let f = try TransferFixture()
        let large = [UInt8](repeating: 7, count: 3 << 20)
        try f.archive("a.zip", [.stored("a", [1, 2, 3, 4, 5]), .stored("kurz", [1]), .deflated("groß", large)])
        let archive = try OpenArchive(f.url("a.zip"))
        let starts = try archive.directory().entries.map {
            try ZipData.start(of: $0, count: 4, from: archive.fd, control: OperationControl())
        }
        XCTAssertEqual(starts, [[1, 2, 3, 4], [1], [7, 7, 7, 7]])
    }

    /// Like the kernel: native only when the volume says that it can and that it does; anything else gets "._" files.
    func testWhichVolumesKeepAttributesInFiles() {
        func volume(valid: Bool, set: Bool) -> vol_capabilities_attr_t {
            var volume = vol_capabilities_attr_t()
            let bit = UInt32(VOL_CAP_INT_EXTENDED_ATTR)
            volume.valid.1 = valid ? bit : ~bit
            volume.capabilities.1 = set ? bit : ~bit
            return volume
        }
        XCTAssertFalse(FileChecks.keepsAttributesInFiles(volume(valid: true, set: true)))
        XCTAssertTrue(FileChecks.keepsAttributesInFiles(volume(valid: true, set: false)))
        XCTAssertTrue(FileChecks.keepsAttributesInFiles(volume(valid: false, set: false)), "silence means in files")
        XCTAssertTrue(FileChecks.keepsAttributesInFiles(volume(valid: false, set: true)))
        XCTAssertTrue(FileChecks.keepsAttributesInFiles(nil))
    }

    /// The probe for the usual rights must not end up in what the user gets.
    func testTheUsualRightsAreNotToldWhenTheProbeStays() throws {
        let f = try TransferFixture()
        let folder = try f.temp.folder("ort")
        let result = try runTool("/bin/chmod", ["+a", "everyone deny delete_child", folder.path])
        XCTAssertEqual(result.status, 0)
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        XCTAssertThrowsError(try FileChecks.usualFolderMode(in: fd))
        XCTAssertEqual(f.storedNames("ort").count, 1, "the probe could indeed not be removed")
        XCTAssertEqual(try runTool("/bin/chmod", ["-N", folder.path]).status, 0)
    }
}

/// Unpacking as a job of the center.
@MainActor
final class CenterUnpackTests: XCTestCase {
    private typealias A = HostileArchives

    private func unpack(_ f: CenterFixture, _ archives: [String], decider: TransferDecider = ScriptedDecider()) -> Task<OperationOutcome, Never> {
        Task { await f.center.unpack(archives.map(f.url), decider: decider) }
    }

    func testOneUndoForAllArchivesOfAJob() async throws {
        let f = try CenterFixture()
        try f.files.archive("ort/a.zip", [A.file("x"), A.file("y")])
        try f.files.archive("dort/b.zip", [A.file("Brief.txt")])
        let outcome = await within("unpacked") { await self.unpack(f, ["ort/a.zip", "dort/b.zip"]).value }
        XCTAssertEqual(outcome?.placed, [f.url("ort/a"), f.url("dort/Brief.txt")])
        XCTAssertEqual(Set(f.folderReports.last?.map(\.path) ?? []), [f.url("ort").path, f.url("dort").path])
        XCTAssertEqual(f.center.undoAction, .unpack(2))
        let undone = await within("undone") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(undone??.failure)
        XCTAssertEqual(f.files.storedNames("ort"), ["a.zip"])
        XCTAssertEqual(f.files.storedNames("dort"), ["b.zip"])
        XCTAssertEqual(f.files.storedNames("Trash"), ["Brief.txt", "a"])
        XCTAssertNil(f.center.undoAction)
    }

    func testUndoRefusesAfterAnEdit() async throws {
        let f = try CenterFixture()
        try f.files.archive("ort/a.zip", [A.file("o/x", "alt"), A.file("o/y")])
        _ = await within("unpacked") { await self.unpack(f, ["ort/a.zip"]).value }
        try f.files.write("meine Änderung", "ort/o/x")
        let before = treeSnapshot(f.url("ort"))
        let undone = await within("undo refused") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertEqual(undone??.failure, FileFailure(url: f.url("ort/o"), reason: .changed))
        XCTAssertEqual(treeSnapshot(f.url("ort")), before)
        XCTAssertEqual(f.files.storedNames("Trash"), [])
    }

    func testThePlacesAreBusyUntilTheEnd() async throws {
        let f = try CenterFixture()
        try f.files.archive("ort/a.zip", [A.file("x")])
        try f.files.archive("dort/b.zip", [A.file("y")])
        let hold = Hold(expectation(description: "unpacking runs"))
        f.center.hooks.beforeRun = { _ in hold.wait() }
        let unpacking = unpack(f, ["ort/a.zip", "dort/b.zip"])
        await fulfillment(of: [hold.reached], timeout: 30)
        XCTAssertEqual(f.job(1)?.action, .unpack(2))
        XCTAssertEqual(
            f.job(1)?.places,
            [f.url("ort/a.zip"), f.url("dort/b.zip"), f.files.folder(of: "ort/a.zip"), f.files.folder(of: "dort/b.zip")])
        for place in ["ort", "dort", "ort/a.zip"] { XCTAssertTrue(f.center.isBusy(on: f.url(place)), place) }
        hold.release()
        _ = await within("unpacked") { await unpacking.value }
        XCTAssertFalse(f.center.isBusy(on: f.url("ort")))
    }

    func testCancelBeforeTheStartNamesAllArchives() async throws {
        let f = try CenterFixture()
        try f.files.archive("ort/a.zip", [A.file("x")])
        try f.files.archive("dort/b.zip", [A.file("y")])
        let hold = Hold(expectation(description: "about to prepare"))
        f.center.hooks.beforePrepare = { _ in hold.wait() }
        let unpacking = unpack(f, ["ort/a.zip", "dort/b.zip"])
        await fulfillment(of: [hold.reached], timeout: 30)
        f.center.cancel(1)
        let outcome = await within("cancelled") { await unpacking.value }
        hold.release()
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertEqual(outcome?.notUnpacked, [f.url("ort/a.zip"), f.url("dort/b.zip")])
    }

    func testWhenAllAreRefusedTheJobEndsWithoutAnEntry() async throws {
        let f = try CenterFixture()
        try f.files.write("kein Archiv", "a.zip")
        f.center.hooks.beforeRun = { _ in XCTFail("nothing is left to run") }
        let outcome = await within("refused") { await self.unpack(f, ["a.zip"]).value }
        XCTAssertEqual(outcome?.archiveRefusals, [ArchiveRefusal(archive: f.url("a.zip"), reason: .damaged)])
        XCTAssertNil(f.center.undoAction)
        XCTAssertTrue(f.center.jobs.isEmpty)
    }

    /// A crash in the middle: the provisional folder goes when its folder is opened after the next start.
    func testTheProvisionalFolderOfADeadProcessGoes() async throws {
        let f = try CenterFixture()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        try f.files.temp.folder("ort")
        let crashed = PartialNames(installation: "0badc0de", processID: process.processIdentifier)
        let retry = f.files.environment.ownStepRetry(OperationControl())
        let target = ItemPath(f.url("ort"))
        let folder = try OwnPartial.folder(in: target, partials: crashed, retry: retry, shown: f.url("ort/a.zip"),
            left: { XCTFail("left: \($0)") })
        try Data("halb".utf8).write(to: folder.item.child("halb.txt").url)
        chmod(folder.item.path, 0o500)
        let (file, output) = try OwnPartial.file(in: target, partials: crashed, retry: retry, shown: f.url("ort/a.zip"),
            left: { XCTFail("left: \($0)") })
        close(output)
        XCTAssertEqual(Set(f.files.storedNames("ort")), [folder.name, file.name])

        let done = expectation(description: "cleaned")
        f.center.hooks.afterCleaning = { _ in done.fulfill() }
        f.center.cleanLeftovers(in: f.url("ort"))
        await fulfillment(of: [done], timeout: 30)
        XCTAssertEqual(f.files.storedNames("ort"), [])
    }
}
