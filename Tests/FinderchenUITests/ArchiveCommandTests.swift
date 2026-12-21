import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Packing and unpacking in the window: the two commands in the real menu, what a click does from start to result,
/// the texts of every end, and the guards (no sound, one report for several archives). Real folders and archives in a
/// throwaway folder, the fake Trash, a recording opener and a recording presenter: nothing reaches the screen.
@MainActor
final class ArchiveCommandTests: XCTestCase {
    // MARK: - Setup

    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let folder: URL
        let opened: OpenerLog
        let beeps: Beeps

        func url(_ path: String) -> URL { folder.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
        func names(_ path: String = "") -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url(path).path)) ?? []).sorted()
        }
        var trashed: [String] {
            let trash = scratch.url.appendingPathComponent("trash")
            return ((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []).sorted()
        }
        var dialogs: RecordingPresenter { services.recorded }
        var message: String? { window.list.statusBar.messageText }
        var selected: Set<String> { Set(window.list.selectedItems.map(\.key)) }
        func select(_ keys: Set<String>) {
            window.list.showSelection(keys)
            XCTAssertEqual(selected, keys)
        }
        func idle() { waitUntil { self.services.isSettled } }
        func entries(_ archive: String) throws -> [String] {
            let fd = open(url(archive).path, O_RDONLY)
            defer { close(fd) }
            var info = stat()
            XCTAssertEqual(fstat(fd, &info), 0)
            return try ZipDirectory.read(fd: fd, size: UInt64(info.st_size)).entries.map(\.path)
        }
    }

    final class Beeps {
        var count = 0
    }

    /// `files` are created in "a" with three bytes each, `archives` as given.
    private func setup(
        files: [String] = [], archives: [String: [TestZip.Entry]] = [:], folders: [String] = []
    ) throws -> Setup {
        _ = ExpectedEffects(self, expecting: [])
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        for name in files { try scratch.file("a/" + name, size: 3) }
        for name in folders { try scratch.folder("a/" + name) }
        for (name, entries) in archives {
            try TestZip.bytes(entries).write(to: folder.appendingPathComponent(name))
        }
        let opened = OpenerLog()
        let services = try testServices(scratch, opened: opened)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        let beeps = Beeps()
        window.beep = { beeps.count += 1 }
        window.waitForRows(of: folder)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return Setup(scratch: scratch, services: services, manager: manager, window: window, folder: folder, opened: opened, beeps: beeps)
    }

    private func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenu.flattened(MainMenu.build()).first { $0.action == action } ?? NSMenuItem()
    }

    private var packItem: NSMenuItem { menuItem(#selector(BrowserActions.packSelection(_:))) }
    private var unpackItem: NSMenuItem { menuItem(#selector(BrowserActions.unpackSelection(_:))) }
    private var undoItem: NSMenuItem { menuItem(#selector(BrowserActions.undoOperation(_:))) }

    /// What the window answers to the item before the menu opens, as AppKit asks it.
    private func isOn(_ item: NSMenuItem, in s: Setup) -> Bool { s.window.validateMenuItem(item) }

    /// Sends the item's action to the window after it validated the item; false when it was off.
    @discardableResult
    private func perform(_ item: NSMenuItem, in s: Setup) -> Bool {
        guard let action = item.action, s.window.validateMenuItem(item) else { return false }
        return NSApp.sendAction(action, to: s.window, from: item)
    }

    // MARK: - Texts of the ends

    private func url(_ path: String) -> URL { URL(fileURLWithPath: "/ort/" + path) }

    private func refusal(_ name: String, _ reason: ArchiveRefusal.Reason) -> ArchiveRefusal {
        ArchiveRefusal(archive: url(name), reason: reason)
    }

    private func stamp() -> TreeStamp { TreeStamp(rootInode: 1, digest: Data()) }

    private func unpackEnd(
        _ names: [String], placed: [String] = [], undoable: Bool = true, refused: [ArchiveRefusal] = [],
        notUnpacked: [String] = [], skipped: [String] = [], leftovers: [String] = [], failure: FileFailure? = nil,
        cancelled: Bool = false
    ) -> JobEnd {
        var outcome = OperationOutcome()
        outcome.placed = placed.map(url)
        if undoable { outcome.undo = placed.map { .trashCreated(url($0), stamp: stamp()) } }
        outcome.archiveRefusals = refused
        outcome.notUnpacked = notUnpacked.map(url)
        outcome.skipped = skipped.map(url)
        outcome.leftovers = leftovers.map(url)
        outcome.failure = failure
        outcome.isCancelled = cancelled
        return JobEnd(.unpack, requested: names.map(url), outcome: outcome)
    }

    private func packEnd(
        _ names: [String], archive: String? = nil, undoable: Bool = true, skipped: [String] = [], leftovers: [String] = [],
        failure: FileFailure? = nil, cancelled: Bool = false
    ) -> JobEnd {
        var outcome = OperationOutcome()
        if let archive {
            outcome.placed = [url(archive)]
            if undoable { outcome.undo = [.trashCreated(url(archive), stamp: stamp())] }
        }
        outcome.skipped = skipped.map(url)
        outcome.leftovers = leftovers.map(url)
        outcome.failure = failure
        outcome.isCancelled = cancelled
        return JobEnd(.pack, requested: names.map(url), outcome: outcome)
    }

    func testEveryReasonOfARefusedArchiveHasItsOwnTrueSentence() {
        let cases: [(ArchiveRefusal.Reason, String)] = [
            (.damaged, "Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv."),
            (.empty, "Es enthält nichts."),
            (.encrypted, "Es ist verschlüsselt."),
            (.unsupportedMethod, "Es ist mit einem Verfahren gepackt, das finderchen nicht kann."),
            (.unsafeName("../x"), "Der Eintrag „../x“ führt aus dem Zielordner hinaus oder zu versteckten Zusatzdaten einer Datei."),
            (.throughLink("l/x"), "Der Eintrag „l/x“ läge hinter einem Link des Archivs. Dorthin schreibt finderchen nicht."),
            (.fileAndFolder("x"), "„x“ ist darin zugleich eine Datei und ein Ordner."),
            (.needsSpace(4_500_000_000, free: 1_200_000_000), "Zum Entpacken braucht es etwa 4,5 GB, auf dem Laufwerk sind 1,2 GB frei."),
            (.tooManyEntries, "Es hat mehr Einträge, Ordner oder längere Pfade, als finderchen entpackt."),
            (
                .attributeName("._x"),
                "Der Eintrag „._x“ lässt sich auf diesem Laufwerk nicht ablegen: Namen, die mit „._“ beginnen, sind dort für Zusatzdaten von Dateien reserviert."
            ),
            (.nameTooLong("o/lang"), "„o/lang“ ist hier als Name oder Pfad zu lang."),
            (
                .nameNotStorable("o/y"),
                "Das Laufwerk nimmt den Namen „o/y“ nicht an: Es erlaubt ihn nicht oder hält ihn für den eines anderen Eintrags."
            ),
            (.linkNotStorable("o/l"), "Der Eintrag „o/l“ ist ein Link, und dieses Laufwerk kann keine Links anlegen."),
        ]
        for (reason, sentence) in cases {
            // Cancelled: an encrypted archive is not handed to the default program then, so it gets its reason like any.
            let end = unpackEnd(["a.zip"], refused: [refusal("a.zip", reason)], notUnpacked: [], cancelled: true)
            XCTAssertEqual(end.sheet?.title, "„a.zip“ wurde nicht entpackt.", "\(reason)")
            XCTAssertEqual(end.sheet?.detail, sentence, "\(reason)")
            XCTAssertEqual(end.sheet?.buttons.map(\.title), ["OK"], "\(reason)")
            XCTAssertTrue(end.stays, "\(reason)")
        }
    }

    func testTwoSpellingsOfOneNameSayWhyTheyAreOneAlsoWhenBothLookAlike() {
        let explanation =
            "wären auf der Platte derselbe Name: Sie unterscheiden sich nur in Groß- und Kleinschreibung oder darin, wie Umlaute und Akzente geschrieben sind."
        let cases: [(String, String, String)] = [
            ("A.txt", "a.txt", "Die Einträge „A.txt“ und „a.txt“ " + explanation),
            // Composed and decomposed "ä": the same on the screen, different in the archive.
            ("\u{00E4}.txt", "a\u{0308}.txt", "Die Einträge „\u{00E4}.txt“ und „a\u{0308}.txt“ " + explanation),
            ("a.txt", "a.txt", "Es enthält „a.txt“ zweimal."),
        ]
        for (first, second, sentence) in cases {
            let end = unpackEnd(["a.zip"], refused: [refusal("a.zip", .sameName(first, second))], cancelled: true)
            XCTAssertEqual(end.sheet?.detail, sentence)
        }
    }

    func testEncryptedAndUnknownMethodAreHandedToTheDefaultProgramAndTheStatusSaysSo() {
        var end = unpackEnd(["a.zip"], refused: [refusal("a.zip", .encrypted)])
        XCTAssertEqual(end.status, "„a.zip“ ist verschlüsselt und wird mit dem Standardprogramm geöffnet.")
        XCTAssertNil(end.sheet, "nothing went wrong that needs a sheet")
        XCTAssertTrue(end.stays)
        end = unpackEnd(["a.zip"], refused: [refusal("a.zip", .unsupportedMethod)])
        XCTAssertEqual(
            end.status, "„a.zip“ ist mit einem Verfahren gepackt, das finderchen nicht kann, und wird mit dem Standardprogramm geöffnet.")
        end = unpackEnd(["a.zip", "b.zip"], refused: [refusal("a.zip", .encrypted), refusal("b.zip", .unsupportedMethod)])
        XCTAssertEqual(
            end.status,
            "„a.zip“ und „b.zip“ werden mit dem Standardprogramm geöffnet: finderchen kann sie nicht entpacken (verschlüsselt oder mit einem anderen Verfahren gepackt).")
        XCTAssertNil(end.sheet, "one text, not one dialog per archive")
        XCTAssertEqual(JobEnd.opened(by: unpackEndOutcome(refused: [refusal("a.zip", .encrypted), refusal("b.zip", .damaged)])), [url("a.zip")])
        XCTAssertEqual(
            JobEnd.opened(by: unpackEndOutcome(refused: [refusal("a.zip", .encrypted)], cancelled: true)), [], "a cancel opens nothing")
    }

    private func unpackEndOutcome(refused: [ArchiveRefusal], cancelled: Bool = false) -> OperationOutcome {
        var outcome = OperationOutcome()
        outcome.archiveRefusals = refused
        outcome.isCancelled = cancelled
        return outcome
    }

    func testSeveralArchivesGiveOneReportThatSaysUnpackedRefusedAndNotReached() {
        let end = unpackEnd(
            ["a.zip", "b.zip", "c.zip", "d.zip", "e.zip"], placed: ["b"],
            refused: [refusal("a.zip", .damaged), refusal("c.zip", .empty)], notUnpacked: ["d.zip", "e.zip"],
            failure: FileFailure(url: url("d.zip"), reason: .volumeFull))
        XCTAssertEqual(
            end.status,
            "„b“ entpackt. ⌘Z legt es in den Papierkorb. 2 Archive wurden nicht entpackt: „a.zip“ und „c.zip“. Nicht entpackt, weil der Vorgang vorher endete: „d.zip“ und „e.zip“.")
        let sheet = end.sheet
        XCTAssertEqual(sheet?.title, "Auf dem Laufwerk ist nicht genug Platz, um „d.zip“ zu entpacken.")
        XCTAssertEqual(
            sheet?.detail,
            "Außerdem nicht entpackt:\n„a.zip“: Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv.\n„c.zip“: Es enthält nichts.\nEntpackt wurde: „b“.\nNicht entpackt, weil der Vorgang vorher endete: „d.zip“ und „e.zip“.")
        XCTAssertTrue(end.stays)
    }

    func testSeveralRefusalsWithoutAFailureAreOneSheetThatListsThreeAndCountsTheRest() {
        let names = ["a.zip", "b.zip", "c.zip", "d.zip", "e.zip", "f.zip"]
        let end = unpackEnd(
            names, placed: ["g"], refused: names.map { refusal($0, .damaged) })
        XCTAssertEqual(end.sheet?.title, "6 Archive wurden nicht entpackt.")
        let damaged = "Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv."
        XCTAssertEqual(
            end.sheet?.detail,
            "„a.zip“: \(damaged)\n„b.zip“: \(damaged)\n„c.zip“: \(damaged)\nUnd 3 weitere.\nEntpackt wurde: „g“.")
        XCTAssertEqual(
            end.status,
            "„g“ entpackt. ⌘Z legt es in den Papierkorb. 6 Archive wurden nicht entpackt: „a.zip“, „b.zip“, „c.zip“ und 3 weitere.")
    }

    func testNamesInAReasonAreOneShortLineWithoutControlCharacters() {
        let long = String(repeating: "x", count: 1200)
        XCTAssertEqual(Strings.oneLine(long), String(repeating: "x", count: 30) + "…" + String(repeating: "x", count: 29))
        XCTAssertEqual(Strings.oneLine("kurz"), "kurz")
        XCTAssertEqual(Strings.oneLine(String(repeating: "y", count: 60)), String(repeating: "y", count: 60), "exactly the limit stays whole")
        XCTAssertEqual(Strings.oneLine("a\nb\r\nc\u{0}d\te"), "a\u{FFFD}b\u{FFFD}\u{FFFD}c\u{FFFD}d\u{FFFD}e")
        XCTAssertEqual(Strings.oneLine("\u{202E}gpj.exe"), "\u{FFFD}gpj.exe", "bidi override")
        XCTAssertEqual(Strings.oneLine("a\u{2066}b\u{2069}c\u{200F}d\u{061C}e\u{2028}f"), "a\u{FFFD}b\u{FFFD}c\u{FFFD}d\u{FFFD}e\u{FFFD}f")
        XCTAssertEqual(Strings.oneLine("a\u{85}b\u{7F}c"), "a\u{FFFD}b\u{FFFD}c", "NEL and DEL")
        // One letter with a thousand combining marks is one Character and still has to be cut.
        let zalgo = "a" + String(repeating: "\u{0301}", count: 1000)
        XCTAssertLessThanOrEqual(Strings.oneLine(zalgo).unicodeScalars.count, 60)
        XCTAssertEqual(Strings.oneLine("Fotos ü"), "Fotos ü")
        // In a text: every place a name is said uses it.
        let nasty = "dir/\u{0}\n\u{202E}" + long
        let end = unpackEnd(["a.zip"], refused: [refusal("a.zip", .unsafeName(nasty))], cancelled: true)
        let detail = end.sheet?.detail ?? ""
        XCTAssertLessThan(detail.count, 200)
        XCTAssertFalse(detail.contains("\n"))
        XCTAssertFalse(detail.unicodeScalars.contains { $0.properties.generalCategory == .control })
        XCTAssertFalse(detail.contains("\u{202E}"))
        let sameName = unpackEnd(["a.zip"], refused: [refusal("a.zip", .sameName(nasty, nasty + "y"))], cancelled: true)
        XCTAssertLessThan(sameName.sheet?.detail?.count ?? .max, 300)
        // A file name with a line break and bidi characters, and a very long one, as the archive's own name.
        let named = JobEnd(
            .unpack, requested: [url("a\nb\u{202E}.zip")],
            outcome: {
                var outcome = OperationOutcome()
                outcome.archiveRefusals = [ArchiveRefusal(archive: url("a\nb\u{202E}.zip"), reason: .damaged)]
                return outcome
            }())
        XCTAssertEqual(named.sheet?.title, "„a\u{FFFD}b\u{FFFD}.zip“ wurde nicht entpackt.")
    }

    func testCancelledAndSkippedAndNotReachedAreSaidTruthfully() {
        var end = unpackEnd(["a.zip", "b.zip"], placed: ["a"], notUnpacked: ["b.zip"], cancelled: true)
        XCTAssertEqual(
            end.status,
            "Abgebrochen. Bis dahin: „a“ entpackt. ⌘Z legt es in den Papierkorb. Nicht entpackt, weil der Vorgang vorher endete: „b.zip“.")
        XCTAssertNil(end.sheet, "the user cancelled: no sheet")
        end = unpackEnd(["a.zip", "b.zip"], notUnpacked: ["a.zip", "b.zip"], cancelled: true)
        XCTAssertEqual(end.status, "Abgebrochen. Nicht entpackt, weil der Vorgang vorher endete: „a.zip“ und „b.zip“.")
        end = unpackEnd(["a.zip"], cancelled: true)
        XCTAssertNil(end.status, "a cancel that left nothing to tell is silent")
        end = unpackEnd(["a.zip", "b.zip"], placed: ["b"], skipped: ["a.zip"])
        XCTAssertEqual(end.status, "„b“ entpackt. ⌘Z legt es in den Papierkorb. „a.zip“ wurde übersprungen und nicht entpackt.")
        end = unpackEnd(["a.zip", "b.zip", "c.zip"], skipped: ["a.zip", "b.zip", "c.zip"])
        XCTAssertEqual(end.status, "3 Archive wurden übersprungen und nicht entpackt: „a.zip“, „b.zip“ und „c.zip“.")
    }

    func testTheResultNeverPromisesCmdZWithoutAStepForIt() {
        XCTAssertEqual(unpackEnd(["a.zip"], placed: ["a"]).status, "„a“ entpackt. ⌘Z legt es in den Papierkorb.")
        XCTAssertEqual(unpackEnd(["a.zip"], placed: ["a"], undoable: false).status, "„a“ entpackt.")
        XCTAssertEqual(
            unpackEnd(["a.zip", "b.zip"], placed: ["a", "b"]).status, "2 Archive entpackt. ⌘Z legt die Ergebnisse in den Papierkorb.")
        XCTAssertEqual(unpackEnd(["a.zip", "b.zip"], placed: ["a", "b"], undoable: false).status, "2 Archive entpackt.")
        XCTAssertEqual(
            packEnd(["Bericht.pdf"], archive: "Bericht.zip").status,
            "„Bericht.pdf“ in „Bericht.zip“ gepackt. ⌘Z legt das Archiv in den Papierkorb.")
        XCTAssertEqual(packEnd(["Bericht.pdf"], archive: "Bericht.zip", undoable: false).status, "„Bericht.pdf“ in „Bericht.zip“ gepackt.")
        XCTAssertEqual(
            packEnd(["a", "b", "c"], archive: "Archiv.zip").status,
            "3 Objekte in „Archiv.zip“ gepackt. ⌘Z legt das Archiv in den Papierkorb.")
    }

    func testSkippedWhenPackingSaysTheArchiveLacksThemOrThatNoneWasMade() {
        var end = packEnd(["a", "b", "c"], archive: "Archiv.zip", skipped: ["b"])
        XCTAssertEqual(
            end.status,
            "2 Objekte in „Archiv.zip“ gepackt. ⌘Z legt das Archiv in den Papierkorb. „b“ wurde übersprungen und ist nicht im Archiv.")
        XCTAssertTrue(end.stays)
        end = packEnd(["a", "b", "c", "d"], archive: "Archiv.zip", skipped: ["a", "b", "c"])
        XCTAssertEqual(
            end.status,
            "„d“ in „Archiv.zip“ gepackt. ⌘Z legt das Archiv in den Papierkorb. 3 Objekte wurden übersprungen und sind nicht im Archiv: „a“, „b“ und „c“.")
        end = packEnd(["a", "b"], skipped: ["a", "b"])
        XCTAssertEqual(end.status, "Es wurde kein Archiv angelegt. Übersprungen: „a“ und „b“.")
        end = packEnd([".DS_Store"], skipped: [".DS_Store"])
        XCTAssertEqual(end.status, "Es wurde kein Archiv angelegt. Übersprungen: „.DS_Store“.")
        end = packEnd(["a", "b"], skipped: ["a"], cancelled: true)
        XCTAssertEqual(end.status, "Abgebrochen. Es wurde kein Archiv angelegt. Übersprungen: „a“.")
        end = packEnd(["a"], cancelled: true)
        XCTAssertNil(end.status)
    }

    func testWhatWasLeftHalfMadeIsNamedWithItsPlaceAlsoAfterASuccess() {
        var end = packEnd(["a"], archive: "a.zip", leftovers: [".finderchen-ab"])
        XCTAssertEqual(
            end.status,
            "„a“ in „a.zip“ gepackt. ⌘Z legt das Archiv in den Papierkorb. Ein unfertiger oder leerer Rest von finderchen ließ sich nicht entfernen. Er liegt versteckt als „.finderchen-ab“ in „ort“ und kann in den Papierkorb.")
        XCTAssertTrue(end.stays)
        end = unpackEnd(["a.zip"], placed: ["a"], leftovers: [".finderchen-ab", "sub/.finderchen-cd"])
        XCTAssertEqual(
            end.status,
            "„a“ entpackt. ⌘Z legt es in den Papierkorb. 2 unfertige oder leere Reste von finderchen ließen sich nicht entfernen. Sie liegen versteckt: „.finderchen-ab“ in „ort“ und „.finderchen-cd“ in „sub“. Sie können in den Papierkorb.")
        end = packEnd(["a"], leftovers: [".finderchen-ab"], failure: FileFailure(url: url("a.zip"), reason: .volumeFull))
        XCTAssertTrue(end.status?.contains("liegt versteckt als „.finderchen-ab“ in „ort“") ?? false)
    }

    func testTheFailureOfAnArchiveJobSaysWhatItMeansForThatRole() {
        func message(_ kind: JobKind, _ name: String, _ reason: FileFailure.Reason, requested: [String]) -> String? {
            var outcome = OperationOutcome()
            outcome.failure = FileFailure(url: url(name), reason: reason)
            return JobEnd(kind, requested: requested.map(url), outcome: outcome).sheet?.title
        }
        func pack(_ name: String, _ reason: FileFailure.Reason) -> String? { message(.pack, name, reason, requested: ["x.txt", "y.txt"]) }
        func unpack(_ name: String, _ reason: FileFailure.Reason) -> String? { message(.unpack, name, reason, requested: ["a.zip", "b.zip"]) }

        // Something to be packed.
        XCTAssertEqual(pack("x.txt", .noPermission), "Dir fehlen die Rechte, um „x.txt“ zu lesen.")
        XCTAssertEqual(pack("x.txt", .gone), "„x.txt“ gibt es nicht mehr.")
        XCTAssertEqual(pack("x.txt", .changed), "„x.txt“ hat sich inzwischen verändert.")
        XCTAssertEqual(pack("x.txt", .taken), "„x.txt“ und ein anderes Objekt haben im Archiv denselben Namen. Nur eines passt hinein.")
        XCTAssertEqual(
            pack("x.txt", .invalidName), "Der Name oder der Link-Text von „x.txt“ lässt sich in einem ZIP-Archiv nicht speichern.")
        XCTAssertEqual(pack("x.txt", .unsupportedKind), "„x.txt“ ist von einer Art, die sich nicht packen lässt.")
        XCTAssertEqual(
            pack("x.txt", .other(EIO)), "Beim Lesen oder Schreiben von „x.txt“ ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein.")
        XCTAssertEqual(pack("x.txt/tief/z.txt", .noPermission), "Dir fehlen die Rechte, um „z.txt“ zu lesen.", "below a chosen folder")
        // The archive being made.
        XCTAssertEqual(pack("Archiv.zip", .nameTooLong), "Der Name „Archiv.zip“ ist zu lang. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(
            pack("Archiv 2.zip", .nameTooLong), "Der Name „Archiv 2.zip“ ist zu lang. Das Archiv wurde nicht angelegt.", "late: with its number")
        XCTAssertEqual(
            pack("Archiv.zip", .volumeFull), "Auf dem Laufwerk ist nicht genug Platz für „Archiv.zip“. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(
            pack("Archiv.zip", .tooLargeForVolume), "„Archiv.zip“ wäre zu groß für dieses Laufwerk. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(pack("Archiv.zip", .noPermission), "Dir fehlen die Rechte, um „Archiv.zip“ anzulegen. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(pack("Archiv.zip", .taken), "Für „Archiv.zip“ fand sich kein freier Name. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(
            pack("Archiv.zip", .other(0)),
            "Beim Schreiben von „Archiv.zip“ ist etwas schiefgegangen. Ein anderes Programm hat vielleicht etwas daran verändert. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(
            pack("Archiv.zip", .other(EIO)),
            "Beim Lesen oder Schreiben von „Archiv.zip“ ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(
            pack("Archiv.zip", .readOnlyVolume),
            "„Archiv.zip“ lässt sich nicht anlegen: Das Laufwerk kann nur gelesen werden. Das Archiv wurde nicht angelegt.")
        // The folder it goes to.
        XCTAssertEqual(pack("", .noPermission), "Dir fehlen die Rechte, um in „ort“ ein Archiv anzulegen.")
        XCTAssertEqual(
            pack("", .readOnlyVolume),
            "„ort“ liegt auf einem Laufwerk, das nur gelesen werden kann. Dort lässt sich kein Archiv anlegen. Kopiere die Objekte in einen Ordner, in dem du schreiben darfst, und packe sie dort.")
        XCTAssertEqual(pack("", .locked), "„ort“ ist gesperrt. Darin lässt sich kein Archiv anlegen.")
        XCTAssertEqual(
            pack("", .targetChanged), "„ort“ ist nicht mehr der Ordner, in dem das Archiv entstehen sollte. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(pack("", .gone), "„ort“ gibt es nicht mehr.")

        // An archive to be unpacked.
        XCTAssertEqual(unpack("a.zip", .gone), "„a.zip“ gibt es nicht mehr.")
        XCTAssertEqual(unpack("a.zip", .noPermission), "Dir fehlen die Rechte, um „a.zip“ zu entpacken.")
        XCTAssertEqual(unpack("a.zip", .changed), "„a.zip“ hat sich inzwischen verändert.")
        XCTAssertEqual(unpack("a.zip", .unsupportedKind), "„a.zip“ ist keine gewöhnliche Datei und lässt sich nicht entpacken.")
        XCTAssertEqual(unpack("a.zip", .volumeFull), "Auf dem Laufwerk ist nicht genug Platz, um „a.zip“ zu entpacken.")
        XCTAssertEqual(unpack("a.zip", .tooLargeForVolume), "Eine Datei in „a.zip“ ist zu groß für dieses Laufwerk.")
        XCTAssertEqual(
            unpack("a.zip", .nameTooLong), "Zum Entpacken legt finderchen neben „a.zip“ erst einen Ordner an. Dessen Name wäre hier zu lang.")
        XCTAssertEqual(
            unpack("a.zip", .other(0)),
            "Beim Entpacken von „a.zip“ hat ein anderes Programm etwas verändert, das finderchen dafür angelegt hatte. Von diesem Archiv wurde nichts abgelegt.")
        XCTAssertEqual(
            unpack("a.zip", .other(EIO)), "Beim Lesen oder Schreiben von „a.zip“ ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein.")
        XCTAssertEqual(
            unpack("a.zip", .readOnlyVolume), "Das Laufwerk, auf dem „a.zip“ liegt, kann nur gelesen werden. Dort lässt sich nichts entpacken.")
        // What the archive gives, under the name it would get.
        XCTAssertEqual(unpack("Fotos", .taken), "Für „Fotos“ fand sich kein freier Name. Von diesem Archiv wurde nichts abgelegt.")
        // The folder it goes to.
        XCTAssertEqual(unpack("", .noPermission), "Dir fehlen die Rechte, um in „ort“ etwas zu entpacken.")
        XCTAssertEqual(
            unpack("", .readOnlyVolume),
            "„ort“ liegt auf einem Laufwerk, das nur gelesen werden kann. Dort lässt sich nichts entpacken. Kopiere das Archiv in einen Ordner, in dem du schreiben darfst, und entpacke es dort.")
        XCTAssertEqual(unpack("", .locked), "„ort“ ist gesperrt. Darin lässt sich nichts entpacken.")
        XCTAssertEqual(
            unpack("", .targetChanged), "„ort“ ist nicht mehr der Ordner, in dem entpackt werden sollte. Ab da wurde nichts mehr entpackt.")
        XCTAssertEqual(unpack("", .gone), "„ort“ gibt es nicht mehr.")
        // The volume is being ejected: one sentence for both, nothing else.
        XCTAssertEqual(unpack("a.zip", .ejecting("Stick")), "„Stick“ wird gerade ausgeworfen.")
        XCTAssertEqual(pack("x.txt", .ejecting("Stick")), "„Stick“ wird gerade ausgeworfen.")
    }

    func testTheQuestionAboutASourceOrAnArchiveUsesTheWordsOfPackingAndUnpacking() {
        let source = DialogContent.failure(FileFailure(url: url("x.txt"), reason: .noPermission), during: .pack)
        XCTAssertEqual(source.title, "Dir fehlen die Rechte, um „x.txt“ zu lesen.")
        XCTAssertEqual(source.buttons.map(\.title), ["Nochmal", "Überspringen", "Abbrechen"])
        let archive = DialogContent.failure(FileFailure(url: url("a.zip"), reason: .changed), during: .unpack)
        XCTAssertEqual(archive.title, "„a.zip“ hat sich inzwischen verändert.")
        XCTAssertFalse(archive.title.contains("nichts angefasst"), "earlier archives may be unpacked already")
        // A copy keeps its words.
        let copy = DialogContent.failure(FileFailure(url: url("a.txt"), reason: .changed), during: .transfer(.copy))
        XCTAssertEqual(copy.title, "„a.txt“ hat sich inzwischen verändert. Es wurde nichts angefasst.")
    }

    func testTheUndoTitlesAndMessagesNameTheCountAndSayTheArchiveStays() {
        XCTAssertEqual(Strings.undoTitle(for: .pack(3)), "Packen von 3 Objekten rückgängig")
        XCTAssertEqual(Strings.undoTitle(for: .pack(1)), "Packen von 1 Objekt rückgängig")
        XCTAssertEqual(Strings.undoTitle(for: .unpack(2)), "Entpacken von 2 Archiven rückgängig")
        XCTAssertEqual(Strings.undoTitle(for: .unpack(1)), "Entpacken von 1 Archiv rückgängig")
        XCTAssertEqual(Strings.undone(.pack(3)), "Packen von 3 Objekten rückgängig gemacht.")
        XCTAssertEqual(Strings.undone(.unpack(2)), "Entpacken von 2 Archiven rückgängig gemacht. Die Archive sind geblieben.")
        XCTAssertEqual(Strings.undone(.unpack(1)), "Entpacken von 1 Archiv rückgängig gemacht. Das Archiv ist geblieben.")
        XCTAssertEqual(Strings.undoRefused(.pack(3), partly: false), "Das Packen von 3 Objekten ließ sich nicht rückgängig machen.")
        XCTAssertEqual(Strings.undoRefused(.unpack(2), partly: true), "Das Entpacken von 2 Archiven ließ sich nur zum Teil rückgängig machen.")
    }

    // MARK: - The menus

    func testTheFileMenuHasBothCommandsBetweenCopyPathAndTheTrashAndNoKey() {
        let file = MainMenu.build().items.first { $0.submenu?.title == Strings.fileMenu }?.submenu
        let titles = file?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
        let copyPath = titles.firstIndex(of: "Pfad kopieren")
        XCTAssertEqual(copyPath.map { Array(titles[$0...($0 + 3)]) }, ["Pfad kopieren", "Als ZIP packen", "Entpacken", "In den Papierkorb"])
        XCTAssertEqual(packItem.keyEquivalent, "")
        XCTAssertEqual(unpackItem.keyEquivalent, "")
        XCTAssertEqual(packItem.action, #selector(BrowserActions.packSelection(_:)))
        XCTAssertEqual(unpackItem.action, #selector(BrowserActions.unpackSelection(_:)))
    }

    func testTheCommandsFollowWhatIsSelectedByNameAndKindOnly() throws {
        let s = try setup(
            files: ["x.txt", "y.txt"],
            archives: ["a.zip": [.file("a")], "b.ZIP": [.file("b")], "c.zip": [.file("c")]], folders: ["dir.zip"])
        XCTAssertEqual(symlink("x.txt", s.url("l.zip").path), 0)
        s.window.waitForRows(of: s.folder)
        s.window.reload()
        waitUntil { s.window.list.items.count == 7 }
        func state(_ keys: Set<String>) -> [Bool] {
            s.select(keys)
            return [isOn(packItem, in: s), isOn(unpackItem, in: s)]
        }
        XCTAssertEqual(state([]), [false, false], "nothing selected")
        XCTAssertEqual(state(["x.txt"]), [true, false], "a file")
        XCTAssertEqual(state(["a.zip"]), [true, true], "a ZIP file")
        XCTAssertEqual(state(["b.ZIP"]), [true, true], "the ending in any case")
        XCTAssertEqual(state(["a.zip", "b.ZIP", "c.zip"]), [true, true], "three ZIP files")
        XCTAssertEqual(state(["a.zip", "x.txt"]), [true, false], "a ZIP and another file")
        XCTAssertEqual(state(["dir.zip"]), [true, false], "a folder named like a ZIP")
        XCTAssertEqual(state(["l.zip"]), [true, false], "a link named like a ZIP is no file")
        XCTAssertEqual(packItem.title, "Als ZIP packen")
        XCTAssertEqual(unpackItem.title, "Entpacken")
    }

    func testWhileATextHasTheFocusNeitherCommandActs() throws {
        let s = try setup(files: ["x.txt"], archives: ["a.zip": [.file("a")]])
        s.select(["a.zip"])
        XCTAssertTrue(isOn(packItem, in: s))
        let item = try XCTUnwrap(s.window.list.items.first { $0.key == "a.zip" })
        s.window.beginRename(of: item, chain: nil)
        XCTAssertNotNil(s.window.renameSession)
        XCTAssertFalse(isOn(packItem, in: s), "a rename field has the focus")
        XCTAssertFalse(isOn(unpackItem, in: s))
        s.window.packSelection(nil)
        s.window.unpackSelection(nil)
        XCTAssertTrue(s.services.operations.jobs.isEmpty, "the handlers keep to the text too")
        XCTAssertEqual(s.names(), ["a.zip", "x.txt"])
        s.window.renameSession?.commitAndDetach()
        s.idle()
        s.window.pathBar.beginEditing(text: s.folder.path)
        XCTAssertFalse(isOn(packItem, in: s), "the path field has the focus")
        XCTAssertFalse(isOn(unpackItem, in: s))
    }

    func testBothCommandsAreOffWhereFilesCannotChange() throws {
        let s = try setup(archives: ["a.zip": [.file("a")]])
        s.select(["a.zip"])
        XCTAssertTrue(isOn(unpackItem, in: s))
        s.services.quitGate.close()
        XCTAssertFalse(isOn(packItem, in: s), "the app quits")
        XCTAssertFalse(isOn(unpackItem, in: s))
        s.window.unpackSelection(nil)
        XCTAssertTrue(s.services.operations.jobs.isEmpty)
    }

    // MARK: - Packing

    func testPackingOneFileMakesTheArchiveBesideItSelectsItAndSaysSo() throws {
        let s = try setup(files: ["Bericht.pdf", "andere.txt"])
        s.select(["Bericht.pdf"])
        XCTAssertTrue(perform(packItem, in: s))
        s.idle()
        XCTAssertEqual(s.names(), ["Bericht.pdf", "Bericht.zip", "andere.txt"])
        XCTAssertEqual(try s.entries("Bericht.zip"), ["Bericht.pdf"])
        XCTAssertEqual(s.selected, ["Bericht.zip"])
        XCTAssertEqual(s.message, "„Bericht.pdf“ in „Bericht.zip“ gepackt. ⌘Z legt das Archiv in den Papierkorb.")
        XCTAssertEqual(s.beeps.count, 0)
        XCTAssertTrue(s.dialogs.shown.isEmpty)
    }

    func testPackingSeveralMakesArchiveZipAndCmdZPutsItIntoTheTrash() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"])
        s.select(["a.txt", "b.txt"])
        XCTAssertTrue(perform(packItem, in: s))
        s.idle()
        XCTAssertEqual(s.names(), ["Archiv.zip", "a.txt", "b.txt", "c.txt"])
        XCTAssertEqual(Set(try s.entries("Archiv.zip")), ["a.txt", "b.txt"])
        XCTAssertEqual(s.selected, ["Archiv.zip"])
        XCTAssertEqual(s.message, "2 Objekte in „Archiv.zip“ gepackt. ⌘Z legt das Archiv in den Papierkorb.")
        let undo = undoItem
        XCTAssertTrue(isOn(undo, in: s))
        XCTAssertEqual(undo.title, "Packen von 2 Objekten rückgängig")
        XCTAssertTrue(perform(undo, in: s))
        s.idle()
        XCTAssertEqual(s.trashed, ["Archiv.zip"])
        XCTAssertEqual(s.names(), ["a.txt", "b.txt", "c.txt"], "the packed items were never touched")
        XCTAssertEqual(s.message, "Packen von 2 Objekten rückgängig gemacht.")
        XCTAssertEqual(s.beeps.count, 0)
    }

    func testAFolderIsPackedWithItsNameAndTheFilterGivesWayForTheResult() throws {
        let s = try setup(files: ["dir/in.txt", "Bericht.pdf"])
        s.window.model.filter = "pdf"
        waitUntil { s.window.list.items.map(\.key) == ["Bericht.pdf"] }
        s.select(["Bericht.pdf"])
        XCTAssertTrue(perform(packItem, in: s))
        s.idle()
        XCTAssertEqual(s.window.model.filter, "", "the result would be hidden by the filter")
        waitUntil { s.selected == ["Bericht.zip"] }
        XCTAssertEqual(s.selected, ["Bericht.zip"])
    }

    func testTheItemsAreTheOnesAtTheClickNotWhatTheListShowsLater() throws {
        let s = try setup(files: ["x.txt", "y.txt"])
        let item = try XCTUnwrap(s.window.list.items.first { $0.key == "x.txt" })
        s.window.beginRename(of: item, chain: nil)
        let session = try XCTUnwrap(s.window.renameSession)
        session.field.stringValue = "neu.txt"
        // The menu was built for the row under its old name; its entry still acts on that item, under the name it has now.
        let pack = try XCTUnwrap(s.window.contextActions().pack)
        pack(s.folder, [item])
        waitUntil { s.names().contains("neu.zip") }
        s.idle()
        XCTAssertEqual(s.names(), ["neu.txt", "neu.zip", "y.txt"])
        XCTAssertEqual(try s.entries("neu.zip"), ["neu.txt"])
    }

    func testASourceThatCannotBeReadAsksAndSkippingSaysNoArchiveWasMade() throws {
        let s = try setup(files: ["x.txt"])
        XCTAssertEqual(chmod(s.url("x.txt").path, 0), 0)
        addTeardownBlock { chmod(s.url("x.txt").path, 0o644) }
        s.select(["x.txt"])
        XCTAssertTrue(perform(packItem, in: s))
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertEqual(s.dialogs.open[0].content.title, "Dir fehlen die Rechte, um „x.txt“ zu lesen.")
        s.dialogs.open[0].press(.skip)
        s.idle()
        XCTAssertEqual(s.message, "Es wurde kein Archiv angelegt. Übersprungen: „x.txt“.")
        XCTAssertEqual(s.names(), ["x.txt"])
        XCTAssertEqual(s.dialogs.shown.count, 1, "the question only")
    }

    func testAFolderOnAReadOnlyPlaceSaysWhatTheUserCanDo() throws {
        let s = try setup(files: ["x.txt"])
        XCTAssertEqual(chmod(s.folder.path, 0o555), 0)
        addTeardownBlock { chmod(s.folder.path, 0o755) }
        s.select(["x.txt"])
        // Not writable: the menu stays on (what the volume allows is only known to the job), which refuses with its words.
        XCTAssertTrue(perform(packItem, in: s))
        s.idle()
        let sheet = s.dialogs.shown.last?.content
        XCTAssertEqual(sheet?.title, "Dir fehlen die Rechte, um in „a“ ein Archiv anzulegen.")
        XCTAssertEqual(s.names(), ["x.txt"])
    }

    // MARK: - Unpacking

    func testUnpackingSelectsWhatWasPlacedAndCmdZLeavesTheArchive() throws {
        let s = try setup(archives: ["Fotos.zip": [.file("Fotos/a.txt"), .file("Fotos/b.txt")], "z.zip": [.file("x"), .file("y")]])
        s.select(["Fotos.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertEqual(s.names(), ["Fotos", "Fotos.zip", "z.zip"])
        XCTAssertEqual(s.names("Fotos"), ["a.txt", "b.txt"])
        XCTAssertEqual(s.selected, ["Fotos"])
        XCTAssertEqual(s.message, "„Fotos“ entpackt. ⌘Z legt es in den Papierkorb.")
        let undo = undoItem
        XCTAssertTrue(isOn(undo, in: s))
        XCTAssertEqual(undo.title, "Entpacken von 1 Archiv rückgängig")
        XCTAssertTrue(perform(undo, in: s))
        s.idle()
        XCTAssertEqual(s.trashed, ["Fotos"])
        XCTAssertEqual(s.names(), ["Fotos.zip", "z.zip"], "the archive itself is still there")
        XCTAssertEqual(s.message, "Entpacken von 1 Archiv rückgängig gemacht. Das Archiv ist geblieben.")
        // Several entries without a common first part go into a folder named after the archive.
        s.select(["z.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertEqual(s.names("z"), ["x", "y"])
        XCTAssertEqual(s.beeps.count, 0)
    }

    func testSeveralArchivesAreOneJobOneReportAndOneUndoStep() throws {
        let s = try setup(archives: [
            "a.zip": [.file("A.txt")], "b.zip": [.file("B.txt")], "c.zip": [.file("C.txt")],
        ])
        s.select(["a.zip", "b.zip", "c.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertEqual(s.selected, ["A.txt", "B.txt", "C.txt"])
        XCTAssertEqual(s.message, "3 Archive entpackt. ⌘Z legt die Ergebnisse in den Papierkorb.")
        let undo = undoItem
        XCTAssertTrue(isOn(undo, in: s))
        XCTAssertEqual(undo.title, "Entpacken von 3 Archiven rückgängig")
        XCTAssertTrue(perform(undo, in: s))
        s.idle()
        XCTAssertEqual(s.names(), ["a.zip", "b.zip", "c.zip"], "one step took all three back")
    }

    func testADoubleClickOnAZipStillOpensItWithTheDefaultProgramAndUnpacksNothing() throws {
        let s = try setup(archives: ["a.zip": [.file("A.txt")]])
        let row = try XCTUnwrap(s.window.list.items.firstIndex { $0.key == "a.zip" })
        s.window.list.openClicked(row: row, newWindow: false)
        XCTAssertEqual(s.opened.urls, [s.url("a.zip")])
        drainMainQueue()
        XCTAssertTrue(s.services.operations.jobs.isEmpty, "no job was started")
        XCTAssertEqual(s.names(), ["a.zip"])
        XCTAssertTrue(s.dialogs.shown.isEmpty)
    }

    func testAnEncryptedArchiveGoesToTheDefaultProgramOnceAndNothingIsWritten() throws {
        let s = try setup(archives: ["e.zip": [TestZip.Entry(name: "x", flags: 1)]])
        s.select(["e.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertEqual(s.opened.urls, [s.url("e.zip")])
        XCTAssertEqual(s.message, "„e.zip“ ist verschlüsselt und wird mit dem Standardprogramm geöffnet.")
        XCTAssertEqual(s.names(), ["e.zip"], "nothing was written, not even a hidden folder")
        XCTAssertTrue(s.dialogs.shown.isEmpty)
        XCTAssertEqual(s.selected, ["e.zip"], "the selection stays where it was")
    }

    func testAnUnknownMethodGoesToTheDefaultProgramToo() throws {
        let s = try setup(archives: ["u.zip": [TestZip.Entry(name: "x", method: 12)]])
        s.select(["u.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertEqual(s.opened.urls, [s.url("u.zip")])
        XCTAssertEqual(
            s.message, "„u.zip“ ist mit einem Verfahren gepackt, das finderchen nicht kann, und wird mit dem Standardprogramm geöffnet.")
        XCTAssertEqual(s.names(), ["u.zip"])
    }

    func testEveryRefusedArchiveGivesOneSheetWithArchiveAndReasonAndWritesNothing() throws {
        let cases: [(String, [TestZip.Entry]?, String)] = [
            ("kaputt.zip", nil, "Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv."),
            ("leer.zip", [], "Es enthält nichts."),
            ("raus.zip", [.file("../x")], "Der Eintrag „../x“ führt aus dem Zielordner hinaus oder zu versteckten Zusatzdaten einer Datei."),
            (
                "link.zip", [.link("l", to: "/tmp"), .file("l/x")],
                "Der Eintrag „l/x“ läge hinter einem Link des Archivs. Dorthin schreibt finderchen nicht."
            ),
            (
                "gleich.zip", [.file("A.txt"), .file("a.txt")],
                "Die Einträge „A.txt“ und „a.txt“ wären auf der Platte derselbe Name: Sie unterscheiden sich nur in Groß- und Kleinschreibung oder darin, wie Umlaute und Akzente geschrieben sind."
            ),
            ("beides.zip", [.file("x"), .folder("x")], "„x“ ist darin zugleich eine Datei und ein Ordner."),
        ]
        for (name, entries, sentence) in cases {
            let s = try setup()
            try (entries.map { TestZip.bytes($0) } ?? Data("kein ZIP, nur Text".utf8)).write(to: s.url(name))
            s.window.reload()
            waitUntil { s.window.list.items.map(\.key) == [name] }
            s.select([name])
            XCTAssertTrue(perform(unpackItem, in: s), name)
            s.idle()
            XCTAssertEqual(s.dialogs.shown.count, 1, name)
            XCTAssertEqual(s.dialogs.shown.first?.content.title, "„\(name)“ wurde nicht entpackt.", name)
            XCTAssertEqual(s.dialogs.shown.first?.content.detail, sentence, name)
            XCTAssertEqual(s.names(), [name], "\(name): nothing was written")
            XCTAssertTrue(s.opened.urls.isEmpty, name)
            XCTAssertEqual(s.message, "„\(name)“ wurde nicht entpackt.", name)
        }
    }

    func testSeveralArchivesWithRefusalsGiveOneReportAndOneSheet() throws {
        let s = try setup(archives: [
            "gut.zip": [.file("Brief.txt", "Hallo")], "leer.zip": [], "enc.zip": [TestZip.Entry(name: "x", flags: 1)],
        ])
        try Data("kein ZIP".utf8).write(to: s.url("bad.zip"))
        s.window.reload()
        waitUntil { s.window.list.items.count == 4 }
        s.select(["bad.zip", "enc.zip", "gut.zip", "leer.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertEqual(s.names(), ["Brief.txt", "bad.zip", "enc.zip", "gut.zip", "leer.zip"])
        XCTAssertEqual(s.opened.urls, [s.url("enc.zip")], "once")
        XCTAssertEqual(
            s.message,
            "„Brief.txt“ entpackt. ⌘Z legt es in den Papierkorb. „enc.zip“ ist verschlüsselt und wird mit dem Standardprogramm geöffnet. 2 Archive wurden nicht entpackt: „bad.zip“ und „leer.zip“.")
        XCTAssertEqual(s.dialogs.shown.count, 1, "one sheet, not one per archive")
        XCTAssertEqual(s.dialogs.shown.first?.content.title, "2 Archive wurden nicht entpackt.")
        XCTAssertEqual(
            s.dialogs.shown.first?.content.detail,
            "„bad.zip“: Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv.\n„leer.zip“: Es enthält nichts.\nEntpackt wurde: „Brief.txt“.")
        XCTAssertEqual(s.selected, ["Brief.txt"])
    }

    // MARK: - In a search

    private func searchSetup(_ files: [String], archives: [String: [TestZip.Entry]] = [:]) throws -> Setup {
        let s = try setup()
        for path in files { try s.scratch.file("a/" + path, size: 3) }
        for (path, entries) in archives {
            try s.scratch.folder("a/" + (path as NSString).deletingLastPathComponent)
            try TestZip.bytes(entries).write(to: s.url(path))
        }
        s.window.model.search(for: "x")
        let expected = Set(files + archives.keys)
        waitUntil { s.window.model.searchState?.phase == .finished && Set(s.window.model.rows.map(\.key)) == expected }
        addTeardownBlock { @MainActor in
            s.window.model.endSearch()
            waitUntil { s.window.model.liveScansForTests == 0 && s.window.model.liveWatchersForTests == 0 }
        }
        return s
    }

    func testPackingNeedsAllChosenHitsInOneFolderAndUnpackingEachBesideItsArchive() throws {
        let s = try searchSetup(
            ["b/x1.txt", "b/x2.txt", "c/x3.txt"], archives: ["b/x.zip": [.file("Inhalt.txt")], "c/xx.zip": [.file("Zwei.txt")]])
        s.select(["b/x1.txt", "c/x3.txt"])
        XCTAssertFalse(isOn(packItem, in: s), "hits from two folders")
        XCTAssertFalse(isOn(unpackItem, in: s), "not archives")
        s.select(["b/x1.txt", "b/x2.txt"])
        XCTAssertTrue(isOn(packItem, in: s))
        // Packing: in the folder of the hits; nothing is selected there, and the message says where it lies.
        let before = s.selected
        XCTAssertTrue(perform(packItem, in: s))
        s.idle()
        XCTAssertEqual(s.names("b"), ["Archiv.zip", "x.zip", "x1.txt", "x2.txt"])
        XCTAssertEqual(s.message, "2 Objekte in „Archiv.zip“ gepackt. ⌘Z legt das Archiv in den Papierkorb. Es liegt in „b“.")
        XCTAssertEqual(s.selected, before, "as after a copy in a search: the hits stay chosen")
        // Unpacking: each result beside its archive.
        s.select(["b/x.zip", "c/xx.zip"])
        XCTAssertTrue(isOn(unpackItem, in: s))
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertEqual(s.names("b"), ["Archiv.zip", "Inhalt.txt", "x.zip", "x1.txt", "x2.txt"])
        XCTAssertEqual(s.names("c"), ["Zwei.txt", "x3.txt", "xx.zip"])
        XCTAssertEqual(
            s.message, "2 Archive entpackt. ⌘Z legt die Ergebnisse in den Papierkorb. Sie liegen neben ihren Archiven.")
        XCTAssertEqual(s.selected, ["b/x.zip", "c/xx.zip"])
        // One archive alone.
        try FileManager.default.removeItem(at: s.url("b/Inhalt.txt"))
        s.select(["b/x.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertTrue(s.message?.hasSuffix(" Es liegt neben dem Archiv.") ?? false, s.message ?? "nil")
        XCTAssertEqual(s.beeps.count, 0)
    }
}
