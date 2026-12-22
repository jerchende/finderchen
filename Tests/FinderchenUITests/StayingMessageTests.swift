import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// A message at the end of a job that names something not done stays until the user's next action in its window,
/// and at least the usual time after that window was key. Plain success still goes after its time.
@MainActor
final class StayingMessageTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController

        func url(_ path: String) -> URL { scratch.url.appendingPathComponent(path) }
        var bar: StatusBar { window.list.statusBar }
        var dialogs: RecordingPresenter { services.recorded }
    }

    /// The window counts as key from the start, unless `key` is false; messages run out after a moment.
    private func setup(key: Bool = true) throws -> Setup {
        let scratch = try Scratch()
        try scratch.file("quelle/x.txt", size: 2)
        try scratch.file("ziel/x.txt", size: 1)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let target = scratch.url.appendingPathComponent("ziel")
        let window = manager.newWindow(at: target)
        window.waitForRows(of: target)
        window.list.statusBar.messageDuration = 0.05
        window.list.statusBar.isKey = { key }
        return Setup(scratch: scratch, services: services, manager: manager, window: window)
    }

    /// A key press in the window, as AppKit hands it over. Nothing takes "q", so the window beeps once: counted, not
    /// heard, and checked, so that another beep is noticed.
    private func press(in window: BrowserWindowController, file: StaticString = #filePath, line: UInt = #line) {
        let beeps = ExpectedBeeps(self)
        defer { XCTAssertEqual(beeps.count, 1, "one beep for the key nobody takes", file: file, line: line) }
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.window!.windowNumber,
            context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12)!
        window.window!.sendEvent(event)
    }

    /// How long a message stays without being kept: one shown on another window with the same time has gone.
    private func waitForTheUsualTime(_ s: Setup) {
        let other = s.manager.newWindow(at: s.url("quelle"))
        other.list.statusBar.messageDuration = s.bar.messageDuration
        other.list.statusBar.showMessage("kurz")
        waitUntil { other.list.statusBar.messageText == nil }
    }

    func testOnlyAnEndThatLeftSomethingBehindStays() {
        let urls = ["a.txt", "b.txt"].map { URL(fileURLWithPath: "/demo/" + $0) }
        func end(_ kind: JobKind = .transfer(.copy), _ change: (inout OperationOutcome) -> Void) -> JobEnd {
            var outcome = OperationOutcome()
            change(&outcome)
            return JobEnd(kind, requested: urls, outcome: outcome)
        }
        XCTAssertFalse(end { $0.placed = urls }.stays, "plain success")
        XCTAssertTrue(end { $0.placed = [urls[0]]; $0.skipped = [urls[1]] }.stays, "skipped")
        XCTAssertTrue(end { $0.placed = [urls[0]]; $0.vanished = [urls[1]] }.stays, "vanished")
        XCTAssertTrue(end(.transfer(.move)) { $0.placed = urls; $0.keptOriginals = urls }.stays, "originals kept")
        XCTAssertTrue(end { $0.placed = [urls[0]]; $0.isCancelled = true }.stays, "cancelled with a part done")
    }

    func testAMessageThatStaysGoesWithTheNextKeyPressInItsWindow() throws {
        let s = try setup()
        s.bar.showMessage("„b.txt“ übersprungen.", staysUntilSeen: true)
        waitForTheUsualTime(s)
        XCTAssertEqual(s.bar.messageText, "„b.txt“ übersprungen.")
        press(in: s.window)
        XCTAssertNil(s.bar.messageText)
    }

    func testAKeyPressInAnotherWindowLeavesIt() throws {
        let s = try setup()
        s.bar.showMessage("„b.txt“ übersprungen.", staysUntilSeen: true)
        let other = s.manager.newWindow(at: s.url("quelle"))
        waitForTheUsualTime(s)
        press(in: other)
        XCTAssertEqual(s.bar.messageText, "„b.txt“ übersprungen.")
    }

    func testANewMessageReplacesIt() throws {
        let s = try setup()
        s.bar.showMessage("„b.txt“ übersprungen.", staysUntilSeen: true)
        s.bar.showMessage("„c.txt“ kopiert.")
        waitUntil { s.bar.messageText == nil }
    }

    /// Shown while the window was in the background: it stays its time after the window comes to the front, also
    /// when the user acted in it before.
    func testItStaysTheUsualTimeAfterTheWindowWasKey() throws {
        let s = try setup(key: false)
        s.bar.showMessage("„b.txt“ übersprungen.", staysUntilSeen: true)
        press(in: s.window)
        waitForTheUsualTime(s)
        XCTAssertEqual(s.bar.messageText, "„b.txt“ übersprungen.", "never seen")
        s.bar.isKey = { true }
        s.window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: s.window.window))
        XCTAssertEqual(s.bar.messageText, "„b.txt“ übersprungen.", "not at once")
        waitUntil { s.bar.messageText == nil }
    }

    func testPlainSuccessGoesAfterItsTime() throws {
        let s = try setup()
        XCTAssertTrue(s.window.transfer([s.url("quelle/x.txt")], kind: .copy, into: s.url("quelle")))
        waitUntil { s.bar.messageText != nil }
        waitUntil { s.bar.messageText == nil }
    }

    func testASkipAtTheEndOfACopyStays() throws {
        let s = try setup()
        XCTAssertTrue(s.window.transfer([s.url("quelle/x.txt")], kind: .copy, into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
        s.dialogs.open[0].press(.skip)
        waitUntil { s.bar.messageText != nil }
        let text = s.bar.messageText
        XCTAssertEqual(text?.contains("übersprungen"), true, text ?? "")
        waitForTheUsualTime(s)
        XCTAssertEqual(s.bar.messageText, text)
        press(in: s.window)
        XCTAssertNil(s.bar.messageText)
    }

    func testAFileThatDidNotArriveStays() throws {
        let s = try setup()
        XCTAssertTrue(s.window.receive([FakePromise([.failure("b.jpg", writes: false)])], into: s.url("ziel")))
        waitUntil { s.bar.messageText == "„b.jpg“ ist nicht angekommen." }
        waitUntil { s.services.isSettled }
        waitForTheUsualTime(s)
        XCTAssertEqual(s.bar.messageText, "„b.jpg“ ist nicht angekommen.")
    }

    /// While the app quits, a text that no window can show opens no alert: it waits for the next window.
    func testWhileQuittingATextWithoutAWindowOpensNoAlert() throws {
        let s = try setup()
        var alerts: [String] = []
        s.manager.presentAlert = { alerts.append($0) }
        s.manager.quitter.reply = { _ in }
        XCTAssertTrue(s.window.transfer([s.url("quelle/x.txt")], kind: .copy, into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
        // The question about x.txt is handed on as a free panel once its window is gone.
        s.window.window?.close()
        waitUntil { s.dialogs.open.count == 1 && !s.dialogs.open[0].onWindow }
        let conflict = s.dialogs.open[0]
        XCTAssertEqual(s.manager.quitter.shouldTerminate(), .terminateLater)
        XCTAssertNotEqual(s.manager.quitter.phase, .idle)
        conflict.press(.skip)
        waitUntil { s.services.isSettled }
        waitUntil { !s.manager.lostMessages.isEmpty }
        XCTAssertEqual(alerts, [])
        let next = s.manager.newWindow(at: s.url("quelle"))
        XCTAssertEqual(next.list.statusBar.messageText, s.manager.lostMessages.last)
    }

    /// Without a quit going on, the alert is still the way for such a text.
    func testWithoutAQuitATextWithoutAWindowIsAnAlert() throws {
        let s = try setup()
        var alerts: [String] = []
        s.manager.presentAlert = { alerts.append($0) }
        XCTAssertTrue(s.window.transfer([s.url("quelle/x.txt")], kind: .copy, into: s.url("ziel")))
        waitUntil { s.dialogs.open.count == 1 }
        s.window.window?.close()
        waitUntil { s.dialogs.open.count == 1 && !s.dialogs.open[0].onWindow }
        s.dialogs.open[0].press(.skip)
        waitUntil { !s.manager.lostMessages.isEmpty }
        waitUntil { alerts == s.manager.lostMessages }
    }

    /// The alert comes a moment after the text: a window that opens meanwhile shows it instead.
    func testAWindowThatOpensBeforeTheAlertTakesItsText() throws {
        let s = try setup(key: false)
        var alerts: [String] = []
        s.manager.presentAlert = { alerts.append($0) }
        s.window.window?.close()
        s.manager.showOnAnyWindow("Etwas blieb liegen.", stays: true)
        let next = s.manager.newWindow(at: s.url("quelle"))
        waitUntil(5) { next.list.statusBar.messageText == "Etwas blieb liegen." }
        drainMainQueue()
        XCTAssertEqual(alerts, [], "shown once")
    }

    // MARK: - Handed on, and notices that stay

    func testAWindowThatClosesHandsItsStayingMessageOn() throws {
        let s = try setup(key: false)
        let other = s.manager.newWindow(at: s.url("quelle"))
        other.list.statusBar.isKey = { false }
        s.bar.showMessage("„b.jpg“ liegt in „Empfangene Dateien“.", staysUntilSeen: true)
        s.window.window?.close()
        XCTAssertEqual(other.list.statusBar.messageText, "„b.jpg“ liegt in „Empfangene Dateien“.")
        XCTAssertTrue(other.list.statusBar.holdsStayingMessage, "it stays there too")
    }

    func testAStayingMessageOfTheLastWindowWaitsForTheNextOne() throws {
        let s = try setup(key: false)
        var alerts: [String] = []
        s.manager.presentAlert = { alerts.append($0) }
        s.bar.showMessage("„b.jpg“ ist nicht angekommen.", staysUntilSeen: true)
        s.window.window?.close()
        XCTAssertEqual(alerts, [], "no alert for a window the user closed")
        let next = s.manager.newWindow(at: s.url("quelle"))
        XCTAssertEqual(next.list.statusBar.messageText, "„b.jpg“ ist nicht angekommen.")
    }

    /// The next window shows it as a notice; closed unseen, that one hands it on as well.
    func testANoticeOfAWindowThatClosesUnseenWaitsAgain() throws {
        let s = try setup(key: false)
        s.window.window?.close()
        s.manager.addNotice("Etwas blieb liegen.", stays: true)
        for _ in 0..<2 {
            let next = s.manager.newWindow(at: s.url("quelle"))
            next.list.statusBar.isKey = { false }
            XCTAssertEqual(next.list.statusBar.messageText, "Etwas blieb liegen.")
            next.window?.close()
            XCTAssertEqual(s.manager.pendingNotices, 1)
        }
    }

    func testAPlainMessageAndAClosingAtQuitAreNotHandedOn() throws {
        let s = try setup(key: false)
        let other = s.manager.newWindow(at: s.url("quelle"))
        s.bar.showMessage("kurz")
        s.window.window?.close()
        XCTAssertNil(other.list.statusBar.messageText)
        other.list.statusBar.showMessage("bleibt", staysUntilSeen: true)
        s.manager.prepareForQuit()
        other.window?.close()
        XCTAssertEqual(s.manager.pendingNotices, 0, "quitting: nothing waits for a next window")
    }

    func testAStayingNoticeTakesLaterNoticesWithItInsteadOfHoldingThemBack() throws {
        let s = try setup(key: false)
        s.manager.addNotice("Erstens.", stays: true)
        XCTAssertEqual(s.bar.messageText, "Erstens.")
        s.manager.addNotice("Zweitens.", stays: false)
        XCTAssertEqual(s.bar.messageText, "Erstens. Zweitens.", "shown together")
        XCTAssertEqual(s.manager.pendingNotices, 0)
        XCTAssertTrue(s.bar.holdsStayingMessage)
    }
}
