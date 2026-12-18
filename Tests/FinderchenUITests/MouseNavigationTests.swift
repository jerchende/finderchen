import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The back and forward buttons of a mouse, and the swipe: they step through the history of the window they reach,
/// like Back and Forward in the menu. No window is shown; the events are made and handed to the window.
@MainActor
final class MouseNavigationTests: XCTestCase {
    private struct Setup {
        let scratch: Scratch
        let manager: WindowManager
        let window: BrowserWindowController
        let other: BrowserWindowController
        let a: URL
        let sub: URL
    }

    private func setup() throws -> Setup {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let sub = try scratch.folder("a/sub")
        try scratch.file("a/one.txt", size: 3)
        let manager = WindowManager(services: try testServices(scratch), showsWindows: false)
        let window = manager.newWindow(at: a)
        window.waitForRows(of: a)
        let other = manager.newWindow(at: a)
        other.waitForRows(of: a)
        window.go(to: sub)
        window.waitForRows(of: sub)
        for controller in [window, other] { controller.window?.contentView?.layoutSubtreeIfNeeded() }
        return Setup(scratch: scratch, manager: manager, window: window, other: other, a: a, sub: sub)
    }

    /// A press of mouse button `number` (0 left, 1 right, 2 middle, 3 back, 4 forward) as the system delivers it.
    private func press(_ number: Int64, in controller: BrowserWindowController) throws {
        let source = CGEventSource(stateID: .privateState)
        let cg = try XCTUnwrap(CGEvent(
            mouseEventSource: source, mouseType: .otherMouseDown, mouseCursorPosition: .zero,
            mouseButton: try XCTUnwrap(CGMouseButton(rawValue: UInt32(number)))))
        cg.setIntegerValueField(.mouseEventButtonNumber, value: number)
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        XCTAssertEqual(event.buttonNumber, Int(number))
        try XCTUnwrap(controller.window).sendEvent(event)
    }

    func testTheBackAndForwardButtonsStepThroughTheHistoryOfTheirWindow() throws {
        let s = try setup()
        try press(3, in: s.window)
        s.window.waitForRows(of: s.a)
        try press(4, in: s.window)
        s.window.waitForRows(of: s.sub)
        XCTAssertTrue(s.other.model.folder.isSamePlace(as: s.a), "the other window stays")
        XCTAssertFalse(s.other.history.canGoBack)
    }

    func testOtherButtonsDoNotNavigate() throws {
        let s = try setup()
        try press(2, in: s.window)
        drainMainQueue()
        XCTAssertTrue(s.window.history.canGoBack)
        XCTAssertTrue(s.window.model.requestedFolder.isSamePlace(as: s.sub))
    }

    func testBackWithoutHistoryDoesNothing() throws {
        let s = try setup()
        let session = try XCTUnwrap({ () -> RenameSession? in
            s.other.list.showSelection(["one.txt"])
            s.other.renameSelection(nil)
            return s.other.renameSession
        }())
        try press(3, in: s.other)
        drainMainQueue()
        XCTAssertTrue(s.other.renameSession === session, "nothing to go back to: the field stays, as with the menu")
    }

    func testTheButtonCommitsAnOpenRenameLikeTheCommand() throws {
        let s = try setup()
        s.window.go(to: s.a)
        s.window.waitForRows(of: s.a)
        s.window.list.showSelection(["one.txt"])
        s.window.renameSelection(nil)
        let session = try XCTUnwrap(s.window.renameSession)
        let editor = try XCTUnwrap(session.field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("two.txt", replacementRange: editor.selectedRange)
        try press(3, in: s.window)
        s.window.waitForRows(of: s.sub)
        waitUntil { FileManager.default.fileExists(atPath: s.a.appendingPathComponent("two.txt").path) }
        XCTAssertNil(s.window.renameSession)
    }

    /// A sheet on the window: the buttons and the swipe do nothing, like the menu commands that the sheet blocks.
    /// The sheet is the seam's answer: a real one would put the window on screen.
    func testNothingStepsWhileASheetIsAttached() throws {
        let s = try setup()
        let window = try XCTUnwrap(s.window.window as? BrowserWindow)
        var sheet = true
        window.hasSheet = { sheet }
        try press(3, in: s.window)
        window.swiped(deltaX: 1)
        drainMainQueue()
        XCTAssertTrue(s.window.model.requestedFolder.isSamePlace(as: s.sub))
        XCTAssertTrue(s.window.history.canGoBack)
        sheet = false
        window.swiped(deltaX: 1)
        s.window.waitForRows(of: s.a)
        try press(4, in: s.window)
        s.window.waitForRows(of: s.sub)
    }

    func testTheWindowHandsASwipeOn() throws {
        let s = try setup()
        let window = try XCTUnwrap(s.window.window as? BrowserWindow)
        XCTAssertFalse(window.hasSheet(), "no sheet on a new window")
        window.swiped(deltaX: 1)
        s.window.waitForRows(of: s.a)
        window.swiped(deltaX: -1)
        s.window.waitForRows(of: s.sub)
    }

    func testASwipeStepsLikeTheButtons() throws {
        let s = try setup()
        s.window.swiped(deltaX: 1)
        s.window.waitForRows(of: s.a)
        s.window.swiped(deltaX: -1)
        s.window.waitForRows(of: s.sub)
        s.window.swiped(deltaX: 0)
        drainMainQueue()
        XCTAssertTrue(s.window.model.requestedFolder.isSamePlace(as: s.sub))
    }
}
