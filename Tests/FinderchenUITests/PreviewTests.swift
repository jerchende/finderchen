import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// One panel shared by several controllers, handing control over as AppKit does. Owners are
/// tracked by identity only, so a dangling reference shows up as an owner that was not cleared.
@MainActor
final class FakePanel: PreviewPanel {
    var isVisible = false
    var isOpen: Bool { isVisible }
    private(set) var dataSourceID: ObjectIdentifier?
    private(set) var delegateID: ObjectIdentifier?
    private weak var current: PreviewController?
    var reloads = 0
    var shown = 0
    /// False models a panel that nobody takes.
    var callsBegin = true
    var hasController: Bool { dataSourceID != nil }

    func isControlled(by owner: AnyObject) -> Bool { dataSourceID == ObjectIdentifier(owner) }

    func present(for owner: PreviewController) {
        isVisible = true
        shown += 1
        if callsBegin { handOver(to: owner, endFirst: true) }
    }

    /// The key window changed to the one of `next`: AppKit sends end to the old controller and
    /// begin to the new one, in either order. A window that does not accept leaves no controller.
    func handOver(to next: PreviewController, endFirst: Bool) {
        let old = current
        guard next.acceptsControl else {
            old?.endControl()
            isVisible = false
            return
        }
        if endFirst { old?.endControl() }
        current = next
        next.beginControl()
        if !endFirst { old?.endControl() }
    }

    func attach(_ owner: PreviewController) {
        dataSourceID = ObjectIdentifier(owner)
        delegateID = ObjectIdentifier(owner)
        current = owner
    }

    func detach(_ owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        if dataSourceID == id { dataSourceID = nil }
        if delegateID == id { delegateID = nil }
    }

    func dismiss() { isVisible = false }
    func reload() { reloads += 1 }

    func release(_ owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        let ours = dataSourceID == id || delegateID == id
        detach(owner)
        if ours { isVisible = false }
    }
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

    private func make(panel shared: FakePanel? = nil) -> (PreviewController, FakePanel, State) {
        let panel = shared ?? FakePanel()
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

    func testSpaceOpensClosesAndOpensAgainWithTheSameSelection() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        controller.toggle()
        XCTAssertFalse(panel.isOpen)
        controller.toggle()
        XCTAssertTrue(panel.isOpen)
        XCTAssertEqual(panel.shown, 2)
        XCTAssertEqual(controller.previewItemURLs.map(\.path), ["/tmp/demo/a.txt"])
    }

    func testShowOpensGivenItemsAndFollowsTheSelectionAfterwards() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        controller.show([file("b.txt")], in: URL(fileURLWithPath: "/tmp/other", isDirectory: true))
        XCTAssertTrue(panel.isOpen, "an open panel stays open")
        XCTAssertEqual(controller.previewItemURLs.map(\.path), ["/tmp/other/b.txt"])
        state.selected = [file("c.txt")]
        controller.selectionChanged()
        XCTAssertEqual(controller.previewItemURLs.map(\.path), ["/tmp/demo/c.txt"])
    }

    func testShowOpensAClosedPanel() {
        let (controller, panel, _) = make()
        controller.show([file("b.txt")], in: URL(fileURLWithPath: "/tmp/other", isDirectory: true))
        XCTAssertTrue(panel.isOpen)
        controller.show([], in: URL(fileURLWithPath: "/tmp"))
        XCTAssertTrue(panel.isOpen)
    }

    private func two() -> (a: PreviewController, b: PreviewController, panel: FakePanel, stateA: State, stateB: State) {
        let panel = FakePanel()
        let (a, _, stateA) = make(panel: panel)
        let (b, _, stateB) = make(panel: panel)
        return (a, b, panel, stateA, stateB)
    }

    func testAnotherWindowTakesOverAndFollowsItsOwnSelection() {
        let s = two()
        s.stateA.selected = [file("a.txt")]
        s.stateB.selected = [file("b.txt")]
        s.a.toggle()
        XCTAssertTrue(s.a.isOpen)
        XCTAssertFalse(s.b.isOpen)
        s.b.toggle()
        XCTAssertTrue(s.b.isOpen)
        XCTAssertFalse(s.a.isOpen)
        XCTAssertEqual(s.b.previewItemURLs.map(\.lastPathComponent), ["b.txt"])
        s.stateB.selected = [file("c.txt"), file("d.txt")]
        s.b.selectionChanged()
        XCTAssertEqual(s.b.previewItemURLs.map(\.lastPathComponent), ["c.txt", "d.txt"])
    }

    func testSwitchingWindowsKeepsThePanelOpenInEitherOrder() {
        for endFirst in [true, false] {
            let s = two()
            s.stateA.selected = [file("a.txt")]
            s.stateB.selected = [file("b.txt")]
            s.a.toggle()
            s.panel.handOver(to: s.b, endFirst: endFirst)
            XCTAssertTrue(s.panel.isVisible, "endFirst \(endFirst)")
            XCTAssertTrue(s.panel.isControlled(by: s.b))
            XCTAssertFalse(s.panel.isControlled(by: s.a))
            XCTAssertEqual(s.b.previewItemURLs.map(\.lastPathComponent), ["b.txt"])
            s.panel.handOver(to: s.a, endFirst: endFirst)
            XCTAssertTrue(s.panel.isVisible)
            XCTAssertTrue(s.panel.isControlled(by: s.a))
            XCTAssertEqual(s.a.previewItemURLs.map(\.lastPathComponent), ["a.txt"])
        }
    }

    func testSwitchingToAWindowWithoutSelectionClosesThePanel() {
        for endFirst in [true, false] {
            let s = two()
            s.stateA.selected = [file("a.txt")]
            s.a.toggle()
            s.panel.handOver(to: s.b, endFirst: endFirst)
            XCTAssertFalse(s.panel.isVisible, "endFirst \(endFirst)")
        }
    }

    func testMenuItemsAreForgottenWhenTheSelectionChangesWhileClosed() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.show([file("m.txt")], in: URL(fileURLWithPath: "/tmp/other", isDirectory: true))
        panel.dismiss()
        state.selected = []
        controller.selectionChanged()
        XCTAssertFalse(controller.acceptsControl)
        panel.isVisible = true
        panel.handOver(to: controller, endFirst: true)
        XCTAssertFalse(panel.isVisible)
    }

    func testMenuItemsGiveWayToTheSelectionAtHandover() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.show([file("m.txt")], in: URL(fileURLWithPath: "/tmp/other", isDirectory: true))
        panel.dismiss()
        state.selected = [file("z.txt")]
        controller.selectionChanged()
        panel.isVisible = true
        panel.handOver(to: controller, endFirst: true)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(controller.previewItemURLs.map(\.path), ["/tmp/demo/z.txt"])
    }

    func testMenuItemsAreForgottenWhileAnotherWindowControlsThePanel() {
        let s = two()
        s.stateA.selected = [file("a.txt")]
        s.stateB.selected = [file("b.txt")]
        s.a.show([file("m.txt")], in: URL(fileURLWithPath: "/tmp/other", isDirectory: true))
        s.b.toggle()
        let reloads = s.panel.reloads
        s.stateA.selected = [file("z.txt")]
        s.a.selectionChanged()
        XCTAssertEqual(s.panel.reloads, reloads, "B's panel is left alone")
        s.panel.handOver(to: s.a, endFirst: false)
        XCTAssertEqual(s.a.previewItemURLs.map(\.path), ["/tmp/demo/z.txt"])
    }

    func testClosingThePanelAndTheWindowForgetTheMenuItems() {
        let (controller, panel, state) = make()
        state.selected = []
        controller.show([file("m.txt")], in: URL(fileURLWithPath: "/tmp/other", isDirectory: true))
        XCTAssertTrue(controller.handle(key(49)))
        XCTAssertFalse(controller.acceptsControl)
        controller.show([file("m.txt")], in: URL(fileURLWithPath: "/tmp/other", isDirectory: true))
        controller.windowWillClose()
        XCTAssertFalse(controller.acceptsControl)
        XCTAssertFalse(panel.isVisible)
    }

    func testSecondSpaceClosesAPanelNobodyTook() {
        let (controller, panel, state) = make()
        panel.callsBegin = false
        state.selected = [file("a.txt")]
        controller.toggle()
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.hasController)
        controller.toggle()
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.shown, 1)
    }

    func testEndOfControlNeverClosesOrReloadsThePanel() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.toggle()
        let reloads = panel.reloads
        controller.endControl()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.reloads, reloads)
        XCTAssertNil(panel.dataSourceID)
    }

    func testItemsFromAMenuSurviveBeginOnTheSameController() {
        let (controller, panel, state) = make()
        state.selected = [file("a.txt")]
        controller.show([file("m.txt")], in: URL(fileURLWithPath: "/tmp/other", isDirectory: true))
        panel.handOver(to: controller, endFirst: true)
        XCTAssertEqual(controller.previewItemURLs.map(\.path), ["/tmp/other/m.txt"])
        controller.selectionChanged()
        XCTAssertEqual(controller.previewItemURLs.map(\.path), ["/tmp/demo/a.txt"])
    }

    func testSpaceInThePanelClosesWhateverWindowOpenedIt() {
        let s = two()
        s.stateA.selected = [file("a.txt")]
        s.stateB.selected = [file("b.txt")]
        s.a.toggle()
        s.b.toggle()
        XCTAssertTrue(s.b.handle(key(49)))
        XCTAssertFalse(s.panel.isOpen)
    }

    func testBackgroundChangesOfTheOtherWindowDoNotTouchThePanel() {
        let s = two()
        s.stateA.selected = [file("a.txt")]
        s.stateB.selected = [file("b.txt")]
        s.a.toggle()
        s.b.toggle()
        let reloads = s.panel.reloads
        s.stateA.selected = []
        s.a.selectionChanged()
        s.stateA.selected = [file("z.txt")]
        s.a.selectionChanged()
        XCTAssertTrue(s.panel.isOpen)
        XCTAssertEqual(s.panel.reloads, reloads)
        XCTAssertEqual(s.b.previewItemURLs.map(\.lastPathComponent), ["b.txt"])
        s.a.windowWillClose()
        XCTAssertTrue(s.panel.isOpen, "closing A leaves B's panel alone")
        XCTAssertTrue(s.panel.isControlled(by: s.b))
    }

    func testClosingTheControllingWindowReleasesThePanel() {
        let s = two()
        s.stateA.selected = [file("a.txt")]
        s.stateB.selected = [file("b.txt")]
        s.a.toggle()
        s.b.toggle()
        s.b.windowWillClose()
        XCTAssertFalse(s.panel.isOpen)
        XCTAssertNil(s.panel.dataSourceID)
        XCTAssertNil(s.panel.delegateID)
    }

    func testPanelPointsToNothingOnceTheControllingWindowClosedAndTheControllerIsFreed() {
        let panel = FakePanel()
        weak var weakController: PreviewController?
        do {
            let (controller, _, state) = make(panel: panel)
            state.selected = [file("a.txt")]
            controller.toggle()
            weakController = controller
            controller.windowWillClose()
        }
        XCTAssertNil(weakController)
        XCTAssertNil(panel.dataSourceID)
        XCTAssertNil(panel.delegateID)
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

    func testContextMenuPreviewShowsTheMenusItemsAndKeepsAnOpenPanelOpen() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        try scratch.file("a/two.txt")
        let window = controller(at: a, try testServices(scratch))
        let panel = FakePanel()
        window.preview.panel = panel
        window.bringToFront = {}
        window.list.table.selectRowIndexes([0], byExtendingSelection: false)
        window.togglePreview(nil)
        let menu = window.list.contextMenu(forRow: 1)
        XCTAssertEqual(window.list.selectedItems.map(\.name), ["two.txt"])
        menu.fire(at: menu.items.firstIndex { $0.title == "Vorschau" }!)
        XCTAssertTrue(panel.isOpen)
        XCTAssertEqual(window.preview.previewItemURLs.map(\.lastPathComponent), ["two.txt"])
        window.list.table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(window.preview.previewItemURLs.map(\.lastPathComponent), ["one.txt"])
    }

    func testContextMenuPreviewOpensAClosedPanelWithTheMenusItems() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        let window = controller(at: a, try testServices(scratch))
        let panel = FakePanel()
        window.preview.panel = panel
        var order: [String] = []
        window.bringToFront = { order.append("front"); XCTAssertFalse(panel.isVisible) }
        let menu = window.list.contextMenu(forRow: 0)
        menu.fire(at: menu.items.firstIndex { $0.title == "Vorschau" }!)
        XCTAssertEqual(order, ["front"], "the window comes to the front before the panel opens")
        XCTAssertTrue(panel.isOpen)
        XCTAssertEqual(window.preview.previewItemURLs.map(\.lastPathComponent), ["one.txt"])
    }

    func testClosingTheWindowReleasesAPanelItControlled() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        let panel = FakePanel()
        do {
            let window = controller(at: a, try testServices(scratch))
            window.preview.panel = panel
            window.list.table.selectRowIndexes([0], byExtendingSelection: false)
            window.togglePreview(nil)
            XCTAssertNotNil(panel.dataSourceID)
            window.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        }
        XCTAssertNil(panel.dataSourceID)
        XCTAssertNil(panel.delegateID)
    }

    func testOpeningWithoutAWindowBeepsAndOpensNothing() {
        var beeps = 0
        var opened = false
        let saved = OpenConfirmation.beep
        OpenConfirmation.beep = { beeps += 1 }
        defer { OpenConfirmation.beep = saved }
        OpenConfirmation.ask(count: 11, on: nil) { opened = true }
        XCTAssertEqual(beeps, 1)
        XCTAssertFalse(opened)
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
