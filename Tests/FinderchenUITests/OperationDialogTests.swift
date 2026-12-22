import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The dialogs in which running jobs ask the user: their content, their keys, and the way a question gets from a
/// worker thread to a sheet and its answer back. No dialog reaches the screen: a recording presenter stands in.
@MainActor
final class OperationDialogTests: XCTestCase {
    private let older = Date(timeIntervalSince1970: 1_700_000_000)
    private let newer = Date(timeIntervalSince1970: 1_700_100_000)

    private func facts(_ name: String, kind: FileItem.Kind = .file, size: Int64? = 3, modified: Date) -> FileFacts {
        FileFacts(
            url: URL(fileURLWithPath: "/demo/" + name, isDirectory: kind != .file), kind: kind,
            size: kind == .file ? size : nil, modified: modified)
    }

    private func conflict(_ pair: Conflict.Pair, hasMore: Bool = false, sourceDate: Date? = nil) -> Conflict {
        switch pair {
        case .files:
            return Conflict(
                source: facts("a.txt", size: 1_200, modified: sourceDate ?? newer), target: facts("a.txt", size: 3, modified: older),
                pair: .files, hasMore: hasMore)
        case .folders:
            return Conflict(
                source: facts("Fotos", kind: .folder, modified: sourceDate ?? older), target: facts("Fotos", kind: .folder, modified: newer),
                pair: .folders, hasMore: hasMore)
        case .mixed:
            return Conflict(
                source: facts("Fotos", kind: .folder, modified: sourceDate ?? older), target: facts("Fotos", size: 9, modified: newer),
                pair: .mixed, hasMore: hasMore)
        }
    }

    private func window() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Answers of questions asked on worker threads.
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func add(_ value: String) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }
        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private func askFailure(_ dialogs: OperationDialogs, into answers: Answers, tag: String = "") {
        DispatchQueue.global().async {
            let choice = dialogs.handle(FileFailure(url: URL(fileURLWithPath: "/demo/a.txt"), reason: .locked))
            answers.add(tag + "\(choice)")
        }
    }

    // MARK: - Content

    func testAConflictShowsBothFilesWithNameDateSizeAndWhichIsNewer() {
        let content = DialogContent.conflict(conflict(.files))
        XCTAssertEqual(content.title, "„a.txt“ gibt es hier schon.")
        XCTAssertEqual(content.sides.map(\.label), ["Vorhanden", "Kommt dazu"])
        XCTAssertEqual(content.sides.map(\.name), ["a.txt", "a.txt"])
        XCTAssertEqual(content.sides.map(\.size), ["3 Byte", "1 KB"])
        XCTAssertEqual(content.sides.map(\.date), [Formatters.date(older, now: Date()), Formatters.date(newer, now: Date())])
        XCTAssertEqual(content.sides.map(\.isNewer), [false, true])
        XCTAssertEqual(content.sides.map(\.kind), [.file, .file])
        XCTAssertEqual(content.sides.map(\.fileExtension), ["txt", "txt"])
        // The same date: neither is newer.
        let same = DialogContent.conflict(conflict(.files, sourceDate: older))
        XCTAssertEqual(same.sides.map(\.isNewer), [false, false])
    }

    func testEnterKeepsBothEscCancelsMergeOnlyForTwoFoldersAndForAllOnlyWithMore() {
        let files = DialogContent.conflict(conflict(.files))
        XCTAssertEqual(files.buttons.map(\.title), ["Beide behalten", "Ersetzen", "Überspringen", "Abbrechen"])
        XCTAssertEqual(files.defaultButton?.choice, .keepBoth)
        XCTAssertEqual(files.cancelButton?.choice, .cancel)
        XCTAssertNil(files.forAllTitle)
        XCTAssertEqual(DialogContent.conflict(conflict(.files, hasMore: true)).forAllTitle, "Für alle weiteren übernehmen")

        let folders = DialogContent.conflict(conflict(.folders, hasMore: true))
        XCTAssertEqual(folders.title, "Den Ordner „Fotos“ gibt es hier schon.")
        XCTAssertEqual(folders.buttons.map(\.title), ["Beide behalten", "Ersetzen", "Zusammenführen", "Überspringen", "Abbrechen"])
        XCTAssertEqual(folders.sides.map(\.size), [nil, nil], "no size for folders")
        XCTAssertEqual(folders.sides.map(\.isNewer), [true, false])
        let detail = try? XCTUnwrap(folders.detail)
        XCTAssertTrue(detail?.contains("ganzen vorhandenen Ordner in den Papierkorb") == true, detail ?? "")
        XCTAssertTrue(detail?.contains("lässt den ganzen neuen Ordner aus") == true, detail ?? "")

        let mixed = DialogContent.conflict(conflict(.mixed))
        XCTAssertFalse(mixed.buttons.contains { $0.choice == .merge })
        XCTAssertTrue(mixed.detail?.contains("ganzen neuen Ordner aus") == true)
        XCTAssertEqual(mixed.sides.map(\.size), ["9 Byte", nil])
        XCTAssertFalse(files.buttons.contains { $0.isDestructive })
    }

    func testAFailureNamesTheFileAndTheReasonAndOffersRetrySkipAndCancel() {
        let failure = FileFailure(url: URL(fileURLWithPath: "/demo/Bericht.pdf"), reason: .locked)
        for job in [JobKind.trash, .transfer(.copy), .transfer(.move), .undo] {
            let content = DialogContent.failure(failure, during: job)
            XCTAssertEqual(content.title, Strings.message(for: failure))
            XCTAssertTrue(content.title.contains("„Bericht.pdf“"))
            XCTAssertEqual(content.buttons.map(\.title), ["Nochmal", "Überspringen", "Abbrechen"])
            XCTAssertEqual(content.defaultButton?.choice, .retry)
            XCTAssertEqual(content.cancelButton?.choice, .cancel)
        }
        // The Trash without the rights keeps the sentence of the rename.
        let rights = FileFailure(url: URL(fileURLWithPath: "/demo/x"), reason: .noPermission)
        XCTAssertEqual(DialogContent.failure(rights, during: .trash).title, "Dir fehlen die Rechte, um „x“ zu ändern.")
    }

    /// The old item of a replacement waits under its numbered name: the text says where, never "nichts angefasst",
    /// and "Nochmal" is offered only where it does something.
    func testAHeldItemThatChangedSaysWhereItLies() {
        let held = URL(fileURLWithPath: "/demo/A 2.txt")
        let afterNew = DialogContent.failure(FileFailure(url: held, reason: .changed, heldAs: held), during: .transfer(.copy))
        XCTAssertEqual(
            afterNew.title,
            "„A 2.txt“ hat sich verändert, seit du dem Löschen zugestimmt hast. Es wurde darum nicht gelöscht und liegt neben dem neuen.")
        XCTAssertEqual(afterNew.buttons.map(\.title), ["Überspringen", "Abbrechen"], "a retry would do nothing")
        XCTAssertEqual(afterNew.defaultButton?.choice, .skip)
        XCTAssertEqual(afterNew.detail, "Nur dies überspringen oder den ganzen Vorgang abbrechen?")
        XCTAssertEqual(afterNew.cancelButton?.choice, .cancel)

        let beforeNew = DialogContent.failure(
            FileFailure(url: held, reason: .changed, heldAs: held, newIsPlaced: false), during: .transfer(.move))
        XCTAssertEqual(
            beforeNew.title,
            "Beim Ersetzen hat sich etwas verändert. Was am Ziel lag, liegt jetzt als „A 2.txt“ daneben; das Neue ist noch nicht abgelegt.")
        XCTAssertEqual(beforeNew.buttons.map(\.title), ["Nochmal", "Überspringen", "Abbrechen"], "a retry places the new item")

        // Another reason before the new item stands: no word about "beside the new one".
        // The item the user knows is named, then where the old one lies now.
        let taken = FileFailure(url: URL(fileURLWithPath: "/demo/A.txt"), reason: .taken, heldAs: held, newIsPlaced: false)
        XCTAssertEqual(
            Strings.message(for: taken),
            "„A.txt“ gibt es hier schon. Was am Ziel lag, liegt jetzt als „A 2.txt“ daneben; das Neue ist noch nicht abgelegt.")
    }

    /// R47: an undo refused because the folder the item came from is not there as it was says where the item stays
    /// and why, without claiming the user swapped the folder: our own undo may have brought it back as a copy.
    func testARefusedUndoOfAMoveSaysWhereTheItemStays() {
        let failure = FileFailure(
            url: URL(fileURLWithPath: "/demo/Tree/Sub"), reason: .originChanged(itemAt: URL(fileURLWithPath: "/demo/Ablage/b.txt")))
        XCTAssertEqual(
            Strings.message(for: failure),
            "„b.txt“ bleibt in „Ablage“ liegen: In „Sub“ erkennt finderchen den Ordner nicht wieder, aus dem es kam. Meist wurde er ersetzt oder als Kopie von einem anderen Laufwerk zurückgeholt.")
        let trashed = FileFailure(
            url: URL(fileURLWithPath: "/demo/Tree"), reason: .originChanged(itemAt: URL(fileURLWithPath: "/demo/.Trash/a.txt")))
        XCTAssertTrue(Strings.message(for: trashed).hasPrefix("„a.txt“ bleibt im Papierkorb liegen: "))
    }

    func testDeletingForGoodNamesWhatAndHasCancelOnEnterAndEsc() {
        let one = DialogContent.deletion([URL(fileURLWithPath: "/demo/a.txt")])
        XCTAssertEqual(one.title, "„a.txt“ endgültig löschen?")
        XCTAssertTrue(one.detail?.hasSuffix("Das lässt sich nicht rückgängig machen.") == true)
        XCTAssertEqual(one.buttons.map(\.title), ["Abbrechen", "Endgültig löschen"])
        XCTAssertEqual(one.defaultButton?.choice, .cancel)
        XCTAssertEqual(one.cancelButton?.choice, .cancel)
        XCTAssertEqual(one.buttons.filter(\.isDestructive).map(\.choice), [.delete])
        let many = DialogContent.deletion(["a", "b", "c", "d", "e"].map { URL(fileURLWithPath: "/demo/" + $0) })
        XCTAssertEqual(many.title, "5 Objekte endgültig löschen?")
        XCTAssertTrue(many.detail?.hasPrefix("„a“, „b“, „c“ und 2 weitere.") == true, many.detail ?? "")
    }

    // MARK: - The panel

    func testThePanelShowsIconsAndNewerAndPutsEnterAndEscOnTheirButtons() throws {
        var answers: [DialogAnswer] = []
        let panel = DialogPanel(content: .conflict(conflict(.files, hasMore: true))) { answers.append($0) }
        let buttons = panel.buttons
        XCTAssertEqual(buttons.map(\.title), ["Beide behalten", "Ersetzen", "Überspringen", "Abbrechen"])
        XCTAssertEqual(buttons.first { $0.title == "Beide behalten" }?.keyEquivalent, "\r")
        XCTAssertEqual(buttons.first { $0.title == "Abbrechen" }?.keyEquivalent, "\u{1b}")
        XCTAssertTrue(panel.initialFirstResponder === buttons.first { $0.title == "Beide behalten" })
        XCTAssertEqual(panel.texts.filter { $0 == "neuer" }.count, 1)
        XCTAssertTrue(panel.texts.contains("3 Byte") && panel.texts.contains("1 KB"))
        XCTAssertGreaterThanOrEqual(panel.images.filter { $0.image != nil }.count, 2, "an icon per file")
        let box = try XCTUnwrap(panel.forAllBox)
        box.state = .on
        panel.cancelOperation(nil)
        XCTAssertEqual(answers, [DialogAnswer(choice: .cancel, forAll: false)], "Esc cancels, never for all")
        panel.press(buttons[1])
        XCTAssertEqual(answers.count, 1, "one answer per panel")
        let other = DialogPanel(content: .conflict(conflict(.files, hasMore: true))) { answers.append($0) }
        other.forAllBox?.state = .on
        other.press(other.buttons[1])
        XCTAssertEqual(answers.last, DialogAnswer(choice: .replace, forAll: true))
        XCTAssertFalse(panel.becomesKeyOnlyIfNeeded && panel.isFloatingPanel)
    }

    func testThePanelForDeletingForGoodHasNoDestroyingKey() {
        var answers: [DialogAnswer] = []
        let panel = DialogPanel(content: .deletion([URL(fileURLWithPath: "/demo/a.txt")])) { answers.append($0) }
        let delete = panel.buttons.first { $0.title == "Endgültig löschen" }
        XCTAssertEqual(delete?.keyEquivalent, "")
        XCTAssertTrue(delete?.hasDestructiveAction == true)
        XCTAssertEqual(panel.buttons.first { $0.title == "Abbrechen" }?.keyEquivalent, "\r")
        XCTAssertNil(panel.forAllBox)
        XCTAssertTrue(
            panel.initialFirstResponder === panel.buttons.first { $0.title == "Abbrechen" },
            "Space presses the default button, never the one that deletes")
        panel.cancelOperation(nil)
        XCTAssertEqual(answers.map(\.choice), [.cancel])
    }

    // MARK: - From the worker to the sheet and back

    func testAQuestionOfAWorkerIsAnsweredByItsButtonOnItsWindow() {
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let target = window()
        let dialogs = OperationDialogs(window: { target }, kind: .trash, queue: queue)
        let answers = Answers()
        DispatchQueue.global().async {
            let conflict = dialogs.resolve(OperationDialogTests.conflictOffMain())
            answers.add("\(String(describing: conflict?.choice)) \(String(describing: conflict?.forAll))")
            answers.add("\(dialogs.confirmPermanentDeletion(of: [URL(fileURLWithPath: "/demo/a")]))")
        }
        waitUntil { presenter.open.count == 1 }
        XCTAssertTrue(presenter.open[0].window === target)
        presenter.open[0].press(.replace, forAll: true)
        waitUntil { presenter.open.count == 1 && presenter.shown.count == 2 }
        XCTAssertEqual(presenter.open[0].content.title, "„a“ endgültig löschen?")
        presenter.open[0].press(.delete)
        waitUntil { answers.all.count == 2 }
        XCTAssertEqual(answers.all, ["Optional(FinderchenKit.ConflictChoice.replace) Optional(true)", "true"])
        XCTAssertTrue(presenter.shown.allSatisfy(\.isClosed))
    }

    /// Only the user's "Überspringen" gives up: the item asked about, and with "for all" what the transfer
    /// skipped by it later, in that pair only.
    func testOnlyTheUsersSkipGivesUpAndForAllHoldsForItsPair() {
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let target = window()
        let dialogs = OperationDialogs(window: { target }, kind: .transfer(.receive), queue: queue)
        let answers = Answers()
        DispatchQueue.global().async {
            let conflict = dialogs.resolve(OperationDialogTests.conflictOffMain())
            answers.add("\(String(describing: conflict?.choice))")
        }
        waitUntil { presenter.open.count == 1 }
        presenter.open[0].press(.skip, forAll: true)
        waitUntil { answers.all.count == 1 }
        let skips = [
            ConflictSkip(source: URL(fileURLWithPath: "/demo/a.txt"), pair: .files, byEarlierAnswer: false),
            ConflictSkip(source: URL(fileURLWithPath: "/demo/b.txt"), pair: .files, byEarlierAnswer: true),
            ConflictSkip(source: URL(fileURLWithPath: "/demo/d"), pair: .folders, byEarlierAnswer: true),
            ConflictSkip(source: URL(fileURLWithPath: "/demo/c.txt"), pair: .files, byEarlierAnswer: false),
        ]
        XCTAssertEqual(dialogs.givenUp.paths(of: skips), ["/demo/a.txt", "/demo/b.txt"])
        XCTAssertFalse(dialogs.givenUp.all)
    }

    /// The app's answers while it quits give up nothing, "for all" included.
    func testAnswersWhileQuittingGiveUpNothing() {
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let target = window()
        let dialogs = OperationDialogs(window: { target }, kind: .transfer(.receive), queue: queue)
        let answers = Answers()
        DispatchQueue.global().async {
            let conflict = dialogs.resolve(OperationDialogTests.conflictOffMain())
            answers.add("\(String(describing: conflict?.choice)) \(String(describing: conflict?.forAll))")
            answers.add("\(dialogs.handle(FileFailure(url: URL(fileURLWithPath: "/demo/a.txt"), reason: .locked)))")
        }
        waitUntil { presenter.open.count == 1 }
        queue.answerAll()
        waitUntil { answers.all.count == 2 }
        XCTAssertEqual(answers.all, ["Optional(FinderchenKit.ConflictChoice.keepBoth) Optional(true)", "skip"])
        let skips = [
            ConflictSkip(source: URL(fileURLWithPath: "/demo/a.txt"), pair: .files, byEarlierAnswer: false),
            ConflictSkip(source: URL(fileURLWithPath: "/demo/b.txt"), pair: .files, byEarlierAnswer: true),
        ]
        XCTAssertEqual(dialogs.givenUp, OperationDialogs.GivenUp())
        XCTAssertEqual(dialogs.givenUp.paths(of: skips), [])
    }

    private nonisolated static func conflictOffMain() -> Conflict {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let facts = FileFacts(url: URL(fileURLWithPath: "/demo/a.txt"), kind: .file, size: 1, modified: date)
        return Conflict(source: facts, target: facts, pair: .files, hasMore: true)
    }

    func testTheNextDialogWaitsWhileTheWindowShowsOne() {
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let target = window()
        let first = OperationDialogs(window: { target }, kind: .trash, queue: queue)
        let second = OperationDialogs(window: { target }, kind: .trash, queue: queue)
        let answers = Answers()
        askFailure(first, into: answers, tag: "1 ")
        waitUntil { presenter.open.count == 1 }
        askFailure(second, into: answers, tag: "2 ")
        // The second question reached the main thread and waits.
        waitUntil { queue.waitingCount == 1 }
        XCTAssertEqual(presenter.shown.count, 1)
        presenter.open[0].press(.skip)
        waitUntil { answers.all == ["1 skip"] }
        waitUntil { presenter.open.count == 1 && presenter.shown.count == 2 }
        presenter.open[0].press(.retry)
        waitUntil { answers.all.count == 2 }
        XCTAssertEqual(answers.all, ["1 skip", "2 retry"])
    }

    func testADialogWaitsForASheetOfAnotherKind() {
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let target = window()
        var foreign = true
        queue.hasOtherSheet = { $0 === target && foreign }
        let dialogs = OperationDialogs(window: { target }, kind: .trash, queue: queue)
        let answers = Answers()
        askFailure(dialogs, into: answers)
        waitUntil { queue.waitingCount == 1 }
        XCTAssertTrue(presenter.shown.isEmpty)
        foreign = false
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: target)
        waitUntil { presenter.open.count == 1 }
        XCTAssertTrue(presenter.open[0].window === target)
        presenter.open[0].press(.cancel)
        waitUntil { answers.all == ["cancel"] }
    }

    func testAClosedOrMinimizedWindowSendsTheDialogToTheFrontWindowOrAFreePanel() {
        final class Minimized: NSWindow {
            override var isMiniaturized: Bool { true }
        }
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let front = window()
        var hasFront = true
        queue.frontWindow = { hasFront ? front : nil }
        let minimized = Minimized(contentRect: .zero, styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true)
        minimized.isReleasedWhenClosed = false
        let answers = Answers()
        askFailure(OperationDialogs(window: { minimized }, kind: .trash, queue: queue), into: answers)
        waitUntil { presenter.open.count == 1 }
        XCTAssertTrue(presenter.open[0].window === front, "minimized")
        presenter.open[0].press(.skip)
        askFailure(OperationDialogs(window: { nil }, kind: .trash, queue: queue), into: answers)
        waitUntil { presenter.open.count == 1 }
        XCTAssertTrue(presenter.open[0].window === front, "closed")
        presenter.open[0].press(.skip)
        hasFront = false
        askFailure(OperationDialogs(window: { nil }, kind: .trash, queue: queue), into: answers)
        waitUntil { presenter.open.count == 1 }
        XCTAssertFalse(presenter.open[0].onWindow, "a free panel")
        presenter.open[0].press(.skip)
        waitUntil { answers.all.count == 3 }
    }

    func testAWindowThatClosesUnderADialogMovesItToTheFrontWindowUnanswered() {
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let own = window()
        let front = window()
        var isOpen = true
        queue.frontWindow = { front }
        let dialogs = OperationDialogs(window: { isOpen ? own : nil }, kind: .trash, queue: queue)
        let answers = Answers()
        askFailure(dialogs, into: answers)
        waitUntil { presenter.open.count == 1 }
        XCTAssertTrue(presenter.open[0].window === own)
        isOpen = false
        own.close()
        waitUntil { presenter.open.count == 1 && presenter.shown.count == 2 }
        XCTAssertTrue(presenter.shown[0].isClosed)
        XCTAssertTrue(presenter.open[0].window === front)
        XCTAssertTrue(answers.all.isEmpty, "closing is no answer")
        // A late click on the closed one changes nothing.
        presenter.shown[0].press(.skip)
        presenter.open[0].press(.retry)
        waitUntil { answers.all == ["retry"] }
    }

    func testCancellingTheJobClosesItsDialogAndAnswersCancel() throws {
        struct Refusing: Trasher {
            func trash(_ url: URL) throws -> URL { throw FileFailure(url: url, reason: .noPermission) }
        }
        let scratch = try Scratch()
        let file = try scratch.file("a/x.txt", size: 3)
        var services = Services.make(
            supportDirectory: try scratch.folder("support"), trasher: Refusing(), finder: nil, apps: FakeApps(), viewer: FakeViewer(),
            pasteboard: scratch.pasteboard())
        let presenter = RecordingPresenter()
        services.dialogs = DialogQueue(presenter: presenter)
        let center = services.operations
        services.dialogs.follow(center)
        let dialogs = OperationDialogs(window: { nil }, kind: .trash, queue: services.dialogs)
        var outcome: OperationOutcome?
        let queue = services.dialogs
        Task { outcome = await queue.run(dialogs) { await center.trash([file], decider: dialogs) } }
        waitUntil { presenter.open.count == 1 }
        XCTAssertEqual(presenter.open[0].content.title, "Dir fehlen die Rechte, um „x.txt“ zu ändern.")
        let id = try XCTUnwrap(center.jobs.first?.id)
        center.cancel(id)
        waitUntil { outcome != nil }
        XCTAssertTrue(presenter.shown[0].isClosed)
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(center.jobs.isEmpty)
    }

    /// A center whose jobs the queue follows, with a trash of its own.
    private func followed(_ scratch: Scratch) throws -> (center: OperationCenter, queue: DialogQueue, presenter: RecordingPresenter) {
        let services = try testServices(scratch)
        services.dialogs.follow(services.operations)
        return (services.operations, services.dialogs, services.recorded)
    }

    /// A file in a folder that cannot be read: its first look asks.
    private func unreadable(_ scratch: Scratch, _ name: String) throws -> URL {
        let file = try scratch.file("closed \(name)/\(name)", size: 3)
        let folder = file.deletingLastPathComponent()
        XCTAssertEqual(chmod(folder.path, 0), 0)
        addTeardownBlock { chmod(folder.path, 0o755) }
        return file
    }

    func testCancellingATrashWhileItsFirstLookAsksClosesTheQuestion() throws {
        let scratch = try Scratch()
        let file = try unreadable(scratch, "x.txt")
        let (center, queue, presenter) = try followed(scratch)
        let dialogs = OperationDialogs(window: { nil }, kind: .trash, queue: queue)
        var outcome: OperationOutcome?
        Task { outcome = await queue.run(dialogs) { await center.trash([file], decider: dialogs) } }
        waitUntil { presenter.open.count == 1 }
        XCTAssertEqual(center.jobs.first?.state, .asking)
        center.cancel(try XCTUnwrap(center.jobs.first?.id))
        waitUntil { outcome != nil }
        waitUntil { presenter.open.isEmpty }
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertEqual(queue.waitingCount, 0)
    }

    func testCancellingATransferWhileItAsksAboutAConflictClosesTheQuestion() throws {
        let scratch = try Scratch()
        let source = try scratch.file("from/x.txt", size: 3)
        let target = try scratch.folder("to")
        try scratch.file("to/x.txt", size: 5)
        let (center, queue, presenter) = try followed(scratch)
        let dialogs = OperationDialogs(window: { nil }, kind: .transfer(.copy), queue: queue)
        var outcome: OperationOutcome?
        let request = TransferRequest(kind: .copy, sources: [source], folder: target)
        Task { outcome = await queue.run(dialogs) { await center.transfer(request, decider: dialogs, prepared: {}) } }
        waitUntil { presenter.open.count == 1 }
        XCTAssertEqual(center.jobs.first?.state, .asking)
        center.cancel(try XCTUnwrap(center.jobs.first?.id))
        waitUntil { outcome != nil }
        waitUntil { presenter.open.isEmpty }
        XCTAssertEqual(outcome?.isCancelled, true)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("x.txt")).count, 5)
    }

    func testAQuestionWaitingInLineEndsWithItsJob() throws {
        let scratch = try Scratch()
        let first = try unreadable(scratch, "a.txt")
        let second = try unreadable(scratch, "b.txt")
        let (center, queue, presenter) = try followed(scratch)
        let target = window()
        var outcomes: [String: OperationOutcome] = [:]
        for (name, file) in [("a", first), ("b", second)] {
            let dialogs = OperationDialogs(window: { target }, kind: .trash, queue: queue)
            Task { outcomes[name] = await queue.run(dialogs) { await center.trash([file], decider: dialogs) } }
            waitUntil { center.jobs.count == (name == "a" ? 1 : 2) }
            // Each job asks from its own thread: only when the first question is on screen does the second one
            // know its place in line.
            if name == "a" { waitUntil { presenter.open.count == 1 } }
        }
        waitUntil { presenter.open.count == 1 && queue.waitingCount == 1 }
        let shown = presenter.open[0]
        // The one in line goes, the shown one stays.
        center.cancel(center.jobs[1].id)
        waitUntil { outcomes["b"] != nil }
        waitUntil { queue.waitingCount == 0 }
        XCTAssertFalse(shown.isClosed)
        XCTAssertEqual(presenter.shown.count, 1)
        center.cancel(center.jobs[0].id)
        waitUntil { outcomes["a"] != nil }
        waitUntil { shown.isClosed }
        XCTAssertEqual(outcomes.values.map(\.isCancelled), [true, true])
    }

    func testQuittingAnswersEveryWaitingQuestionWithCancel() {
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let target = window()
        let answers = Answers()
        let one = OperationDialogs(window: { target }, kind: .trash, queue: queue)
        let two = OperationDialogs(window: { target }, kind: .trash, queue: queue)
        askFailure(one, into: answers)
        DispatchQueue.global().async {
            answers.add("\(two.confirmPermanentDeletion(of: [URL(fileURLWithPath: "/demo/a")]))")
        }
        waitUntil { presenter.open.count == 1 && queue.waitingCount == 1 }
        queue.answerAll()
        waitUntil { answers.all.count == 2 }
        XCTAssertEqual(Set(answers.all), ["cancel", "false"])
        XCTAssertTrue(presenter.shown.allSatisfy(\.isClosed))
        // Questions after quitting began get no dialog.
        askFailure(OperationDialogs(window: { target }, kind: .trash, queue: queue), into: answers)
        waitUntil { answers.all.count == 3 }
        XCTAssertEqual(presenter.shown.count, 1)
    }

    func testEveryOrderOfButtonCancelAndQuitGivesExactlyOneAnswer() {
        let presenter = RecordingPresenter()
        let queue = DialogQueue(presenter: presenter)
        let target = window()
        let answers = Answers()
        // Button, then cancel and quit.
        let first = OperationDialogs(window: { target }, kind: .trash, queue: queue)
        askFailure(first, into: answers, tag: "a ")
        waitUntil { presenter.open.count == 1 }
        presenter.open[0].press(.retry)
        first.cancel()
        queue.answerAll()
        waitUntil { answers.all.count == 1 }
        // Cancel, then button.
        let fresh = DialogQueue(presenter: presenter)
        let second = OperationDialogs(window: { target }, kind: .trash, queue: fresh)
        askFailure(second, into: answers, tag: "b ")
        waitUntil { presenter.open.count == 1 }
        let shown = presenter.open[0]
        second.cancel()
        shown.press(.retry)
        waitUntil { answers.all.count == 2 }
        // Asked after the cancel: answered at once, without a dialog.
        let third = OperationDialogs(window: { target }, kind: .trash, queue: fresh)
        third.cancel()
        askFailure(third, into: answers, tag: "c ")
        waitUntil { answers.all.count == 3 }
        XCTAssertEqual(answers.all, ["a retry", "b cancel", "c cancel"])
        XCTAssertEqual(presenter.shown.count, 2)
    }

    func testNothingKeepsTheDialogsTheWindowOrTheJobAlive() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        try scratch.file("a/x.txt", size: 3)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        weak var weakDialogs: OperationDialogs?
        do {
            let controller = manager.newWindow(at: folder)
            controller.waitForRows(of: folder)
            controller.list.showSelection(["x.txt"])
            controller.moveToTrash(nil)
            weakDialogs = controller.lastDialogs
            XCTAssertNotNil(weakDialogs)
            waitUntil { controller.list.statusBar.messageText != nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("x.txt").path))
            controller.window?.close()
        }
        waitUntil { weakDialogs == nil }
        XCTAssertEqual(services.dialogs.waitingCount, 0)
        XCTAssertTrue(services.operations.jobs.isEmpty)
        // A closed window controller is not released in a test process already before this stage (checked on the
        // base commit), so the window side is checked through what could hold it: the dialogs, released above, and
        // their window closure, which holds the controller weakly.
    }
}
