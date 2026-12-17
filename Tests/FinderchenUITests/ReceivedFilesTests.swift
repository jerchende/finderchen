import AppKit
import Darwin
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// A file that has arrived is never deleted unless the user said so: however the hand-off ends, it is placed, lies in
/// "Empfangene Dateien" in the target, or was given up by the user (✕, "Abbrechen", "Überspringen" for a taken
/// name). Each test looks at the disk at the end.
@MainActor
final class ReceivedFilesTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        /// On "ziel", which holds x.txt.
        let window: BrowserWindowController
        let replies: Replies

        func url(_ path: String) -> URL { scratch.url.appendingPathComponent(path) }
        func names(_ folder: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []).sorted()
        }
        var center: OperationCenter { services.operations }
        var dialogs: RecordingPresenter { services.recorded }
        var message: String? { window.list.statusBar.messageText }
        /// The question before quitting: the one free panel.
        var question: RecordingPresenter.Shown? { dialogs.open.first { !$0.onWindow } }
        /// Our folder in "ziel", while it is there.
        var ours: URL? { names("ziel").first(where: PartialNames.matches).map { url("ziel/\($0)") } }
    }

    final class Replies { var answers: [Bool] = [] }

    /// Locked files and folders without write permission, undone at the end so the scratch folder can go.
    private var undo: [() -> Void] = []

    override func tearDown() {
        for step in undo.reversed() { step() }
        undo = []
        super.tearDown()
    }

    private func setup() throws -> Setup {
        let scratch = try Scratch()
        try scratch.file("ziel/x.txt", size: 1)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        manager.isShowingJobs = { _ in true }
        let target = scratch.url.appendingPathComponent("ziel")
        let window = manager.newWindow(at: target)
        window.waitForRows(of: target)
        let replies = Replies()
        manager.quitter.reply = { replies.answers.append($0) }
        manager.quitter.settleTime = 0.2
        return Setup(scratch: scratch, services: services, manager: manager, window: window, replies: replies)
    }

    /// The reception is over, our folder gone or kept, and no job runs.
    private func done(_ s: Setup, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil(file: file, line: line) {
            s.services.receptions.count == 0 && s.services.isSettled && s.ours == nil
        }
    }

    /// Locks the file `name` in our folder right before the hand-off runs, so that moving it fails.
    private func lockBeforeTheHandOff(_ s: Setup, _ name: String) {
        let target = s.url("ziel")
        s.center.hooks.beforeRun = { _ in
            let ours = (try? FileManager.default.contentsOfDirectory(atPath: target.path))?.first(where: PartialNames.matches)
            guard let ours else { return }
            lchflags(target.path + "/" + ours + "/" + name, UInt32(UF_IMMUTABLE))
        }
        undo.append { [target] in
            for found in FileManager.default.enumerator(atPath: target.path)?.allObjects as? [String] ?? [] {
                lchflags(target.path + "/" + found, 0)
            }
        }
    }

    // MARK: - Kept

    /// The hand-off meets an eject mark (as during the eject's device await): kept and named, not lost.
    func testAHandOffRefusedByAnEjectMarkKeepsTheFile() throws {
        let s = try setup()
        let gate = Gate()
        defer { gate.open() }
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")], gate: gate)], into: s.url("ziel")))
        s.center.markEjecting(s.url("ziel"), device: nil, name: "USB")
        gate.open()
        done(s)
        s.center.unmarkEjecting(s.url("ziel"))
        XCTAssertEqual(s.names("ziel"), ["Empfangene Dateien", "x.txt"])
        XCTAssertEqual(s.names("ziel/Empfangene Dateien"), ["shot.png"])
        waitUntil { s.message?.contains("„shot.png“ liegt in „Empfangene Dateien“.") == true }
    }

    func testSeveralKeptFilesAreCountedAndATakenFolderNameIsLeftAlone() throws {
        let s = try setup()
        try s.scratch.folder("ziel/Empfangene Dateien")
        let gate = Gate()
        defer { gate.open() }
        let promise = FakePromise([.file("a.jpg"), .file("b.jpg"), .file("c.jpg")], gate: gate)
        XCTAssertTrue(s.window.receive([promise], into: s.url("ziel")))
        s.center.markEjecting(s.url("ziel"), device: nil, name: "USB")
        gate.open()
        done(s)
        s.center.unmarkEjecting(s.url("ziel"))
        XCTAssertEqual(s.names("ziel"), ["Empfangene Dateien", "Empfangene Dateien 2", "x.txt"])
        XCTAssertEqual(s.names("ziel/Empfangene Dateien"), [])
        XCTAssertEqual(s.names("ziel/Empfangene Dateien 2"), ["a.jpg", "b.jpg", "c.jpg"])
        waitUntil { s.message?.contains("3 Dateien liegen in „Empfangene Dateien 2“.") == true }
    }

    /// The target folder goes away before the hand-off: the files cannot be placed nor given a name in the target;
    /// they are named, and our folder stays where it went.
    func testATargetMovedAwayKeepsOurFolderAndNamesTheFiles() throws {
        let s = try setup()
        let gate = Gate()
        defer { gate.open() }
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")], gate: gate)], into: s.url("ziel")))
        // The file has arrived; the target goes right before the hand-off runs.
        let (from, to) = (s.url("ziel"), s.url("weg"))
        s.center.hooks.beforeRun = { _ in try? FileManager.default.moveItem(at: from, to: to) }
        gate.open()
        waitUntil { s.services.receptions.count == 0 && s.services.isSettled || !s.dialogs.open.isEmpty }
        // A failure question, if any, is answered "Überspringen" by the user: that gives up nothing.
        for question in s.dialogs.open where question.onWindow { question.press(.skip) }
        waitUntil { s.services.receptions.count == 0 && s.services.isSettled }
        let ours = try XCTUnwrap(s.names("weg").first(where: PartialNames.matches))
        XCTAssertEqual(s.names("weg/\(ours)"), ["shot.png"])
        waitUntil { s.message?.contains("„shot.png“ ist nicht angekommen.") == true }
    }

    /// The target loses its write permission before the hand-off: nothing can go there, so the file is named and
    /// our folder stays.
    func testATargetWithoutWritePermissionKeepsOurFolderAndNamesTheFile() throws {
        let s = try setup()
        let gate = Gate()
        defer { gate.open() }
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")], gate: gate)], into: s.url("ziel")))
        let target = s.url("ziel").path
        s.center.hooks.beforeRun = { _ in chmod(target, 0o555) }
        undo.append { chmod(target, 0o755) }
        gate.open()
        waitUntil { s.services.receptions.count == 0 && s.services.isSettled || !s.dialogs.open.isEmpty }
        for question in s.dialogs.open where question.onWindow { question.press(.skip) }
        waitUntil { s.services.receptions.count == 0 && s.services.isSettled }
        let ours = try XCTUnwrap(s.ours)
        XCTAssertEqual(s.names("ziel/\(ours.lastPathComponent)"), ["shot.png"])
        XCTAssertFalse(s.names("ziel").contains("Empfangene Dateien"))
        waitUntil { s.message?.contains("„shot.png“ ist nicht angekommen.") == true }
    }

    /// A failure question answered by the app while it quits gives up nothing: the file is kept.
    func testAFailureAnsweredWhileQuittingKeepsTheFile() throws {
        let s = try setup()
        lockBeforeTheHandOff(s, "shot.png")
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")])], into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertEqual(s.manager.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { s.replies.answers == [true] }
        XCTAssertEqual(s.names("ziel"), ["Empfangene Dateien", "x.txt"])
        XCTAssertEqual(s.names("ziel/Empfangene Dateien"), ["shot.png"])
    }

    // MARK: - Given up by the user

    func testTheUsersCrossLetsTheFilesGo() throws {
        let s = try setup()
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        s.center.hooks.beforeRun = { _ in hold.wait() }
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")])], into: s.url("ziel")))
        waitUntil { !s.center.jobs.isEmpty }
        let id = try XCTUnwrap(s.center.jobs.first?.id)
        s.manager.perform(.cancel, on: .job(id))
        hold.signal()
        done(s)
        XCTAssertEqual(s.names("ziel"), ["x.txt"])
    }

    func testTheUsersSkipForATakenNameLetsThatFileGo() throws {
        let s = try setup()
        XCTAssertTrue(s.window.receive([FakePromise([.file("x.txt"), .file("shot.png")])], into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.skip)
        done(s)
        XCTAssertEqual(s.names("ziel"), ["shot.png", "x.txt"])
        XCTAssertEqual(try String(contentsOf: s.url("ziel/x.txt"), encoding: .utf8).count, 1, "the old one stays")
    }

    /// Answers the open question about `name` (a taken name or a failure) the way the user would.
    private func answer(_ s: Setup, about name: String, _ choice: DialogChoice, forAll: Bool = false) {
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertTrue(s.dialogs.open.first?.content.title.contains(name) == true, "\(String(describing: s.dialogs.open.first?.content.title))")
        s.dialogs.open.first?.press(choice, forAll: forAll)
        waitUntil { s.dialogs.open.allSatisfy { !$0.content.title.contains(name) } || s.dialogs.open.isEmpty }
    }

    /// The probe of the review: "Beide behalten" for x.txt, whose move then fails, and "Überspringen" for all for
    /// a.txt (b.txt follows it): x.txt is kept, a.txt and b.txt go, and the message says so.
    func testSkipForAllLetsGoOnlyWhatItSkippedNotAFileKeptBothThatFailed() throws {
        let s = try setup()
        try Data("alt".utf8).write(to: s.url("ziel/a.txt"))
        try Data("alt".utf8).write(to: s.url("ziel/b.txt"))
        lockBeforeTheHandOff(s, "x.txt")
        XCTAssertTrue(s.window.receive([FakePromise([.file("x.txt"), .file("a.txt"), .file("b.txt")])], into: s.url("ziel")))
        answer(s, about: "x.txt", .keepBoth)
        answer(s, about: "a.txt", .skip, forAll: true)
        answer(s, about: "x.txt", .skip)  // the failure of the move: gives up nothing
        done(s)
        XCTAssertEqual(s.names("ziel"), ["Empfangene Dateien", "a.txt", "b.txt", "x.txt"])
        XCTAssertEqual(s.names("ziel/Empfangene Dateien"), ["x.txt"])
        XCTAssertEqual(try String(contentsOf: s.url("ziel/a.txt"), encoding: .utf8), "alt")
        XCTAssertEqual(try String(contentsOf: s.url("ziel/b.txt"), encoding: .utf8), "alt")
        waitUntil { s.message?.contains("„x.txt“ liegt in „Empfangene Dateien“.") == true }
        XCTAssertTrue(s.message?.contains("Übersprungen: „a.txt“ und „b.txt“.") == true, "\(String(describing: s.message))")
        XCTAssertFalse(s.message?.contains("geblieben") == true, "\(String(describing: s.message))")
    }

    /// A merged folder whose inner item failed is not given up, also when "Überspringen" for all was given for a
    /// file before.
    func testAMergedFolderWithAnInnerFailureIsKept() throws {
        let s = try setup()
        try Data("alt".utf8).write(to: s.url("ziel/a.txt"))
        try s.scratch.file("ziel/d/alt.txt", size: 1)
        lockBeforeTheHandOff(s, "d/y.txt")
        let promise = FakePromise([.file("a.txt"), .folder("d", files: ["y.txt"])])
        XCTAssertTrue(s.window.receive([promise], into: s.url("ziel")))
        answer(s, about: "a.txt", .skip, forAll: true)
        answer(s, about: "d", .merge)
        answer(s, about: "y.txt", .skip)  // the failure inside: gives up nothing
        done(s)
        XCTAssertEqual(s.names("ziel"), ["Empfangene Dateien", "a.txt", "d", "x.txt"])
        XCTAssertEqual(s.names("ziel/Empfangene Dateien"), ["d"])
        XCTAssertEqual(s.names("ziel/Empfangene Dateien/d"), ["y.txt"])
        XCTAssertEqual(s.names("ziel/d"), ["alt.txt"])
    }

    /// What lands in our folder unreported during the hand-off goes when the rest is kept, and is named.
    func testAnUnreportedFileRemovedWhileKeepingIsNamed() throws {
        let s = try setup()
        let target = s.url("ziel")
        // Before the hand-off looks: the eject mark ends it before it runs.
        s.center.hooks.beforePrepare = { _ in
            guard let ours = (try? FileManager.default.contentsOfDirectory(atPath: target.path))?.first(where: PartialNames.matches)
            else { return }
            try? Data("geist".utf8).write(to: target.appendingPathComponent("\(ours)/geist.txt"))
        }
        let gate = Gate()
        defer { gate.open() }
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")], gate: gate)], into: target))
        s.center.markEjecting(target, device: nil, name: "USB")
        gate.open()
        done(s)
        s.center.unmarkEjecting(target)
        XCTAssertEqual(s.names("ziel/Empfangene Dateien"), ["shot.png"])
        waitUntil { s.message?.contains("„geist.txt“ ist nicht angekommen.") == true }
    }

    /// The message of the end stays, and the sentence about "Empfangene Dateien" is added to it.
    func testTheEndMessageStaysAndTheKeptFileIsAdded() throws {
        let s = try setup()
        lockBeforeTheHandOff(s, "b.jpg")
        XCTAssertTrue(s.window.receive([FakePromise([.file("a.jpg"), .file("b.jpg")])], into: s.url("ziel")))
        answer(s, about: "b.jpg", .skip)
        done(s)
        XCTAssertEqual(s.names("ziel"), ["Empfangene Dateien", "a.jpg", "x.txt"])
        waitUntil { s.message == "„a.jpg“ abgelegt. „b.jpg“ liegt in „Empfangene Dateien“." }
    }

    /// Our folder is gone when the hand-off ends: only what was not placed is named.
    func testWhenOurFolderIsGoneOnlyWhatWasNotPlacedIsNamed() throws {
        let s = try setup()
        lockBeforeTheHandOff(s, "b.jpg")
        XCTAssertTrue(s.window.receive([FakePromise([.file("a.jpg"), .file("b.jpg")])], into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
        let ours = try XCTUnwrap(s.ours)
        try FileManager.default.moveItem(at: ours, to: s.url("weg"))
        answer(s, about: "b.jpg", .skip)
        waitUntil { s.services.receptions.count == 0 && s.services.isSettled }
        XCTAssertEqual(s.names("ziel"), ["a.jpg", "x.txt"])
        XCTAssertEqual(s.names("weg"), ["b.jpg"])
        waitUntil { s.message?.contains("„b.jpg“ ist nicht angekommen.") == true }
        XCTAssertFalse(s.message?.contains("„a.jpg“ ist nicht") == true, "\(String(describing: s.message))")
        XCTAssertFalse(s.message?.contains("Nicht angekommen") == true, "\(String(describing: s.message))")
    }

    // MARK: - Every end

    private enum Fate: String { case placed, kept, gone }

    /// One file that has arrived, through every end: placed, in "Empfangene Dateien", or let go by the user.
    func testEveryEndPlacesKeepsOrLetsGoByTheUser() throws {
        typealias Case = (name: String, file: String, run: (Setup) throws -> Void, fate: Fate)
        let question = { (choice: DialogChoice) in { (s: Setup) in
            waitUntil { s.dialogs.open.count == 1 }
            s.dialogs.open[0].press(choice)
        } }
        let cases: [Case] = [
            ("placed", "shot.png", { _ in }, .placed),
            ("taken, keep both", "x.txt", question(.keepBoth), .placed),
            ("taken, skip by the user", "x.txt", question(.skip), .gone),
            ("taken, cancel by the user", "x.txt", question(.cancel), .gone),
            ("failure, skip by the user", "locked.png", question(.skip), .kept),
            ("failure, cancel by the user", "locked.png", question(.cancel), .gone),
            ("taken, answered while quitting", "x.txt", { s in
                waitUntil { s.dialogs.open.count == 1 }
                XCTAssertEqual(s.manager.quitter.shouldTerminate(), .terminateLater)
                waitUntil { s.question != nil }
                try XCTUnwrap(s.question).press(.quit)
                waitUntil { s.replies.answers == [true] }
            }, .placed),
            ("failure, answered while quitting", "locked.png", { s in
                waitUntil { s.dialogs.open.count == 1 }
                XCTAssertEqual(s.manager.quitter.shouldTerminate(), .terminateLater)
                waitUntil { s.question != nil }
                try XCTUnwrap(s.question).press(.quit)
                waitUntil { s.replies.answers == [true] }
            }, .kept),
        ]
        for item in cases {
            let s = try setup()
            if item.file == "locked.png" { lockBeforeTheHandOff(s, item.file) }
            XCTAssertTrue(s.window.receive([FakePromise([.file(item.file)])], into: s.url("ziel")), item.name)
            try item.run(s)
            done(s)
            let fate: Fate
            if s.names("ziel/Empfangene Dateien") == [item.file] {
                fate = .kept
            } else if item.file == "x.txt" ? s.names("ziel").contains("x 2.txt") : s.names("ziel").contains(item.file) {
                fate = .placed
            } else {
                fate = .gone
            }
            XCTAssertEqual(fate, item.fate, item.name)
            for step in undo.reversed() { step() }
            undo = []
        }
    }

    // MARK: - Paused

    /// The probe of the review: a hand-off asks, the user pauses it, then "Abbrechen und beenden": it goes on.
    func testAPausedHandOffGoesOnAtCancelAndQuit() throws {
        let s = try setup()
        XCTAssertTrue(s.window.receive([FakePromise([.file("x.txt")])], into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
        let id = try XCTUnwrap(s.center.jobs.first?.id)
        s.center.pause(id)
        XCTAssertEqual(s.manager.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        var namesAtAnswer: [[String]] = []
        s.manager.quitter.reply = { answer in
            s.replies.answers.append(answer)
            namesAtAnswer.append(s.names("ziel"))
        }
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { !s.replies.answers.isEmpty }
        XCTAssertEqual(s.replies.answers, [true])
        XCTAssertEqual(namesAtAnswer, [["x 2.txt", "x.txt"]])
    }

    /// A hand-off waiting on its lane behind a paused one goes on too.
    func testAHandOffWaitingBehindAPausedOneGoesOnAtCancelAndQuit() throws {
        let s = try setup()
        let entered = Box()
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        let firstID = Box()
        s.center.hooks.beforeRun = { id in
            if firstID.take(id) {
                _ = entered.take(id)
                hold.wait()
            }
        }
        XCTAssertTrue(s.window.receive([FakePromise([.file("a.jpg")])], into: s.url("ziel")))
        // Paused only once it holds its lane: paused while it still prepares, it would wait there, and the hook
        // would hold the second hand-off instead.
        waitUntil { entered.isTaken }
        let first = try XCTUnwrap(s.center.jobs.first?.id)
        s.center.pause(first)
        hold.signal()
        // The second hand-off goes to the same lane, behind the paused one.
        XCTAssertTrue(s.window.receive([FakePromise([.file("shot.png")])], into: s.url("ziel")))
        waitUntil { s.center.jobs.count == 2 }
        if s.center.jobs.count != 2 {
            XCTFail("jobs \(s.center.jobs.map(\.id)), receptions \(s.services.receptions.waiting), \(s.names("ziel"))")
        }
        XCTAssertEqual(s.manager.quitter.shouldTerminate(), .terminateLater)
        waitUntil { s.question != nil }
        var namesAtAnswer: [[String]] = []
        s.manager.quitter.reply = { answer in
            s.replies.answers.append(answer)
            namesAtAnswer.append(s.names("ziel"))
        }
        try XCTUnwrap(s.question).press(.quit)
        waitUntil { !s.replies.answers.isEmpty }
        XCTAssertEqual(s.replies.answers, [true])
        XCTAssertEqual(namesAtAnswer, [["a.jpg", "shot.png", "x.txt"]])
    }

    /// The first job id the hook sees, once.
    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var seen = false
        var isTaken: Bool {
            lock.lock()
            defer { lock.unlock() }
            return seen
        }
        func take(_ id: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if seen { return false }
            seen = true
            return true
        }
    }
}
