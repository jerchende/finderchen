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
        outcome.packedCount = archive == nil ? 0 : names.count - skipped.count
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
            (.unsafeName("../x"), "Der Eintrag „../x“ hat einen Pfad, den finderchen aus Sicherheitsgründen nicht entpackt."),
            (.throughLink("l/x"), "Der Eintrag „l/x“ läge hinter einem Link des Archivs. Dorthin schreibt finderchen nicht."),
            (.fileAndFolder("x"), "„x“ ist darin zugleich eine Datei und ein Ordner."),
            (.needsSpace(4_500_000_000, free: 1_200_000_000), "Zum Entpacken braucht es etwa 4,5 GB, auf dem Laufwerk sind 1,2 GB frei."),
            (.tooManyEntries, "Es enthält zu viele Einträge oder zu lange Pfade für finderchen."),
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
            "unterscheiden sich nur in der Schreibweise. Auf den meisten Laufwerken wären sie ein und dasselbe."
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
            "„b“ entpackt. ⌘Z entfernt es wieder. 2 Archive wurden nicht entpackt: „a.zip“ und „c.zip“. Nicht entpackt: „d.zip“ und „e.zip“.")
        let sheet = end.sheet
        XCTAssertEqual(sheet?.title, "Auf dem Laufwerk ist nicht genug Platz, um „d.zip“ zu entpacken.")
        XCTAssertEqual(
            sheet?.detail,
            "Außerdem nicht entpackt:\n„a.zip“: Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv.\n„c.zip“: Es enthält nichts.\nEntpackt wurde: „b“.\nNicht entpackt: „e.zip“.")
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
            "„g“ entpackt. ⌘Z entfernt es wieder. 6 Archive wurden nicht entpackt: „a.zip“, „b.zip“, „c.zip“ und 3 weitere.")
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
            "Abgebrochen. Bis dahin: „a“ entpackt. ⌘Z entfernt es wieder. Nicht entpackt: „b.zip“.")
        XCTAssertNil(end.sheet, "the user cancelled: no sheet")
        // As a cancelled copy: nothing was done, refused or skipped, so there is nothing to tell, however many waited.
        end = unpackEnd(["a.zip", "b.zip"], notUnpacked: ["a.zip", "b.zip"], cancelled: true)
        XCTAssertNil(end.status)
        XCTAssertFalse(end.stays)
        end = unpackEnd(["a.zip", "b.zip"], notUnpacked: ["b.zip"], skipped: ["a.zip"], cancelled: true)
        XCTAssertEqual(
            end.status, "Abgebrochen. „a.zip“ wurde übersprungen und nicht entpackt. Nicht entpackt: „b.zip“.")
        end = unpackEnd(["a.zip"], notUnpacked: ["a.zip"], cancelled: true)
        XCTAssertNil(end.status, "a cancel that left nothing to tell is silent")
        end = unpackEnd(["a.zip", "b.zip"], placed: ["b"], skipped: ["a.zip"])
        XCTAssertEqual(end.status, "„b“ entpackt. ⌘Z entfernt es wieder. „a.zip“ wurde übersprungen und nicht entpackt.")
        end = unpackEnd(["a.zip", "b.zip", "c.zip"], skipped: ["a.zip", "b.zip", "c.zip"])
        XCTAssertEqual(end.status, "3 Archive wurden übersprungen und nicht entpackt: „a.zip“, „b.zip“ und „c.zip“.")
    }

    func testTheResultNeverPromisesCmdZWithoutAStepForIt() {
        XCTAssertEqual(unpackEnd(["a.zip"], placed: ["a"]).status, "„a“ entpackt. ⌘Z entfernt es wieder.")
        XCTAssertEqual(unpackEnd(["a.zip"], placed: ["a"], undoable: false).status, "„a“ entpackt.")
        XCTAssertEqual(
            unpackEnd(["a.zip", "b.zip"], placed: ["a", "b"]).status, "2 Archive entpackt. ⌘Z entfernt die Ergebnisse wieder.")
        XCTAssertEqual(unpackEnd(["a.zip", "b.zip"], placed: ["a", "b"], undoable: false).status, "2 Archive entpackt.")
        XCTAssertEqual(
            packEnd(["Bericht.pdf"], archive: "Bericht.zip").status,
            "„Bericht.pdf“ in „Bericht.zip“ gepackt. ⌘Z entfernt das Archiv wieder.")
        XCTAssertEqual(packEnd(["Bericht.pdf"], archive: "Bericht.zip", undoable: false).status, "„Bericht.pdf“ in „Bericht.zip“ gepackt.")
        XCTAssertEqual(
            packEnd(["a", "b", "c"], archive: "Archiv.zip").status,
            "3 Objekte in „Archiv.zip“ gepackt. ⌘Z entfernt das Archiv wieder.")
    }

    func testSkippedWhenPackingSaysTheArchiveLacksThemOrThatNoneWasMade() {
        var end = packEnd(["a", "b", "c"], archive: "Archiv.zip", skipped: ["b"])
        XCTAssertEqual(
            end.status,
            "2 Objekte in „Archiv.zip“ gepackt. ⌘Z entfernt das Archiv wieder. „b“ wurde übersprungen und ist nicht im Archiv.")
        XCTAssertTrue(end.stays)
        end = packEnd(["a", "b", "c", "d"], archive: "Archiv.zip", skipped: ["a", "b", "c"])
        XCTAssertEqual(
            end.status,
            "1 Objekt in „Archiv.zip“ gepackt. ⌘Z entfernt das Archiv wieder. 3 Objekte wurden übersprungen und sind nicht im Archiv: „a“, „b“ und „c“.")
        end = packEnd(["a", "b"], skipped: ["a", "b"])
        XCTAssertEqual(end.status, "Es wurde kein Archiv angelegt. Übersprungen: „a“ und „b“.")
        end = packEnd([".DS_Store"], skipped: [".DS_Store"])
        XCTAssertEqual(end.status, "Es wurde kein Archiv angelegt: „.DS_Store“ packt finderchen nicht mit.")
        end = packEnd(["a", "b"], skipped: ["a"], cancelled: true)
        XCTAssertEqual(end.status, "Abgebrochen. Es wurde kein Archiv angelegt. Übersprungen: „a“.")
        end = packEnd(["a"], cancelled: true)
        XCTAssertNil(end.status)
    }

    func testWhatWasLeftHalfMadeIsNamedWithItsPlaceAlsoAfterASuccess() {
        var end = packEnd(["a"], archive: "a.zip", leftovers: [".finderchen-ab"])
        XCTAssertEqual(
            end.status,
            "„a“ in „a.zip“ gepackt. ⌘Z entfernt das Archiv wieder. Ein unfertiger oder leerer Rest von finderchen ließ sich nicht entfernen. Er liegt versteckt als „.finderchen-ab“ in „ort“ und kann in den Papierkorb.")
        XCTAssertTrue(end.stays)
        end = unpackEnd(["a.zip"], placed: ["a"], leftovers: [".finderchen-ab", "sub/.finderchen-cd"])
        XCTAssertEqual(
            end.status,
            "„a“ entpackt. ⌘Z entfernt es wieder. 2 unfertige oder leere Reste von finderchen ließen sich nicht entfernen. Sie liegen versteckt: „.finderchen-ab“ in „ort“ und „.finderchen-cd“ in „sub“. Sie können in den Papierkorb.")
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

        // A failure of something to pack is a question, never the sheet of an end; its words are in
        // `testTheQuestionsOfPackingAndUnpackingSayWhatTheItemIs`.
        // A chosen "a.zip" packed alone is made as "a.zip": in the sheet that address is the archive being made.
        XCTAssertEqual(
            message(.pack, "a.zip", .noPermission, requested: ["a.zip"]),
            "Dir fehlen die Rechte, um „a.zip“ anzulegen. Das Archiv wurde nicht angelegt.")
        // The archive being made.
        XCTAssertEqual(pack("Archiv.zip", .nameTooLong), "„Archiv.zip“ ist hier als Name oder Pfad zu lang. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(
            pack("Archiv 2.zip", .nameTooLong), "„Archiv 2.zip“ ist hier als Name oder Pfad zu lang. Das Archiv wurde nicht angelegt.", "late: with its number")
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
        // Locked while the job ran: the folder is locked, not the archive.
        XCTAssertEqual(
            pack("Archiv.zip", .locked), "Der Ordner, in dem „Archiv.zip“ entstehen sollte, ist gesperrt. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(
            unpack("a.zip", .locked), "Der Ordner, in dem „a.zip“ liegt, ist gesperrt. Darin lässt sich nichts entpacken.")
        XCTAssertEqual(
            pack("Archiv.zip", .gone), "Den Ordner, in dem „Archiv.zip“ entstehen sollte, gibt es nicht mehr. Das Archiv wurde nicht angelegt.")
        // Names with line breaks and bidi characters go through the shared function in every text.
        XCTAssertEqual(pack("A\nb\u{202E}.zip", .gone), "Den Ordner, in dem „A\u{FFFD}b\u{FFFD}.zip“ entstehen sollte, gibt es nicht mehr. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(
            message(.unpack, "a\n.zip", .gone, requested: ["a\n.zip"]), "„a\u{FFFD}.zip“ gibt es nicht mehr.")
        XCTAssertEqual(
            message(.unpack, "a\n.zip", .other(77), requested: ["a\n.zip"]), "Mit „a\u{FFFD}.zip“ ist etwas schiefgegangen (Fehler 77).")
        // Only read: "ändern" would be untrue.
        XCTAssertEqual(unpack("a.zip", .other(EBUSY)), "„a.zip“ wird gerade benutzt und lässt sich jetzt nicht lesen.")
        XCTAssertEqual(unpack("a.zip", .other(EMFILE)), "Es sind zu viele Dateien offen, um „a.zip“ jetzt zu lesen.")

        // An archive to be unpacked.
        XCTAssertEqual(unpack("a.zip", .gone), "„a.zip“ gibt es nicht mehr.")
        XCTAssertEqual(unpack("a.zip", .noPermission), "Dir fehlen die Rechte, um „a.zip“ zu entpacken.")
        XCTAssertEqual(unpack("a.zip", .changed), "„a.zip“ hat sich inzwischen verändert.")
        XCTAssertEqual(unpack("a.zip", .unsupportedKind), "„a.zip“ ist keine gewöhnliche Datei und lässt sich nicht entpacken.")
        XCTAssertEqual(unpack("a.zip", .volumeFull), "Auf dem Laufwerk ist nicht genug Platz, um „a.zip“ zu entpacken.")
        XCTAssertEqual(unpack("a.zip", .tooLargeForVolume), "Eine Datei in „a.zip“ ist zu groß für dieses Laufwerk.")
        XCTAssertEqual(
            unpack("a.zip", .nameTooLong), "„a.zip“ liegt zu tief in Ordnern: Der Pfad zum Entpacken wäre zu lang. Lege das Archiv weiter oben ab.")
        XCTAssertEqual(
            unpack("a.zip", .other(0)),
            "Beim Entpacken von „a.zip“ hat ein anderes Programm etwas verändert, das finderchen dafür angelegt hatte. Von diesem Archiv wurde nichts abgelegt.")
        XCTAssertEqual(
            unpack("a.zip", .other(EIO)), "Beim Lesen oder Schreiben von „a.zip“ ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein.")
        XCTAssertEqual(
            unpack("a.zip", .readOnlyVolume), "Das Laufwerk, auf dem „a.zip“ liegt, kann nur gelesen werden. Dort lässt sich nichts entpacken.")
        // What the archive gives, under the name it would get.
        XCTAssertEqual(unpack("Fotos", .taken), "Für „Fotos“ fand sich kein freier Name. Das Archiv dazu wurde nicht entpackt.")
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

    func testTheQuestionsOfPackingAndUnpackingSayWhatTheItemIs() {
        func ask(_ job: JobKind, _ name: String, _ reason: FileFailure.Reason) -> String {
            DialogContent.failure(FileFailure(url: url(name), reason: reason), during: job).title
        }
        // Something to be packed.
        XCTAssertEqual(ask(.pack, "x.txt", .gone), "„x.txt“ gibt es nicht mehr.")
        XCTAssertEqual(ask(.pack, "x.txt", .noPermission), "Dir fehlen die Rechte, um „x.txt“ zu lesen.")
        XCTAssertEqual(ask(.pack, "x.txt", .changed), "„x.txt“ hat sich inzwischen verändert.")
        XCTAssertEqual(
            ask(.pack, "x.txt", .taken), "„x.txt“ und ein anderes Objekt haben im Archiv denselben Namen. Nur eines passt hinein.")
        XCTAssertEqual(
            ask(.pack, "x.txt", .invalidName),
            "Der Name von „x.txt“ oder das Ziel, auf das es als Link zeigt, lässt sich in einem ZIP-Archiv nicht speichern.")
        XCTAssertEqual(ask(.pack, "x.txt", .unsupportedKind), "„x.txt“ ist von einer Art, die sich nicht packen lässt.")
        XCTAssertEqual(
            ask(.pack, "x.txt", .other(EIO)),
            "Beim Lesen oder Schreiben von „x.txt“ ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein.")
        XCTAssertEqual(ask(.pack, "x.txt", .other(EBUSY)), "„x.txt“ wird gerade benutzt und lässt sich jetzt nicht lesen.")
        XCTAssertEqual(ask(.pack, "x\n.txt", .other(0)), "Mit „x\u{FFFD}.txt“ ist etwas schiefgegangen.")
        // An archive to unpack.
        XCTAssertEqual(ask(.unpack, "a.zip", .gone), "„a.zip“ gibt es nicht mehr.")
        XCTAssertEqual(ask(.unpack, "a.zip", .noPermission), "Dir fehlen die Rechte, um „a.zip“ zu entpacken.")
        XCTAssertEqual(ask(.unpack, "a.zip", .unsupportedKind), "„a.zip“ ist keine gewöhnliche Datei und lässt sich nicht entpacken.")
        XCTAssertEqual(
            ask(.unpack, "a.zip", .other(EIO)),
            "Beim Lesen oder Schreiben von „a.zip“ ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein.")
        XCTAssertEqual(ask(.unpack, "a.zip", .other(EMFILE)), "Es sind zu viele Dateien offen, um „a.zip“ jetzt zu lesen.")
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
        XCTAssertEqual(Strings.undone(.unpack(2)), "Entpacken von 2 Archiven rückgängig gemacht. An den Archiven wurde nichts geändert.")
        XCTAssertEqual(Strings.undone(.unpack(1)), "Entpacken von 1 Archiv rückgängig gemacht. Am Archiv wurde nichts geändert.")
        XCTAssertEqual(Strings.undoRefused(.pack(3), partly: false), "Das Packen von 3 Objekten ließ sich nicht rückgängig machen.")
        XCTAssertEqual(Strings.undoRefused(.unpack(2), partly: true), "Das Entpacken von 2 Archiven ließ sich nur zum Teil rückgängig machen.")
    }

    // MARK: - The menus

    func testTheFileMenuHasBothCommandsBetweenCopyPathAndTheTrashAndNoKey() {
        let file = MainMenu.build().items.first { $0.submenu?.title == Strings.fileMenu }?.submenu
        let titles = file?.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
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
        waitUntil { s.selected == ["Bericht.zip"] }
        XCTAssertEqual(s.selected, ["Bericht.zip"])
        XCTAssertEqual(s.message, "„Bericht.pdf“ in „Bericht.zip“ gepackt. ⌘Z entfernt das Archiv wieder.")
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
        waitUntil { s.selected == ["Archiv.zip"] }
        XCTAssertEqual(s.selected, ["Archiv.zip"])
        XCTAssertEqual(s.message, "2 Objekte in „Archiv.zip“ gepackt. ⌘Z entfernt das Archiv wieder.")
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

    func testAFolderIsPackedWithItsContentAndNamedAfterItself() throws {
        let s = try setup(files: ["dir/in.txt", "andere.txt"])
        s.select(["dir"])
        XCTAssertTrue(perform(packItem, in: s))
        s.idle()
        XCTAssertEqual(s.names(), ["andere.txt", "dir", "dir.zip"])
        XCTAssertEqual(try s.entries("dir.zip"), ["dir", "dir/in.txt"])
        waitUntil { s.selected == ["dir.zip"] }
        XCTAssertEqual(s.message, "„dir“ in „dir.zip“ gepackt. ⌘Z entfernt das Archiv wieder.")
    }

    func testTheFilterOfTheClickGivesWayForTheResult() throws {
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

    /// The selection of the click goes by the new name of an item that was being renamed, so that the result is still
    /// selected when the list shows the new name (staging the rename's own selection through the window is not
    /// possible without a real field).
    func testTheSelectionOfTheClickFollowsARenameThatWasOpen() {
        var hit = file("x.txt")
        hit.location = "sub"
        var renamed = hit
        renamed.name = "neu.txt"
        XCTAssertEqual(
            BrowserWindowController.selection(["sub/x.txt", "y.txt"], after: [hit], became: [renamed]), ["sub/neu.txt", "y.txt"])
        XCTAssertEqual(
            BrowserWindowController.selection(["y.txt"], after: [file("x.txt")], became: [{ var item = file("x.txt"); item.name = "neu.txt"; return item }()]),
            ["y.txt"], "a row that was not chosen stays out")
        XCTAssertEqual(BrowserWindowController.selection(["x.txt"], after: [file("x.txt")], became: [file("x.txt")]), ["x.txt"])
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
        waitUntil { s.selected == ["Fotos"] }
        XCTAssertEqual(s.selected, ["Fotos"])
        XCTAssertEqual(s.message, "„Fotos“ entpackt. ⌘Z entfernt es wieder.")
        let undo = undoItem
        XCTAssertTrue(isOn(undo, in: s))
        XCTAssertEqual(undo.title, "Entpacken von 1 Archiv rückgängig")
        XCTAssertTrue(perform(undo, in: s))
        s.idle()
        XCTAssertEqual(s.trashed, ["Fotos"])
        XCTAssertEqual(s.names(), ["Fotos.zip", "z.zip"], "the archive itself is still there")
        XCTAssertEqual(s.message, "Entpacken von 1 Archiv rückgängig gemacht. Am Archiv wurde nichts geändert.")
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
        waitUntil { s.selected == ["A.txt", "B.txt", "C.txt"] }
        XCTAssertEqual(s.selected, ["A.txt", "B.txt", "C.txt"])
        XCTAssertEqual(s.message, "3 Archive entpackt. ⌘Z entfernt die Ergebnisse wieder.")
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
            ("raus.zip", [.file("../x")], "Der Eintrag „../x“ hat einen Pfad, den finderchen aus Sicherheitsgründen nicht entpackt."),
            (
                "link.zip", [.link("l", to: "/tmp"), .file("l/x")],
                "Der Eintrag „l/x“ läge hinter einem Link des Archivs. Dorthin schreibt finderchen nicht."
            ),
            (
                "gleich.zip", [.file("A.txt"), .file("a.txt")],
                "Die Einträge „A.txt“ und „a.txt“ unterscheiden sich nur in der Schreibweise. Auf den meisten Laufwerken wären sie ein und dasselbe."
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
            "„Brief.txt“ entpackt. ⌘Z entfernt es wieder. „enc.zip“ ist verschlüsselt und wird mit dem Standardprogramm geöffnet. 2 Archive wurden nicht entpackt: „bad.zip“ und „leer.zip“.")
        XCTAssertEqual(s.dialogs.shown.count, 1, "one sheet, not one per archive")
        XCTAssertEqual(s.dialogs.shown.first?.content.title, "2 Archive wurden nicht entpackt.")
        XCTAssertEqual(
            s.dialogs.shown.first?.content.detail,
            "„bad.zip“: Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv.\n„leer.zip“: Es enthält nichts.\nEntpackt wurde: „Brief.txt“.")
        waitUntil { s.selected == ["Brief.txt"] }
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
        XCTAssertEqual(s.message, "2 Objekte in „Archiv.zip“ gepackt. ⌘Z entfernt das Archiv wieder. Das Archiv liegt in „b“.")
        XCTAssertEqual(s.selected, before, "as after a copy in a search: the hits stay chosen")
        // Unpacking: each result beside its archive.
        s.select(["b/x.zip", "c/xx.zip"])
        XCTAssertTrue(isOn(unpackItem, in: s))
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertEqual(s.names("b"), ["Archiv.zip", "Inhalt.txt", "x.zip", "x1.txt", "x2.txt"])
        XCTAssertEqual(s.names("c"), ["Zwei.txt", "x3.txt", "xx.zip"])
        XCTAssertEqual(
            s.message, "2 Archive entpackt. ⌘Z entfernt die Ergebnisse wieder. Die Ergebnisse liegen neben ihren Archiven.")
        XCTAssertEqual(s.selected, ["b/x.zip", "c/xx.zip"])
        // One archive alone.
        try FileManager.default.removeItem(at: s.url("b/Inhalt.txt"))
        s.select(["b/x.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        XCTAssertTrue(s.message?.hasSuffix(" Das Ergebnis liegt neben dem Archiv.") ?? false, s.message ?? "nil")
        XCTAssertEqual(s.beeps.count, 0)
    }

    func testTheSmallTextsOfTheEndsAreTrueAndInTheRightPlace() {
        // Where the result lies comes right after what was done, not after what was skipped or refused.
        var outcome = OperationOutcome()
        outcome.placed = [url("b/Archiv.zip")]
        outcome.undo = [.trashCreated(url("b/Archiv.zip"), stamp: stamp())]
        outcome.packedCount = 2
        outcome.skipped = [url("b/x")]
        var end = JobEnd(.pack, requested: ["b/x", "b/y", "b/z"].map(url), outcome: outcome, lies: Strings.packedLies(in: url("b")))
        XCTAssertEqual(
            end.status,
            "2 Objekte in „Archiv.zip“ gepackt. ⌘Z entfernt das Archiv wieder. Das Archiv liegt in „b“. „x“ wurde übersprungen und ist nicht im Archiv.")
        XCTAssertEqual(Strings.unpackedLie(count: 1), "Das Ergebnis liegt neben dem Archiv.")
        XCTAssertEqual(Strings.unpackedLie(count: 2), "Die Ergebnisse liegen neben ihren Archiven.")
        // Four refused: "weitere" counts one as "weiteres".
        let names = ["a.zip", "b.zip", "c.zip", "d.zip"]
        end = unpackEnd(names, refused: names.map { refusal($0, .damaged) })
        XCTAssertTrue(end.sheet?.detail?.contains("\nUnd 1 weiteres.") ?? false)
        XCTAssertTrue(end.status?.hasSuffix("„a.zip“, „b.zip“, „c.zip“ und 1 weiteres.") ?? false, end.status ?? "nil")
        end = packEnd(["a"], archive: "a.zip", leftovers: [".f-a", ".f-b", ".f-c", ".f-d"])
        XCTAssertTrue(end.status?.contains("„.f-c“ in „ort“ und 1 weiterer. Sie können") ?? false, end.status ?? "nil")
        // A failed packing says once that no archive was made, and lists what was skipped in the detail.
        outcome = OperationOutcome()
        outcome.skipped = [url("a"), url("b")]
        outcome.failure = FileFailure(url: url("Archiv.zip"), reason: .volumeFull)
        end = JobEnd(.pack, requested: [url("a"), url("b"), url("c")], outcome: outcome)
        XCTAssertEqual(end.sheet?.title, "Auf dem Laufwerk ist nicht genug Platz für „Archiv.zip“. Das Archiv wurde nicht angelegt.")
        XCTAssertEqual(end.sheet?.detail, "Übersprungen: „a“ und „b“.")
        // The archive named in the title is not said again as "not unpacked".
        end = unpackEnd(["a.zip"], notUnpacked: ["a.zip"], failure: FileFailure(url: url("a.zip"), reason: .volumeFull))
        XCTAssertNil(end.sheet?.detail)
        XCTAssertEqual(end.status, "Nicht entpackt: „a.zip“.")
    }

    // MARK: - The real job through the window

    /// Holds every job of the center before it looks at anything, until `release` is called.
    private final class Hold: @unchecked Sendable {
        let gate = DispatchSemaphore(value: 0)
        func release() { gate.signal() }
    }

    private func hold(_ s: Setup) -> Hold {
        let hold = Hold()
        s.services.operations.hooks.beforePrepare = { _ in hold.gate.wait() }
        addTeardownBlock { hold.release() }
        return hold
    }

    func testOneUnpackedOneRefusedAndTwoNotReachedAreOneReportFromTheRealJob() throws {
        let s = try setup(archives: [
            "a.zip": [.file("A.txt")], "c.zip": [.link("l", to: "A.txt"), .file("C.txt")], "d.zip": [.file("D.txt")],
        ])
        try Data("kein ZIP".utf8).write(to: s.url("b.zip"))
        s.window.reload()
        waitUntil { s.window.list.items.count == 4 }
        // A volume that cannot make links in the middle of the job ends it with an error, which is no refusal.
        s.services.operations.hooks.archives.makeLink = { _, _, _ in
            errno = EIO
            return -1
        }
        s.select(["a.zip", "b.zip", "c.zip", "d.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { s.dialogs.shown.count == 1 }
        s.idle()
        XCTAssertEqual(s.names(), ["A.txt", "a.zip", "b.zip", "c.zip", "d.zip"])
        XCTAssertEqual(
            s.message,
            "„A.txt“ entpackt. ⌘Z entfernt es wieder. „b.zip“ wurde nicht entpackt. Nicht entpackt: „c.zip“ und „d.zip“.")
        let sheet = try XCTUnwrap(s.dialogs.shown.first?.content)
        XCTAssertEqual(
            sheet.title, "Beim Lesen oder Schreiben von „c.zip“ ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein.")
        XCTAssertEqual(
            sheet.detail,
            "Außerdem nicht entpackt:\n„b.zip“: Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv.\nEntpackt wurde: „A.txt“.\nNicht entpackt: „d.zip“.")
    }

    func testACancelWithNothingDoneIsSilentAsForACopyAndOtherwiseSaysWhatWasDone() throws {
        let s = try setup(archives: ["a.zip": [.file("A.txt")], "b.zip": [.file("B.txt")], "z.zip": [.file("Z.txt")]])
        for name in ["b.zip", "z.zip"] {
            XCTAssertEqual(chmod(s.url(name).path, 0), 0)
            addTeardownBlock { chmod(s.url(name).path, 0o644) }
        }
        // Alone: the question is the only thing there is, and the cancel ends without a word.
        s.select(["z.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.cancel)
        s.idle()
        XCTAssertEqual(s.names(), ["a.zip", "b.zip", "z.zip"])
        XCTAssertNil(s.message, "a cancel that left nothing to tell is silent")
        XCTAssertEqual(s.dialogs.shown.count, 1, "the question only")
        // Several: the archives are looked at before any is unpacked, so a cancel at the question of the second one
        // has unpacked none, and ends as silent as before.
        s.select(["a.zip", "b.zip", "z.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.cancel)
        s.idle()
        XCTAssertNil(s.message)
        XCTAssertEqual(s.names(), ["a.zip", "b.zip", "z.zip"])
        XCTAssertEqual(s.dialogs.shown.count, 2, "no sheet for a cancel")
        XCTAssertTrue(s.opened.urls.isEmpty)
    }

    func testTheFinderNotesStayOutAndThePackCountsWhatReallyLiesInTheArchive() throws {
        let s = try setup(files: ["a.txt", ".DS_Store"])
        s.window.model.showHidden = true
        waitUntil { s.window.list.items.count == 2 }
        s.select([".DS_Store", "a.txt"])
        XCTAssertTrue(perform(packItem, in: s))
        s.idle()
        XCTAssertEqual(try s.entries("a.zip"), ["a.txt"])
        XCTAssertEqual(s.message, "1 Objekt in „a.zip“ gepackt. ⌘Z entfernt das Archiv wieder.")
        let undo = undoItem
        XCTAssertTrue(isOn(undo, in: s))
        XCTAssertEqual(undo.title, "Packen von 1 Objekt rückgängig")
        XCTAssertTrue(perform(undo, in: s))
        s.idle()
        XCTAssertEqual(s.message, "Packen von 1 Objekt rückgängig gemacht.")
        // Chosen alone, they are no archive and the text says why.
        waitUntil { s.window.list.items.count == 2 }
        s.select([".DS_Store"])
        XCTAssertTrue(perform(packItem, in: s))
        s.idle()
        XCTAssertEqual(s.message, "Es wurde kein Archiv angelegt: „.DS_Store“ packt finderchen nicht mit.")
        XCTAssertEqual(s.names(), [".DS_Store", "a.txt"])
        XCTAssertEqual(s.dialogs.shown.count, 0)
    }

    func testAnArchiveThatCannotBePlacedIsTheArchiveBeingMadeEvenWhenItsNameIsThatOfASource() throws {
        let s = try setup(files: ["a.txt"])
        try Data("alt".utf8).write(to: s.url("a.zip"))
        s.window.reload()
        waitUntil { s.window.list.items.count == 2 }
        let folder = s.folder
        // The folder loses its rights between the writing and the placing.
        s.services.operations.hooks.archives.beforeTakingName = { _ in chmod(folder.path, 0o555) }
        addTeardownBlock { chmod(folder.path, 0o755) }
        s.select(["a.zip"])
        XCTAssertTrue(perform(packItem, in: s))
        waitUntil { s.dialogs.shown.count == 1 }
        s.idle()
        let title = try XCTUnwrap(s.dialogs.shown.first?.content.title)
        XCTAssertTrue(title.hasSuffix("anzulegen. Das Archiv wurde nicht angelegt."), title)
        XCTAssertFalse(title.contains("zu lesen"), title)
    }

    // MARK: - What happens when the end comes

    func testTheResultIsNotSelectedWhenTheUserChoseSomethingElseMeanwhile() throws {
        let s = try setup(files: ["x.txt", "y.txt"])
        let gate = hold(s)
        s.select(["x.txt"])
        XCTAssertTrue(perform(packItem, in: s))
        waitUntil { !s.services.operations.jobs.isEmpty }
        s.select(["y.txt"])
        gate.release()
        s.idle()
        waitUntil { s.names().contains("x.zip") }
        waitUntil { s.window.list.items.contains { $0.key == "x.zip" } }
        XCTAssertEqual(s.selected, ["y.txt"])
    }

    func testAFilterTypedAfterTheClickStaysAndTheResultIsNotSelected() throws {
        let s = try setup(files: ["x.txt", "y.txt"])
        let gate = hold(s)
        s.select(["x.txt"])
        XCTAssertTrue(perform(packItem, in: s))
        waitUntil { !s.services.operations.jobs.isEmpty }
        s.window.model.filter = "x."
        waitUntil { s.window.list.items.map(\.key) == ["x.txt"] }
        s.select(["x.txt"])
        gate.release()
        s.idle()
        waitUntil { s.names().contains("x.zip") }
        waitUntil { s.window.list.items.map(\.key) == ["x.txt", "x.zip"] }
        XCTAssertEqual(s.window.model.filter, "x.", "the user is typing: it is not taken away")
        XCTAssertEqual(s.selected, ["x.txt"])
    }

    func testTheResultIsNotSelectedInAnotherFolder() throws {
        let s = try setup(files: ["x.txt"])
        let other = try s.scratch.folder("b")
        let gate = hold(s)
        s.select(["x.txt"])
        XCTAssertTrue(perform(packItem, in: s))
        waitUntil { !s.services.operations.jobs.isEmpty }
        s.window.go(to: other)
        s.window.waitForRows(of: other)
        gate.release()
        s.idle()
        waitUntil { s.names().contains("x.zip") }
        XCTAssertEqual(s.selected, [])
        XCTAssertTrue(s.window.model.folder.isSamePlace(as: other))
        XCTAssertFalse(s.window.model.hasSelectionWish, "no wish for the result waits in the other folder")
    }

    func testTheDefaultProgramGetsTheArchiveAlsoWhenTheWindowIsClosed() throws {
        let s = try setup(archives: ["e.zip": [TestZip.Entry(name: "x", flags: 1)]])
        let gate = hold(s)
        s.select(["e.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { !s.services.operations.jobs.isEmpty }
        s.window.window?.close()
        XCTAssertTrue(s.window.isClosed)
        gate.release()
        waitUntil { s.opened.urls == [s.url("e.zip")] }
        XCTAssertEqual(s.names(), ["e.zip"])
    }

    // MARK: - Many archives for the default program

    private func manyEncrypted(_ count: Int) throws -> (Setup, [String]) {
        var archives: [String: [TestZip.Entry]] = [:]
        let names = (1...count).map { "e\($0).zip" }
        for name in names { archives[name] = [TestZip.Entry(name: "x", flags: 1)] }
        let s = try setup(archives: archives)
        waitUntil { s.window.list.items.count == count }
        return (s, names)
    }

    func testTenArchivesOpenWithoutAQuestionAndMoreAskLikeFiles() throws {
        let (s, names) = try manyEncrypted(11)
        var asked: [Int] = []
        s.window.confirmOpeningArchives = { count, answer in
            asked.append(count)
            answer(false)
        }
        s.select(Set(names.prefix(10)))
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        waitUntil { s.opened.urls.count == 10 }
        XCTAssertEqual(asked, [], "ten are not asked about")
        // Eleven: the same question as for files; "no" opens none of them.
        s.opened.urls.removeAll()
        s.select(Set(names))
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { s.message?.hasPrefix("11 Archive wurden auf deinen Wunsch nicht geöffnet") ?? false }
        XCTAssertEqual(asked, [11])
        XCTAssertTrue(s.opened.urls.isEmpty)
        XCTAssertEqual(s.names().count, 11, "nothing was written")
        // And yes opens each once.
        s.window.confirmOpeningArchives = { _, answer in answer(true) }
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { s.opened.urls.count == 11 }
        XCTAssertEqual(Set(s.opened.urls), Set(names.map(s.url)))
        XCTAssertEqual(
            s.message,
            "„e1.zip“, „e2.zip“, „e3.zip“ und 8 weitere werden mit dem Standardprogramm geöffnet: finderchen kann sie nicht entpacken (verschlüsselt oder mit einem anderen Verfahren gepackt).")
    }

    func testAnArchiveThatIsAnotherFileByTheEndIsNotOpened() throws {
        let s = try setup(archives: ["e.zip": [TestZip.Entry(name: "x", flags: 1)], "f.zip": [TestZip.Entry(name: "x", flags: 1)]])
        let gate = hold(s)
        s.select(["e.zip", "f.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { !s.services.operations.jobs.isEmpty }
        // Another file takes the place of "e.zip" while the job waits.
        try FileManager.default.removeItem(at: s.url("e.zip"))
        try TestZip.bytes([TestZip.Entry(name: "x", flags: 1)]).write(to: s.url("e.zip"))
        gate.release()
        s.idle()
        waitUntil { s.opened.urls == [s.url("f.zip")] }
        XCTAssertEqual(
            s.message,
            "„f.zip“ ist verschlüsselt und wird mit dem Standardprogramm geöffnet. „e.zip“ hat sich inzwischen verändert und wird deshalb nicht geöffnet. Entpackt wurde es nicht: Es war verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann.")
    }

    // MARK: - Round 2

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
        var current: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    func testACancelInTheSecondOfThreeArchivesSaysWhatWasDoneAndWhatWasNot() throws {
        let s = try setup(archives: ["a.zip": [.file("A.txt")], "b.zip": [.file("B.txt")], "c.zip": [.file("C.txt")]])
        let counter = Count()
        let inSecond = Count()
        let go = DispatchSemaphore(value: 0)
        addTeardownBlock { go.signal() }
        // Held at the first item made once the first archive is placed: that is in the second one, while the job runs.
        let placedByFirst = s.url("A.txt").path
        s.services.operations.hooks.archives.afterItem = {
            if FileManager.default.fileExists(atPath: placedByFirst), counter.next() == 1 {
                _ = inSecond.next()
                go.wait()
            }
        }
        s.select(["a.zip", "b.zip", "c.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { inSecond.current > 0 }
        let id = try XCTUnwrap(s.services.operations.jobs.first?.id)
        s.services.operations.cancel(id)
        go.signal()
        s.idle()
        XCTAssertEqual(
            s.message,
            "Abgebrochen. Bis dahin: „A.txt“ entpackt. ⌘Z entfernt es wieder. Nicht entpackt: „b.zip“ und „c.zip“.")
        XCTAssertEqual(s.names(), ["A.txt", "a.zip", "b.zip", "c.zip"], "the second was taken back, the third never started")
        XCTAssertTrue(s.dialogs.shown.isEmpty, "no sheet for a cancel")
    }

    func testElevenArchivesAreNotOpenedWhenTheWindowIsClosedAndNobodyIsAsked() throws {
        let (s, names) = try manyEncrypted(11)
        var asked = 0
        s.window.confirmOpeningArchives = { _, _ in asked += 1 }
        let gate = hold(s)
        s.select(Set(names))
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { !s.services.operations.jobs.isEmpty }
        s.window.window?.close()
        XCTAssertTrue(s.window.isClosed)
        gate.release()
        s.idle()
        XCTAssertEqual(asked, 0, "a closed window asks nobody")
        XCTAssertTrue(s.opened.urls.isEmpty)
        waitUntil { !s.manager.lostMessages.isEmpty }
        XCTAssertTrue(
            s.manager.lostMessages.first?.hasPrefix("11 Archive wurden nicht geöffnet, weil das Fenster geschlossen wurde") ?? false,
            s.manager.lostMessages.first ?? "nil")
        XCTAssertEqual(s.names().count, 11)
    }

    func testAWindowThatClosesWhileTheQuestionIsOpenEndsTheJobOnceAndOpensNothing() throws {
        let (s, names) = try manyEncrypted(11)
        var answer: ((Bool) -> Void)?
        s.window.confirmOpeningArchives = { _, reply in answer = reply }
        s.select(Set(names))
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { answer != nil }
        s.window.window?.close()
        // The job ends because the closing answers the question; a late answer changes nothing and does not crash.
        s.idle()
        answer?(true)
        s.idle()
        XCTAssertTrue(s.opened.urls.isEmpty)
        waitUntil { !s.manager.lostMessages.isEmpty }
        XCTAssertTrue(
            s.manager.lostMessages.first?.hasPrefix("11 Archive wurden nicht geöffnet, weil das Fenster geschlossen wurde") ?? false,
            s.manager.lostMessages.first ?? "nil")
    }

    func testTheTextsOfArchivesThatAreNotOpenedSayWhyTheyAreNotUnpackedEither() {
        let why = " Entpackt wurde es nicht: Es ist verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann."
        let whyMany = " Entpackt wurden sie nicht: Sie sind verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann."
        let was = " Entpackt wurde es nicht: Es war verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann."
        let wereMany = " Entpackt wurden sie nicht: Sie waren verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann."
        XCTAssertEqual(
            Strings.notOpenedWindowClosed([url("a.zip")]), "„a.zip“ wurde nicht geöffnet, weil das Fenster geschlossen wurde." + why)
        XCTAssertEqual(
            Strings.notOpenedWindowClosed([url("a.zip"), url("b.zip")]),
            "2 Archive wurden nicht geöffnet, weil das Fenster geschlossen wurde: „a.zip“ und „b.zip“." + whyMany)
        XCTAssertEqual(Strings.notOpenedDeclined([url("a.zip")]), "„a.zip“ wurde auf deinen Wunsch nicht geöffnet." + why)
        XCTAssertEqual(
            Strings.notOpenedChanged([url("a.zip")]),
            "„a.zip“ hat sich inzwischen verändert und wird deshalb nicht geöffnet." + was)
        XCTAssertEqual(Strings.notOpenedChanged([url("a.zip")]), "„a.zip“ hat sich inzwischen verändert und wird deshalb nicht geöffnet." + was)
        XCTAssertEqual(
            Strings.notOpenedChanged([url("a.zip"), url("b.zip")]),
            "2 Archive haben sich inzwischen verändert und werden deshalb nicht geöffnet: „a.zip“ und „b.zip“." + wereMany)
        XCTAssertEqual(
            Strings.notOpenedDeclined([url("a.zip"), url("b.zip")]),
            "2 Archive wurden auf deinen Wunsch nicht geöffnet: „a.zip“ und „b.zip“." + whyMany)
        let end = JobEnd(.unpack, requested: [url("a.zip")], outcome: unpackEndOutcome(refused: [refusal("a.zip", .encrypted)]),
                         opening: ArchiveOpening(closed: [url("a.zip")]))
        XCTAssertEqual(end.status, "„a.zip“ wurde nicht geöffnet, weil das Fenster geschlossen wurde." + why)
        XCTAssertTrue(end.stays)
        // The volume name goes through the same function as every other name; the default of a source says path too.
        XCTAssertEqual(
            message(.unpack, "a.zip", .ejecting("St\nick"), requested: ["a.zip"]), "„St\u{FFFD}ick“ wird gerade ausgeworfen.")
        XCTAssertEqual(
            DialogContent.failure(FileFailure(url: url("x.txt"), reason: .nameTooLong), during: .pack).title,
            "„x.txt“ ist hier als Name oder Pfad zu lang.")
    }

    private func message(_ kind: JobKind, _ name: String, _ reason: FileFailure.Reason, requested: [String]) -> String? {
        var outcome = OperationOutcome()
        outcome.failure = FileFailure(url: url(name), reason: reason)
        return JobEnd(kind, requested: requested.map(url), outcome: outcome).sheet?.title
    }

    func testAnArchiveIsTheSameFileByInodeSizeAndDateAndAnUnknownInodeLeavesSizeAndDate() throws {
        let scratch = try Scratch()
        let path = try scratch.file("a.zip", size: 5).path
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        func same(_ id: UInt64? = nil, size: Int64? = 5, date: Date? = nil) -> Bool {
            ArchiveIdentity.isStillThere(
                path, as: ArchiveIdentity(fileID: id ?? UInt64(info.st_ino), size: size, modified: date ?? modified))
        }
        XCTAssertTrue(same())
        XCTAssertFalse(same(UInt64(info.st_ino) + 1), "another inode")
        XCTAssertFalse(same(size: 6), "another size")
        XCTAssertFalse(same(date: modified.addingTimeInterval(2)), "another date")
        XCTAssertTrue(same(0), "an unknown inode: size and date decide")
        XCTAssertFalse(same(0, size: 6))
        XCTAssertFalse(ArchiveIdentity.isStillThere(path + "x", as: ArchiveIdentity(fileID: 0, size: 5, modified: modified)))
        XCTAssertFalse(ArchiveIdentity.isStillThere(path, as: nil))
    }

    func testTheFilesOfTheArchivesAreLookedAtOffTheMainThread() throws {
        let s = try setup(archives: ["e.zip": [TestZip.Entry(name: "x", flags: 1)]])
        final class Threads: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var onMain: [Bool] = []
            func add(_ value: Bool) {
                lock.lock()
                onMain.append(value)
                lock.unlock()
            }
        }
        let threads = Threads()
        ArchiveIdentity.onLook = { threads.add(Thread.isMainThread) }
        addTeardownBlock { ArchiveIdentity.onLook = nil }
        s.select(["e.zip"])
        XCTAssertTrue(perform(unpackItem, in: s))
        s.idle()
        waitUntil { s.opened.urls.count == 1 }
        XCTAssertEqual(threads.onMain, [false])
    }

    func testAFilterThatIsGoneAtTheEndLetsTheResultBeSelected() throws {
        let s = try setup(files: ["x.txt", "y.txt"])
        s.window.model.filter = "x."
        waitUntil { s.window.list.items.map(\.key) == ["x.txt"] }
        let gate = hold(s)
        s.select(["x.txt"])
        XCTAssertTrue(perform(packItem, in: s))
        waitUntil { !s.services.operations.jobs.isEmpty }
        s.window.model.filter = ""
        waitUntil { s.window.list.items.count == 2 }
        s.select(["x.txt"])
        gate.release()
        s.idle()
        waitUntil { s.selected == ["x.zip"] }
        XCTAssertEqual(s.window.model.filter, "")
    }

    func testAnArchiveReplacedWhileTheQuestionIsOpenIsNotOpened() throws {
        let (s, names) = try manyEncrypted(11)
        var answer: ((Bool) -> Void)?
        s.window.confirmOpeningArchives = { _, reply in answer = reply }
        s.select(Set(names))
        XCTAssertTrue(perform(unpackItem, in: s))
        waitUntil { answer != nil }
        try FileManager.default.removeItem(at: s.url("e5.zip"))
        try TestZip.bytes([TestZip.Entry(name: "x", flags: 1)]).write(to: s.url("e5.zip"))
        answer?(true)
        waitUntil { s.opened.urls.count == 10 }
        s.idle()
        XCTAssertFalse(s.opened.urls.contains(s.url("e5.zip")))
        XCTAssertTrue(
            s.message?.contains("„e5.zip“ hat sich inzwischen verändert und wird deshalb nicht geöffnet.") ?? false, s.message ?? "nil")
    }

    func testTheVolumeNameOfTheEjectRefusalIsOneShortLine() {
        XCTAssertEqual(Strings.volumeInUse("St\nick", by: .packing), "„St\u{FFFD}ick“ wird noch zum Packen benutzt.")
    }
}
