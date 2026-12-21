import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The answer to the system's question whether the app may quit. No test ends the process: the answer is recorded.
@MainActor
final class QuitTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let replies: Replies

        func url(_ path: String) -> URL { scratch.url.appendingPathComponent(path) }
        func names(_ folder: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []).sorted()
        }
        var center: OperationCenter { services.operations }
        var dialogs: RecordingPresenter { services.recorded }
        var quitter: Quitter { manager.quitter }
        /// The question before quitting: the one free panel.
        var question: RecordingPresenter.Shown? { dialogs.open.first { !$0.onWindow } }
    }

    private final class Replies {
        var answers: [Bool] = []
    }

    /// `settlesNever`: the second before the question never runs out, so what the test sees happened within it, on a
    /// machine of any speed.
    private func setup(settle: TimeInterval = 0.2, endLimit: TimeInterval = 5, settlesNever: Bool = false) throws -> Setup {
        let scratch = try Scratch()
        try scratch.file("quelle/x.txt", size: 2)
        try scratch.file("quelle/z.txt", size: 2)
        try scratch.file("ziel/x.txt", size: 1)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        manager.isShowingJobs = { _ in true }
        let target = scratch.url.appendingPathComponent("ziel")
        let window = manager.newWindow(at: target)
        window.waitForRows(of: target)
        let replies = Replies()
        manager.quitter.reply = { replies.answers.append($0) }
        manager.quitter.settleTime = settle
        manager.quitter.endLimit = endLimit
        if settlesNever {
            let quitter = manager.quitter
            let schedule = quitter.schedule
            quitter.schedule = { [unowned quitter] delay, block in
                if quitter.phase != .settling { schedule(delay, block) }
            }
        }
        return Setup(scratch: scratch, services: services, manager: manager, window: window, replies: replies)
    }

    /// A copy into "ziel" that waits for the question about x.txt.
    private func copyThatAsks(_ s: Setup, _ kind: TransferRequest.Kind = .copy) {
        XCTAssertTrue(s.window.transfer([s.url("quelle/x.txt")], kind: kind, into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
    }

    // MARK: - Nothing runs

    func testWithNothingGoingOnTheAppQuitsAtOnce() throws {
        let s = try setup()
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateNow)
        XCTAssertEqual(s.replies.answers, [])
        XCTAssertTrue(s.dialogs.shown.isEmpty)
    }

    func testAnOpenRenameIsCommittedAndTheAppQuitsWithoutAQuestion() throws {
        let s = try setup(settlesNever: true)
        let item = try XCTUnwrap(s.window.list.items.first { $0.name == "x.txt" })
        s.window.beginRename(of: item, chain: nil)
        let session = try XCTUnwrap(s.window.renameSession)
        session.field.stringValue = "neu.txt"
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.replies.answers == [true] }
        XCTAssertEqual(s.names("ziel"), ["neu.txt"])
        XCTAssertTrue(s.dialogs.shown.isEmpty, "no question")
    }

    // MARK: - The question

    func testWhatIsLeftAfterASecondIsNamedAndKeepGoingLeavesEverythingAsItWas() throws {
        let s = try setup()
        copyThatAsks(s)
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        let question = try XCTUnwrap(s.question)
        XCTAssertEqual(question.content.title, "Es wird noch kopiert.")
        XCTAssertEqual(question.content.defaultButton?.title, "Weiter kopieren")
        XCTAssertEqual(question.content.cancelButton?.title, "Weiter kopieren", "Esc keeps going too")
        XCTAssertEqual(question.content.buttons.map(\.title), ["Abbrechen und beenden", "Weiter kopieren"])
        XCTAssertEqual(s.replies.answers, [])
        // No new job while the question is open: refused with the beep.
        let beeps = ExpectedBeeps(self)
        XCTAssertFalse(s.window.transfer([s.url("quelle/z.txt")], kind: .copy, into: s.url("ziel")))
        XCTAssertEqual(beeps.count, 1)
        question.press(.keepGoing)
        XCTAssertEqual(s.replies.answers, [false])
        XCTAssertTrue(question.isClosed)
        XCTAssertEqual(s.center.jobs.count, 1, "the copy goes on")
        XCTAssertEqual(s.dialogs.open.count, 1, "its question is still open")
        XCTAssertTrue(s.window.transfer([s.url("quelle/z.txt")], kind: .copy, into: s.url("ziel")), "jobs start again")
        s.dialogs.open[0].press(.skip)
        waitUntil { s.services.isSettled }
        XCTAssertEqual(s.replies.answers, [false], "a job that ends later does not quit the app")
    }

    func testCancelAndQuitAnswersOnlyAfterEveryJobHasEnded() throws {
        let s = try setup()
        copyThatAsks(s)
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        var jobsAtAnswer: [Int] = []
        s.quitter.reply = { [center = s.center] answer in
            s.replies.answers.append(answer)
            jobsAtAnswer.append(center.jobs.count)
        }
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { !s.replies.answers.isEmpty }
        XCTAssertEqual(s.replies.answers, [true])
        XCTAssertEqual(jobsAtAnswer, [0])
        XCTAssertEqual(s.names("ziel"), ["x.txt"], "nothing half written under a final name, no partial left")
        XCTAssertTrue(s.dialogs.open.isEmpty, "the job's question was answered")
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateNow)
        XCTAssertEqual(s.replies.answers, [true])
    }

    /// While an answer is pending AppKit does not ask the delegate again: the app object asks `interceptsTerminate`.
    func testASecondQuitInEveryPhaseOnlyBringsTheQuestionToTheFront() throws {
        let s = try setup(endLimit: 0.5)
        XCTAssertFalse(s.quitter.interceptsTerminate(), "idle: AppKit asks the delegate")
        copyThatAsks(s)
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        XCTAssertTrue(s.quitter.interceptsTerminate(), "while it waits a second")
        waitUntil { s.question != nil }
        XCTAssertTrue(s.quitter.interceptsTerminate(), "while the question is open")
        XCTAssertEqual(s.question?.broughtToFront, 1)
        XCTAssertEqual(s.dialogs.shown.filter { !$0.onWindow }.count, 1, "one question")
        XCTAssertEqual(s.replies.answers, [])
        try XCTUnwrap(s.question).press(.keepGoing)
        XCTAssertEqual(s.replies.answers, [false])
        XCTAssertFalse(s.quitter.interceptsTerminate(), "after Weiter kopieren a quit asks again")
        // Ending: held by a hanging job until the limit.
        let hang = DispatchSemaphore(value: 0)
        defer { hang.signal() }
        s.dialogs.open[0].press(.cancel)
        waitUntil { s.services.isSettled }
        s.center.hooks.beforeRun = { _ in hang.wait() }
        XCTAssertTrue(s.window.transfer([s.url("quelle/z.txt")], kind: .copy, into: s.url("ziel")))
        waitUntil { !s.center.jobs.isEmpty }
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        try XCTUnwrap(s.question).press(.quit)
        XCTAssertEqual(s.quitter.phase, .ending)
        XCTAssertTrue(s.quitter.interceptsTerminate(), "while jobs end")
        waitUntil { s.replies.answers == [false, true] }
        XCTAssertFalse(s.quitter.interceptsTerminate(), "done: the app quits anyway")
        hang.signal()
        s.center.hooks.beforeRun = nil
        waitUntil { s.services.isSettled }
    }

    func testTheQuestionClosesWhenOnlyARenameWaitsForItsAnswer() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        let job = OperationCenter.Job(
            id: 1, action: .copy(1), folder: scratch.url, state: .asking,
            progress: TransferProgress(items: 0, totalItems: 1, bytes: 0, totalBytes: 0), isCancelled: false)
        var busy = Quitter.Busy(jobs: [job], receptions: 0, renames: 1)
        let quitter = Quitter(services: services, busy: { busy }, commitRenames: {})
        var answers: [Bool] = []
        quitter.reply = { answers.append($0) }
        quitter.settleTime = 0.05
        XCTAssertEqual(quitter.shouldTerminate(), .terminateLater)
        waitUntil { quitter.phase == .asking }
        busy.jobs = []
        quitter.changed()
        XCTAssertEqual(answers, [true], "a rename session alone keeps nothing: its job would be in the center")
        XCTAssertTrue(services.recorded.shown.allSatisfy(\.isClosed))
    }

    func testWhenEverythingEndsWhileTheQuestionIsOpenItClosesAndTheAppQuits() throws {
        let s = try setup()
        copyThatAsks(s)
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        let question = try XCTUnwrap(s.question)
        s.dialogs.open.first { $0.onWindow }?.press(.skip)
        waitUntil { s.replies.answers == [true] }
        XCTAssertTrue(question.isClosed)
        question.press(.keepGoing)
        XCTAssertEqual(s.replies.answers, [true], "exactly one answer")
    }

    func testAJobThatEndsWithinTheSecondQuitsWithoutAQuestion() throws {
        let s = try setup(settlesNever: true)
        copyThatAsks(s)
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        s.dialogs.open[0].press(.keepBoth)
        waitUntil { s.replies.answers == [true] }
        XCTAssertNil(s.question)
        XCTAssertEqual(s.names("ziel"), ["x 2.txt", "x.txt"])
    }

    func testTheTitleSaysWhatRuns() throws {
        func job(_ id: Int, _ action: UndoEntry.Action) -> OperationCenter.Job {
            OperationCenter.Job(
                id: id, action: action, folder: URL(fileURLWithPath: "/ziel"), state: .running,
                progress: TransferProgress(items: 0, totalItems: 1, bytes: 0, totalBytes: 0), isCancelled: false)
        }
        let none: (Int) -> JobKind? = { _ in nil }
        XCTAssertEqual(Quitter.running([job(1, .copy(1)), job(2, .copy(3))], receptions: 0, kind: none), .copying)
        XCTAssertEqual(Quitter.running([job(1, .move(1))], receptions: 0, kind: none), .moving)
        XCTAssertEqual(Quitter.running([job(1, .copy(1)), job(2, .move(1))], receptions: 0, kind: none), .other)
        XCTAssertEqual(Quitter.running([job(1, .copy(1))], receptions: 1, kind: none), .other)
        XCTAssertEqual(Quitter.running([], receptions: 1, kind: none), .other)
        XCTAssertEqual(Quitter.running([job(1, .copy(1))], receptions: 0, kind: { _ in .undo }), .other, "an undo")
        XCTAssertEqual(Quitter.running([job(1, .copy(1))], receptions: 0, kind: { _ in .transfer(.receive) }), .other)
        XCTAssertEqual(Strings.quitQuestion(.moving), "Es wird noch verschoben.")
        XCTAssertEqual(Strings.keepGoing(.moving), "Weitermachen")
        XCTAssertEqual(Strings.quitQuestion(.other), "Es läuft noch etwas.")
        XCTAssertEqual(Strings.keepGoing(.other), "Weitermachen")
    }

    // MARK: - Receptions and drives

    func testCancelAndQuitEndsAReceptionWithItsFolderRemovedBeforeTheAnswer() throws {
        let s = try setup()
        let promise = FakePromise([], names: ["a.jpg"])
        XCTAssertTrue(s.window.receive([promise], into: s.url("ziel")))
        XCTAssertEqual(s.services.receptions.count, 1)
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        XCTAssertEqual(s.question?.content.title, "Es läuft noch etwas.")
        XCTAssertEqual(s.question?.content.defaultButton?.title, "Weitermachen")
        var receptionsAtAnswer: [Int] = []
        var namesAtAnswer: [[String]] = []
        s.quitter.reply = { [receptions = s.services.receptions] answer in
            s.replies.answers.append(answer)
            receptionsAtAnswer.append(receptions.count)
            namesAtAnswer.append(s.names("ziel"))
        }
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { !s.replies.answers.isEmpty }
        XCTAssertEqual(s.replies.answers, [true])
        XCTAssertEqual(receptionsAtAnswer, [0])
        XCTAssertEqual(namesAtAnswer, [["x.txt"]], "our folder is gone")
    }

    /// The probe of the review: files that arrive while the question is open are placed, and "Weiter kopieren"
    /// leaves them there.
    func testFilesThatArriveWhileTheQuestionIsOpenArePlaced() throws {
        let s = try setup()
        copyThatAsks(s)
        let gate = Gate()
        defer { gate.open(times: 2) }
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")], gate: gate)], into: s.url("ziel")))
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        gate.open()
        waitUntil { s.services.receptions.count == 0 }
        XCTAssertEqual(s.question?.isClosed, false, "the copy still asks")
        try XCTUnwrap(s.question).press(.keepGoing)
        XCTAssertEqual(s.replies.answers, [false])
        XCTAssertEqual(s.names("ziel"), ["shot.png", "x.txt"])
        s.dialogs.open[0].press(.skip)
        waitUntil { s.services.isSettled }
    }

    func testFilesThatArriveInTheFirstSecondArePlacedAndTheAppQuits() throws {
        let s = try setup(settlesNever: true)
        let gate = Gate()
        defer { gate.open(times: 2) }
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")], gate: gate)], into: s.url("ziel")))
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        gate.open()
        waitUntil { s.replies.answers == [true] }
        XCTAssertEqual(s.names("ziel"), ["shot.png", "x.txt"])
        XCTAssertNil(s.question)
    }

    func testCancelAndQuitPlacesWhatHasArrivedAndNamesNothingThatCame() throws {
        let s = try setup()
        let promise = FakePromise([.file("a.jpg")], names: ["a.jpg", "b.jpg"])
        XCTAssertTrue(s.window.receive([promise], into: s.url("ziel")))
        waitUntil { s.services.receptions.entries.first?.expected == 1 }
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        var namesAtAnswer: [[String]] = []
        s.quitter.reply = { answer in
            s.replies.answers.append(answer)
            namesAtAnswer.append(s.names("ziel"))
        }
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { !s.replies.answers.isEmpty }
        XCTAssertEqual(s.replies.answers, [true])
        XCTAssertEqual(namesAtAnswer, [["a.jpg", "x.txt"]], "placed, and our folder is gone")
    }

    func testCancelAndQuitKeepsBothWhenAReceivedNameIsTaken() throws {
        let s = try setup()
        let promise = FakePromise([.file("x.txt")], names: ["x.txt", "b.jpg"])
        XCTAssertTrue(s.window.receive([promise], into: s.url("ziel")))
        waitUntil { s.services.receptions.entries.first?.expected == 1 }
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { !s.replies.answers.isEmpty }
        XCTAssertEqual(s.replies.answers, [true])
        XCTAssertEqual(s.names("ziel"), ["x 2.txt", "x.txt"])
        XCTAssertEqual(s.dialogs.shown.filter(\.onWindow).count, 0, "nobody was asked")
    }

    func testCancelAndQuitKeepsBothForAReceiveJobWhoseQuestionIsOpen() throws {
        let s = try setup()
        XCTAssertTrue(s.window.receive([FakePromise([.file("x.txt")])], into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        XCTAssertEqual(s.question?.content.title, "Es läuft noch etwas.")
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { !s.replies.answers.isEmpty }
        XCTAssertEqual(s.replies.answers, [true])
        XCTAssertEqual(s.names("ziel"), ["x 2.txt", "x.txt"])
    }

    func testWhileTheAppQuitsEveryChangeIsRefusedWithABeepAndTheSelectionStays() throws {
        let s = try setup()
        var beeps = 0
        s.window.beep = { beeps += 1 }
        copyThatAsks(s)
        try s.scratch.file("ziel/y.txt", size: 1)
        s.window.reload()
        waitUntil { s.window.list.items.count == 2 }
        s.window.list.showSelection(["y.txt"])
        s.services.clipboard.copy([s.url("quelle/z.txt")])
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        s.window.moveToTrash(nil)
        XCTAssertEqual(s.window.list.selectedItems.map(\.name), ["y.txt"], "the selection stays")
        s.window.renameSelection(nil)
        XCTAssertNil(s.window.renameSession)
        s.window.paste(nil)
        s.window.newFolder(nil)
        s.window.undoOperation(nil)
        XCTAssertEqual(beeps, 5)
        XCTAssertFalse(s.window.canChangeFiles(in: s.url("quelle")))
        XCTAssertFalse(s.window.receive([FakePromise([.file("a.jpg")])], into: s.url("ziel")))
        XCTAssertEqual(s.center.jobs.count, 1)
        XCTAssertEqual(s.names("ziel"), ["x.txt", "y.txt"])
        waitUntil { s.question != nil }
        try XCTUnwrap(s.question).press(.keepGoing)
        s.dialogs.open[0].press(.skip)
        waitUntil { s.services.isSettled }
    }

    /// The field of a new folder would open by itself during the wait: no user action, so no beep.
    func testTheFieldOfANewFolderOpensWithoutABeepWhileTheAppQuits() throws {
        let s = try setup()
        var beeps = 0
        s.window.beep = { beeps += 1 }
        copyThatAsks(s)
        s.window.pendingNewFolder = (s.url("ziel"), "neu", true)
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        try s.scratch.folder("ziel/neu")
        s.window.reload()
        waitUntil { s.window.pendingNewFolder == nil }
        XCTAssertNil(s.window.renameSession)
        XCTAssertEqual(beeps, 0)
        waitUntil { s.question != nil }
        try XCTUnwrap(s.question).press(.keepGoing)
        s.dialogs.open[0].press(.skip)
        waitUntil { s.services.isSettled }
    }

    func testAJobThatHangsOnADriveDoesNotKeepTheAppFromQuitting() throws {
        let s = try setup(endLimit: 0.5)
        let hang = DispatchSemaphore(value: 0)
        defer { hang.signal() }
        s.center.hooks.beforeRun = { _ in hang.wait() }
        XCTAssertTrue(s.window.transfer([s.url("quelle/z.txt")], kind: .copy, into: s.url("ziel")))
        waitUntil { !s.center.jobs.isEmpty }
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { !s.replies.answers.isEmpty }
        XCTAssertEqual(s.replies.answers, [true])
        XCTAssertFalse(s.center.jobs.isEmpty, "the answer came without waiting for the drive")
        hang.signal()
        waitUntil { s.services.isSettled }
        XCTAssertEqual(s.replies.answers, [true], "exactly one answer")
    }

    // MARK: - Dock

    func testAQuestionWhileTheAppIsNotInFrontMakesTheDockIconJumpOnce() throws {
        let s = try setup()
        var active = true
        var jumps = 0
        s.services.dialogs.isAppActive = { active }
        s.services.dialogs.requestAttention = { jumps += 1 }
        copyThatAsks(s)
        XCTAssertEqual(jumps, 0, "the app was in front")
        active = false
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        XCTAssertEqual(jumps, 1, "the question before quitting")
        try XCTUnwrap(s.question).press(.keepGoing)
        XCTAssertTrue(s.window.transfer([s.url("quelle/x.txt")], kind: .copy, into: s.url("ziel")))
        s.dialogs.open[0].press(.skip)
        waitUntil { s.dialogs.open.count == 1 && s.dialogs.shown.count == 3 }
        XCTAssertEqual(jumps, 2, "once per question")
        s.dialogs.open[0].press(.skip)
        waitUntil { s.services.isSettled }
        XCTAssertEqual(jumps, 2)
    }

    /// A pack of an unreadable file, or an unpack of an unreadable archive, in "ziel": it waits at its question.
    private func archiveJobThatAsks(_ s: Setup, unpacking: Bool) throws {
        let name = unpacking ? "gesperrt.zip" : "gesperrt.txt"
        try s.scratch.file("ziel/" + name, size: 2)
        XCTAssertEqual(chmod(s.url("ziel/" + name).path, 0), 0)
        addTeardownBlock { chmod(s.url("ziel/" + name).path, 0o644) }
        s.window.reload()
        waitUntil { s.window.list.items.contains { $0.name == name } }
        let items = s.window.list.items.filter { $0.name == name }
        let folder = s.url("ziel")
        if unpacking { s.window.unpack(items, in: folder) } else { s.window.pack(items, in: folder) }
        waitUntil { s.dialogs.open.count == 1 }
    }

    func testTheQuestionNamesPackingAndUnpacking() throws {
        for (unpacking, title, keep) in [(false, "Es wird noch gepackt.", "Weiter packen"), (true, "Es wird noch entpackt.", "Weiter entpacken")] {
            let s = try setup()
            try archiveJobThatAsks(s, unpacking: unpacking)
            XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
            waitUntil { s.question != nil }
            let question = try XCTUnwrap(s.question)
            XCTAssertEqual(question.content.title, title)
            XCTAssertEqual(question.content.defaultButton?.title, keep)
            XCTAssertEqual(question.content.buttons.map(\.title), ["Abbrechen und beenden", keep])
            question.press(.quit)
            waitUntil { s.replies.answers == [true] }
        }
    }

    func testPackingAndUnpackingTogetherAreJustSomethingThatRuns() throws {
        let s = try setup()
        try archiveJobThatAsks(s, unpacking: false)
        try s.scratch.file("ziel/zweit.zip", size: 2)
        XCTAssertEqual(chmod(s.url("ziel/zweit.zip").path, 0), 0)
        addTeardownBlock { chmod(s.url("ziel/zweit.zip").path, 0o644) }
        s.window.reload()
        waitUntil { s.window.list.items.contains { $0.name == "zweit.zip" } }
        s.window.unpack(s.window.list.items.filter { $0.name == "zweit.zip" }, in: s.url("ziel"))
        waitUntil { s.center.jobs.count == 2 }
        XCTAssertEqual(s.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        XCTAssertEqual(s.question?.content.title, "Es läuft noch etwas.")
        s.question?.press(.quit)
        waitUntil { s.replies.answers == [true] }
    }
}
