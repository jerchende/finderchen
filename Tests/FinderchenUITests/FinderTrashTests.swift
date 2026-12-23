import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// "In den Papierkorb" for items the user has no rights for: finderchen tries itself, then asks the (fake) Finder
/// for what was refused, without a question of its own, and says per item what is true.
@MainActor
final class FinderTrashTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let folder: URL
        let finder: FakeFinder

        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
        var message: String? { window.list.statusBar.messageText }
    }

    /// A window on folder "a" with `open` files that may go and `closed` folders the user may not change (mode
    /// 0555): such a folder cannot leave "a", as an app of another owner cannot leave the programs folder. Opened again
    /// when the test ends.
    private func setup(open: [String] = [], closed: [String], reply: FinderReply, moves: Bool) throws -> Setup {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        for name in open { try scratch.file("a/" + name, size: 3) }
        for name in closed {
            let item = try scratch.file("a/\(name)/Contents", size: 3).deletingLastPathComponent()
            XCTAssertEqual(chmod(item.path, 0o555), 0)
            addTeardownBlock { chmod(item.path, 0o755) }
        }
        let finder = FakeFinder(reply: reply, into: moves ? try scratch.folder("finder-trash") : nil)
        let services = try testServices(scratch, finder: finder)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: folder)
        window.waitForRows(of: folder)
        return Setup(scratch: scratch, services: services, manager: manager, window: window, folder: folder, finder: finder)
    }

    private func trash(_ names: [String], _ s: Setup) {
        s.window.list.showSelection(Set(names))
        s.window.moveToTrash(nil)
        waitUntil { s.services.isSettled && s.message != nil }
    }

    func testTheFinderTrashesWhatWasRefusedAndTheMessageSaysThatUndoCannotBringItBack() throws {
        let s = try setup(closed: ["Root.app", "Zwei.app"], reply: .done, moves: true)

        trash(["Root.app", "Zwei.app"], s)

        XCTAssertEqual(s.finder.requests.map { $0.map(\.lastPathComponent) }, [["Root.app", "Zwei.app"]], "one request")
        XCTAssertTrue(s.services.recorded.shown.isEmpty, "no question of our own")
        XCTAssertFalse(s.exists("Root.app") || s.exists("Zwei.app"))
        XCTAssertEqual(s.message, "2 Objekte in den Papierkorb gelegt. ⌘Z holt sie nicht zurück, dafür fehlen dir die Rechte.")
        XCTAssertNil(s.services.operations.undoAction, "no step for ⌘Z")
    }

    func testAMixedJobKeepsTheUndoOfWhatFinderchenTrashedItself() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let s = try setup(open: ["mein.txt"], closed: ["Root.app"], reply: .done, moves: true)

        trash(["mein.txt", "Root.app"], s)

        XCTAssertEqual(s.finder.requests.map { $0.map(\.lastPathComponent) }, [["Root.app"]], "only what was refused")
        XCTAssertTrue(s.services.recorded.shown.isEmpty)
        XCTAssertEqual(
            s.message,
            "„mein.txt“ in den Papierkorb gelegt. ⌘Z holt es zurück. Dazu „Root.app“ mit deiner Freigabe; das holt ⌘Z nicht zurück.")
        XCTAssertEqual(s.services.operations.undoAction, .trash(1))
        s.window.undoOperation(nil)
        waitUntil { s.services.isSettled && s.exists("mein.txt") }
        XCTAssertFalse(s.exists("Root.app"))
    }

    func testACancelledReleaseLeavesTheItemAndSaysWhy() throws {
        let s = try setup(closed: ["Root.app"], reply: .cancelled, moves: false)
        trash(["Root.app"], s)
        XCTAssertTrue(s.exists("Root.app"))
        XCTAssertTrue(s.services.recorded.shown.isEmpty, "no failure dialog")
        XCTAssertEqual(s.message, "„Root.app“ wurde nicht gelöscht, weil die Freigabe abgebrochen wurde.")
        XCTAssertEqual(s.window.list.selectedItems.map(\.name), ["Root.app"], "what stayed is selected again")
    }

    func testWithoutThePermissionToControlTheFinderTheMessageSaysWhereToAllowIt() throws {
        let s = try setup(closed: ["Root.app"], reply: .notAllowed, moves: false)
        trash(["Root.app"], s)
        XCTAssertTrue(s.exists("Root.app"))
        XCTAssertTrue(s.services.recorded.shown.isEmpty)
        XCTAssertEqual(
            s.message,
            "„Root.app“ wurde nicht gelöscht: Dir fehlen die Rechte, und finderchen darf den Finder nicht darum bitten. "
                + "Erlauben kannst du es in den Systemeinstellungen unter „Datenschutz & Sicherheit“ → „Automation“ → „finderchen“ → „Finder“. "
                + "Steht finderchen dort nicht, beende es und starte es neu.")
    }

    func testWhenTheFinderFailsTooTheMessageSaysSoWithItsReason() throws {
        let s = try setup(closed: ["Root.app", "Zwei.app"], reply: .failed(code: -10000, text: "Das Objekt ist geschützt."), moves: false)
        trash(["Root.app", "Zwei.app"], s)
        XCTAssertTrue(s.exists("Root.app") && s.exists("Zwei.app"))
        XCTAssertTrue(s.services.recorded.shown.isEmpty)
        XCTAssertEqual(
            s.message,
            "„Root.app“ und „Zwei.app“ wurden nicht gelöscht: Dir fehlen die Rechte, und auch der Finder konnte sie nicht in den Papierkorb legen. "
                + "Der Finder sagt: „Das Objekt ist geschützt.“")
    }

    func testAMessageThatNamesWhatStayedStaysUntilTheNextAction() {
        let urls = [URL(fileURLWithPath: "/demo/Root.app")]
        func end(_ handOver: FinderHandOver, trashed: [URL] = []) -> JobEnd {
            var outcome = OperationOutcome()
            outcome.trashed = trashed
            outcome.finder = handOver
            return JobEnd(.trash, requested: urls, outcome: outcome)
        }
        XCTAssertFalse(end(FinderHandOver(reply: .done, trashed: urls)).stays, "all went")
        XCTAssertTrue(end(FinderHandOver(reply: .cancelled, stayed: urls)).stays)
        XCTAssertTrue(end(FinderHandOver(reply: nil, stayed: urls)).stays)
        XCTAssertTrue(end(FinderHandOver(changed: urls)).stays)
        XCTAssertTrue(end(FinderHandOver(reply: .done, replaced: urls)).stays)
    }

    func testEveryOutcomeHasItsText() {
        let one = [URL(fileURLWithPath: "/demo/Root.app")]
        let four = ["a", "b", "c", "d"].map { URL(fileURLWithPath: "/demo/" + $0) }
        func status(_ handOver: FinderHandOver, cancelled: Bool = false) -> String? {
            var outcome = OperationOutcome()
            outcome.finder = handOver
            outcome.isCancelled = cancelled
            return JobEnd(.trash, requested: one, outcome: outcome).status
        }
        XCTAssertEqual(status(FinderHandOver(reply: .done, trashed: one)), "„Root.app“ in den Papierkorb gelegt. ⌘Z holt es nicht zurück, dafür fehlen dir die Rechte.")
        XCTAssertEqual(
            status(FinderHandOver(reply: .done, stayed: one)),
            "„Root.app“ wurde nicht gelöscht: Dir fehlen die Rechte, und auch der Finder konnte es nicht in den Papierkorb legen.",
            "a reply that says done does not make an item go")
        XCTAssertEqual(
            status(FinderHandOver(reply: .failed(code: -1712, text: nil), stayed: four)),
            "„a“, „b“, „c“ und 1 weiteres wurden nicht gelöscht: Dir fehlen die Rechte, und auch der Finder konnte sie nicht in den Papierkorb legen (Fehler -1712).",
            "a time-out that is not ours: the general text with the code, never \"not within 5 minutes\"")
        XCTAssertEqual(status(FinderHandOver(reply: nil, stayed: one)), "„Root.app“ wurde nicht gelöscht: Dir fehlen die Rechte dafür.")
        XCTAssertEqual(
            status(FinderHandOver(reply: .timedOut, stayed: one)),
            "„Root.app“ wurde bisher nicht gelöscht: Der Finder hat nicht innerhalb von 5 Minuten geantwortet. "
                + "Vielleicht fragt er noch nach deiner Freigabe.")
        XCTAssertEqual(
            status(FinderHandOver(reply: .timedOut, trashed: [four[0]], stayed: [four[1]])),
            "„a“ in den Papierkorb gelegt. ⌘Z holt es nicht zurück, dafür fehlen dir die Rechte. „b“ wurde bisher nicht gelöscht: "
                + "Der Finder hat nicht innerhalb von 5 Minuten geantwortet. Vielleicht fragt er noch nach deiner Freigabe.",
            "what lies where is read from the disk")
        XCTAssertEqual(
            status(FinderHandOver(reply: .notRunning, stayed: four)),
            "„a“, „b“, „c“ und 1 weiteres wurden nicht gelöscht: Dir fehlen die Rechte, und der Finder läuft gerade nicht.")
        XCTAssertEqual(
            status(FinderHandOver(reply: .done, replaced: one)),
            "„Root.app“ wurde inzwischen verändert: An seiner Stelle liegt jetzt etwas anderes. Ob der Finder es in den Papierkorb gelegt hat, ist nicht sicher.")
        XCTAssertEqual(
            status(FinderHandOver(reply: .done, replaced: four)),
            "„a“, „b“, „c“ und 1 weiteres wurden inzwischen verändert: An ihrer Stelle liegt jetzt etwas anderes. Ob der Finder sie in den Papierkorb gelegt hat, ist nicht sicher.")
        XCTAssertEqual(
            status(FinderHandOver(changed: one)),
            "„Root.app“ wurde nicht gelöscht: Es hat sich verändert, bevor der Finder gefragt wurde.")
        XCTAssertEqual(
            status(FinderHandOver(reply: .cancelled, trashed: [four[0]], stayed: [four[1]])),
            "„a“ in den Papierkorb gelegt. ⌘Z holt es nicht zurück, dafür fehlen dir die Rechte. "
                + "„b“ wurde nicht gelöscht, weil die Freigabe abgebrochen wurde.")
        XCTAssertEqual(
            status(FinderHandOver(reply: nil, stayed: one), cancelled: true), "„Root.app“ wurde nicht gelöscht: Dir fehlen die Rechte dafür.")
    }

    /// From the decision to quit on, a running trash job hands nothing to the Finder.
    func testWhileTheAppQuitsNothingGoesToTheFinder() throws {
        let s = try setup(closed: ["Root.app"], reply: .done, moves: true)
        s.services.quitGate.close()
        defer { s.services.quitGate.open() }
        let dialogs = OperationDialogs(window: { nil }, kind: .trash, queue: s.services.dialogs)
        var outcome: OperationOutcome?
        let center = s.services.operations
        let file = s.url("Root.app")
        Task { outcome = await center.trash([file], decider: dialogs) }
        waitUntil { outcome != nil }
        XCTAssertEqual(s.finder.requests, [])
        XCTAssertTrue(s.exists("Root.app"))
        XCTAssertEqual(outcome?.finder?.stayed, [file])
        XCTAssertTrue(s.services.recorded.shown.isEmpty)
    }

    /// The app hands the real Finder to the operations; under XCTest it sends nothing.
    func testTheAppMakesItsServicesWithTheRealFinder() throws {
        let scratch = try Scratch()
        let services = Services.make(
            supportDirectory: try scratch.folder("support"), trasher: FakeTrasher(folder: try scratch.folder("trash")),
            finder: SystemFinder(), apps: FakeApps(), viewer: FakeViewer(), pasteboard: scratch.pasteboard())
        XCTAssertTrue(services.operations.environment.finder is SystemFinder)
        XCTAssertTrue(services.operations.environment.mayAskFinder())
        services.quitGate.close()
        XCTAssertFalse(services.operations.environment.mayAskFinder())
        services.quitGate.open()
        XCTAssertTrue(services.operations.environment.mayAskFinder())
    }
}
