import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

@MainActor
final class FakePanel: PreviewPanel {
    var isOpen = false
    var reloads = 0
    var shown = 0
    func present() { isOpen = true; shown += 1 }
    func dismiss() { isOpen = false }
    func reload() { reloads += 1 }
    func release(_ owner: AnyObject) {}
}

@MainActor
final class PreviewTests: XCTestCase {
    private struct Setup {
        let controller: PreviewController
        let panel: FakePanel
        var selected: [FileItem]
        var moves: [Int]
    }

    private final class State {
        var selected: [FileItem] = []
        var moves: [Int] = []
    }

    private func make() -> (PreviewController, FakePanel, State) {
        let panel = FakePanel()
        let state = State()
        let controller = PreviewController(panel: panel)
        controller.selection = { (URL(fileURLWithPath: "/tmp/demo", isDirectory: true), state.selected) }
        controller.moveSelection = { state.moves.append($0) }
        return (controller, panel, state)
    }

    private func key(_ code: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }

    func testNothingHappensWithoutSelection() {
        let (controller, panel, _) = make()
        controller.toggle()
        XCTAssertFalse(panel.isOpen)
    }

    func testToggleOpensAndClosesWithSelection() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        XCTAssertTrue(panel.isOpen)
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 1)
        controller.toggle()
        XCTAssertFalse(panel.isOpen)
    }

    func testPreviewFollowsSelection() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        state.selected = [file("b.txt"), file("c.txt")]
        controller.selectionChanged()
        XCTAssertTrue(panel.isOpen)
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 2)
        XCTAssertEqual(controller.previewItemURLs.map(\.path), ["/tmp/demo/b.txt", "/tmp/demo/c.txt"])
        XCTAssertGreaterThan(panel.reloads, 0)
        state.selected = []
        controller.selectionChanged()
        XCTAssertFalse(panel.isOpen)
    }

    func testSameSelectionDoesNotReloadThePanel() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        let before = panel.reloads
        controller.selectionChanged()
        XCTAssertEqual(panel.reloads, before)
    }

    func testClosedPanelStaysClosedWhenSelectionChanges() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.selectionChanged()
        XCTAssertFalse(panel.isOpen)
        XCTAssertEqual(panel.shown, 0)
    }

    func testFoldersGetNoTrailingSlashSurprises() {
        let (controller, _, state) = make()
        state.selected = [folder("dir")]
        controller.toggle()
        XCTAssertEqual(controller.previewItemURLs.map(\.path), ["/tmp/demo/dir"])
    }

    func testSpaceAndCommandYInThePanelClose() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        XCTAssertTrue(controller.handle(key(49)))
        XCTAssertFalse(panel.isOpen)
        controller.toggle()
        XCTAssertTrue(controller.handle(key(16, modifiers: .command)))
        XCTAssertFalse(panel.isOpen)
    }

    func testArrowsMoveTheListSelectionForASingleItem() {
        let (controller, _, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        XCTAssertTrue(controller.handle(key(125)))
        XCTAssertTrue(controller.handle(key(126)))
        XCTAssertEqual(state.moves, [1, -1])
    }

    func testArrowsPageForSeveralItems() {
        let (controller, _, state) = make()
        state.selected = [file("a.txt"), file("b.txt")]
        controller.toggle()
        XCTAssertFalse(controller.handle(key(125)))
        XCTAssertFalse(controller.handle(key(126)))
        XCTAssertTrue(state.moves.isEmpty)
    }

    func testOtherKeysAreLeftToThePanel() {
        let (controller, _, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        XCTAssertFalse(controller.handle(key(0)))
        XCTAssertFalse(controller.handle(key(49, modifiers: .shift)))
    }

    func testWindowCloseClosesAndReleases() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        controller.windowWillClose()
        XCTAssertFalse(panel.isOpen)
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 0)
    }

    func testControlIsRefusedWithoutSelection() {
        let (controller, _, state) = make()
        XCTAssertFalse(controller.acceptsControl)
        state.selected = [file("a.txt")]
        XCTAssertTrue(controller.acceptsControl)
    }

    func testGeometryComesFromTheProviders() {
        let (controller, _, state) = make()
        let item = file("a.txt")
        state.selected = [item]
        controller.toggle()
        controller.iconFrame = { $0.name == "a.txt" ? NSRect(x: 1, y: 2, width: 16, height: 16) : nil }
        XCTAssertEqual(controller.sourceFrame(for: controller.previewItems[0]), NSRect(x: 1, y: 2, width: 16, height: 16))
        controller.iconFrame = { _ in nil }
        XCTAssertEqual(controller.sourceFrame(for: controller.previewItems[0]), .zero)
    }
}

@MainActor
final class WindowPreviewTests: XCTestCase {
    private func controller(at folder: URL, _ services: Services) -> BrowserWindowController {
        let window = BrowserWindowController(folder: folder, select: [], services: services)
        window.waitForRows(of: folder)
        return window
    }

    func testPreviewFollowsTheSelectionOfTheWindowAndClosesWhenItNavigates() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        try scratch.file("a/two.txt")
        let b = try scratch.folder("b")
        let window = controller(at: a, try testServices(scratch))
        let panel = FakePanel()
        window.preview.panel = panel
        window.togglePreview(nil)
        XCTAssertFalse(panel.isOpen, "nothing selected")
        window.list.table.selectRowIndexes([0], byExtendingSelection: false)
        window.togglePreview(nil)
        XCTAssertTrue(panel.isOpen)
        XCTAssertEqual(window.preview.previewItemURLs.map(\.lastPathComponent), ["one.txt"])
        window.list.table.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertEqual(window.preview.previewItemURLs.map(\.lastPathComponent), ["two.txt"])
        window.go(to: b)
        window.waitForRows(of: b)
        XCTAssertFalse(panel.isOpen, "no selection in the new folder")
    }

    func testPreviewMenuItemIsEnabledWithSelectionOrOpenPanel() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        let window = controller(at: a, try testServices(scratch))
        let panel = FakePanel()
        window.preview.panel = panel
        let item = NSMenuItem(title: "Vorschau", action: #selector(BrowserActions.togglePreview(_:)), keyEquivalent: "y")
        XCTAssertFalse(window.validateMenuItem(item))
        window.list.table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertTrue(window.validateMenuItem(item))
    }

    func testClosingTheWindowClosesThePreview() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        let window = controller(at: a, try testServices(scratch))
        let panel = FakePanel()
        window.preview.panel = panel
        window.list.table.selectRowIndexes([0], byExtendingSelection: false)
        window.togglePreview(nil)
        XCTAssertTrue(panel.isOpen)
        window.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertFalse(panel.isOpen)
    }

    func testIconFrameOnlyForVisibleRows() throws {
        let h = Harness((0..<200).map { file("f\($0).txt") })
        h.open(waitingFor: 200)
        XCTAssertNotNil(h.list.iconFrameOnScreen(of: "f0.txt"))
        XCTAssertNil(h.list.iconFrameOnScreen(of: "f199.txt"))
        XCTAssertNil(h.list.iconFrameOnScreen(of: "missing"))
    }

    func testMoveSelectionByOne() throws {
        let h = Harness([file("a"), file("b"), file("c")])
        h.open(waitingFor: 3)
        h.list.table.selectRowIndexes([0], byExtendingSelection: false)
        h.list.moveSelection(by: 1)
        XCTAssertEqual(h.selectedNames, ["b"])
        h.list.moveSelection(by: 5)
        XCTAssertEqual(h.selectedNames, ["c"])
        h.list.moveSelection(by: -1)
        XCTAssertEqual(h.selectedNames, ["b"])
    }
}
