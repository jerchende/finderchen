import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// A drag without a drag: what AppKit hands a destination, with a pasteboard of the test's own.
final class FakeDrag: NSObject, NSDraggingInfo {
    private static var lastSequence = 7_000

    private let pasteboard: NSPasteboard
    let sequence: Int
    var mask: NSDragOperation
    var location: NSPoint = .zero
    weak var window: NSWindow?
    /// How often the pasteboard was asked for: the addresses are read once per drag.
    private(set) var pasteboardReads = 0

    /// The keys narrow the mask as AppKit does: ⌥ leaves `.copy`, ⌘ `.generic`, ⌃ `.link`.
    static let none: NSDragOperation = [.copy, .move, .generic, .link]
    static let option: NSDragOperation = .copy
    static let command: NSDragOperation = .generic

    init(_ urls: [URL], on pasteboard: NSPasteboard, mask: NSDragOperation = FakeDrag.none) {
        Self.lastSequence += 1
        sequence = Self.lastSequence
        self.pasteboard = pasteboard
        self.mask = mask
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
    }

    /// A drag whose pasteboard holds `items` as they are.
    init(items: [NSPasteboardItem], on pasteboard: NSPasteboard, mask: NSDragOperation = FakeDrag.none) {
        Self.lastSequence += 1
        sequence = Self.lastSequence
        self.pasteboard = pasteboard
        self.mask = mask
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
    }

    var draggingPasteboard: NSPasteboard {
        pasteboardReads += 1
        return pasteboard
    }

    var draggingSequenceNumber: Int { sequence }
    var draggingSourceOperationMask: NSDragOperation { mask }
    var draggingLocation: NSPoint { location }
    var draggingDestinationWindow: NSWindow? { window }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

@MainActor
final class DropTests: XCTestCase {
    final class Beeps {
        var count = 0
    }

    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        /// On "a" (x.txt, z.txt, folder sub) and "b" (y.txt, folder inner, package Thing.app).
        let a: BrowserWindowController
        let b: BrowserWindowController
        let beeps: Beeps

        func url(_ path: String) -> URL { scratch.url.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
        func names(_ folder: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []).sorted()
        }
        var center: OperationCenter { services.operations }
        var dialogs: RecordingPresenter { services.recorded }

        /// A drag of these paths, on a pasteboard of the test's own.
        func drag(_ paths: [String], mask: NSDragOperation = FakeDrag.none) -> FakeDrag {
            FakeDrag(paths.map { url($0) }, on: scratch.pasteboard(), mask: mask)
        }

        func row(_ name: String, in window: BrowserWindowController) -> Int {
            window.list.items.firstIndex { $0.name == name } ?? -1
        }
    }

    private func setup(
        favorites: [String] = [], volumes: (Scratch) throws -> [Volume] = { _ in [] },
        configure: (inout Services) -> Void = { _ in }
    ) throws -> Setup {
        let scratch = try Scratch()
        for name in ["x.txt", "z.txt"] { try scratch.file("a/" + name, size: 3) }
        try scratch.folder("a/sub")
        try scratch.file("b/y.txt", size: 3)
        try scratch.folder("b/inner")
        try scratch.folder("b/Thing.app")
        try scratch.folder("c")
        var services = try testServices(scratch)
        services.favorites.value = Favorites(folders: favorites.map { scratch.url.appendingPathComponent($0, isDirectory: true) })
        let listed = try volumes(scratch)
        services.volumes = { listed }
        configure(&services)
        let manager = WindowManager(services: services, showsWindows: false)
        let beeps = Beeps()
        func open(_ name: String) -> BrowserWindowController {
            let folder = scratch.url.appendingPathComponent(name, isDirectory: true)
            let window = manager.newWindow(at: folder)
            window.beep = { beeps.count += 1 }
            window.waitForRows(of: folder)
            window.window?.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        let s = Setup(scratch: scratch, services: services, manager: manager, a: open("a"), b: open("b"), beeps: beeps)
        waitUntil { manager.sidebar.volumes == listed }
        return s
    }

    private func idle(_ s: Setup) { waitUntil { s.services.isSettled } }

    /// Asks the list as AppKit does while the mouse moves, until the answer is `expected`.
    @discardableResult
    private func hoverList(
        _ window: BrowserWindowController, _ drag: FakeDrag, row: Int, _ operation: NSTableView.DropOperation = .on,
        until expected: NSDragOperation, file: StaticString = #filePath, line: UInt = #line
    ) -> NSDragOperation {
        var last: NSDragOperation = []
        waitUntil(file: file, line: line) {
            last = window.list.tableView(window.list.table, validateDrop: drag, proposedRow: row, proposedDropOperation: operation)
            return last == expected
        }
        return last
    }

    /// The answer once the background has spoken: updates as AppKit sends them until no lookup for the target is
    /// on its way any more.
    private func settledHover(
        _ window: BrowserWindowController, _ drag: FakeDrag, row: Int, _ operation: NSTableView.DropOperation = .on
    ) -> NSDragOperation {
        settle(window.drops, drag) {
            window.list.tableView(window.list.table, validateDrop: drag, proposedRow: row, proposedDropOperation: operation)
        }
    }

    /// Calls `update` until no lookup of `coordinator` for this drag is on its way any more; its last answer.
    private func settle(_ coordinator: DropCoordinator, _ drag: FakeDrag, _ update: () -> NSDragOperation) -> NSDragOperation {
        var result = update()
        let deadline = Date().addingTimeInterval(30)
        while coordinator.isAskingAny(drag) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            result = update()
        }
        XCTAssertFalse(coordinator.isAskingAny(drag), "timed out")
        return result
    }

    private func drop(_ window: BrowserWindowController, _ drag: FakeDrag, row: Int, _ operation: NSTableView.DropOperation = .on) -> Bool {
        window.list.tableView(window.list.table, acceptDrop: drag, row: row, dropOperation: operation)
    }

    /// Set on any thread, read on the main thread.
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    // MARK: - Rules

    func testWithoutAKeyTheVolumeDecidesAndAnUnknownVolumeOffersNothing() {
        let all = FakeDrag.none
        XCTAssertEqual(DropRules.operation(mask: all, sameVolume: true, isSameFolder: false), .move)
        XCTAssertEqual(DropRules.operation(mask: all, sameVolume: false, isSameFolder: false), .copy)
        XCTAssertEqual(DropRules.operation(mask: all, sameVolume: nil, isSameFolder: false), [])
        XCTAssertEqual(DropRules.operation(mask: all.union(.delete), sameVolume: true, isSameFolder: false), .move)
    }

    func testOptionCopiesCommandMovesAndControlOffersNothing() {
        for volume in [true, false, nil] as [Bool?] {
            XCTAssertEqual(DropRules.operation(mask: FakeDrag.option, sameVolume: volume, isSameFolder: false), .copy)
            XCTAssertEqual(DropRules.operation(mask: FakeDrag.command, sameVolume: volume, isSameFolder: false), .move)
            XCTAssertEqual(DropRules.operation(mask: .link, sameVolume: volume, isSameFolder: false), [])
            XCTAssertEqual(DropRules.operation(mask: [], sameVolume: volume, isSameFolder: false), [])
        }
        // A source that allows only a move: moved, whatever the volume.
        XCTAssertEqual(DropRules.operation(mask: .move, sameVolume: false, isSameFolder: false), .move)
    }

    func testIntoTheSameFolderOnlyOptionCopies() {
        XCTAssertEqual(DropRules.operation(mask: FakeDrag.none, sameVolume: true, isSameFolder: true), [])
        XCTAssertEqual(DropRules.operation(mask: FakeDrag.command, sameVolume: true, isSameFolder: true), [])
        XCTAssertEqual(DropRules.operation(mask: FakeDrag.option, sameVolume: true, isSameFolder: true), .copy)
    }

    func testAMoveTheSourceOnlyAllowsAsGenericIsShownAsGeneric() {
        XCTAssertEqual(DropRules.shown(.move, mask: FakeDrag.command), .generic)
        XCTAssertEqual(DropRules.shown(.move, mask: FakeDrag.none), .move)
        XCTAssertEqual(DropRules.shown(.copy, mask: FakeDrag.option), .copy)
    }

    // MARK: - Reading the drag

    func testNothingIsOfferedUntilTheBackgroundKnowsTheVolumeAndTheAddressesAreReadOnce() throws {
        let s = try setup()
        var services = s.services
        let gate = Gate()
        // Enough for every lookup a window asks ahead, so that no worker stays held after the test.
        defer { gate.open(times: 200) }
        let calls = Flag()
        let offMain = Flag()
        offMain.value = true
        services.sameVolume = { item, folder in
            if Thread.isMainThread { offMain.value = false }
            calls.value = true
            gate.wait()
            return OperationEnvironment.sameDevice(item, folder)
        }
        let coordinator = DropCoordinator(services: services, sidebar: s.manager.sidebar)
        let drag = s.drag(["a/x.txt"])
        let target = s.url("b")
        for _ in 0..<3 { XCTAssertEqual(coordinator.update(drag, target: target), []) }
        waitUntil { calls.value }
        XCTAssertEqual(coordinator.update(drag, target: target), [], "still unknown")
        gate.open()
        waitUntil { coordinator.update(drag, target: target) == .move }
        XCTAssertTrue(offMain.value, "the volume is compared off the main thread")
        XCTAssertEqual(drag.pasteboardReads, 1, "the addresses are read once per drag")
    }

    func testAHungVolumeCostsOnlyThisDrag() throws {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let gate = Gate()
        // Enough for every lookup a window asks ahead, so that no worker stays held after the test.
        defer { gate.open(times: 200) }
        let hung = scratch.url.appendingPathComponent("a/x.txt").standardizedFileURL.path
        services.sameVolume = { item, folder in
            if item.standardizedFileURL.path == hung { gate.wait() }
            return OperationEnvironment.sameDevice(item, folder)
        }
        services.checkTimeout = 1
        try scratch.file("a/x.txt", size: 1)
        try scratch.file("a/w.txt", size: 1)
        try scratch.folder("b")
        let window = BrowserWindowController(folder: scratch.url, select: [], services: services)
        let coordinator = window.drops
        let drag = FakeDrag([scratch.url.appendingPathComponent("a/x.txt")], on: scratch.pasteboard())
        let target = scratch.url.appendingPathComponent("b")
        XCTAssertEqual(coordinator.update(drag, target: target), [])
        waitUntil { !coordinator.isAskingAny(drag) }
        XCTAssertEqual(coordinator.update(drag, target: target), [], "the time ran out: nothing, for this drag")
        XCTAssertFalse(coordinator.perform(drag, target: target, from: window))
        // The next drag is not held up by the one that hangs.
        let next = FakeDrag([scratch.url.appendingPathComponent("a/w.txt")], on: scratch.pasteboard())
        waitUntil { coordinator.update(next, target: target) == .move }
    }

    // MARK: - The list

    func testTheFreeAreaMeansTheFolderOnScreenAndUndoFindsTheJobRightAfterTheDrop() throws {
        let s = try setup()
        let drag = s.drag(["a/x.txt"])
        let row = s.b.list.items.count
        hoverList(s.b, drag, row: row, .above, until: .move)
        XCTAssertEqual(s.b.list.table.dropTarget?.row, -1, "the whole list is highlighted")
        XCTAssertTrue(drop(s.b, drag, row: -1))
        XCTAssertEqual(s.center.undoAction, .move(1), "⌘Z right after the drop finds the job")
        waitUntil { s.exists("b/x.txt") && !s.exists("a/x.txt") }
        idle(s)
        waitUntil { s.b.list.selectedItems.map(\.name) == ["x.txt"] }
    }

    func testRowsOfFilesAndPackagesMeanTheFolderOnScreen() throws {
        let s = try setup()
        XCTAssertEqual(s.b.list.items.first { $0.name == "Thing.app" }?.kind, .package)
        for name in ["y.txt", "Thing.app"] {
            let drag = s.drag(["a/x.txt"])
            hoverList(s.b, drag, row: s.row(name, in: s.b), until: .move)
            XCTAssertEqual(s.b.list.table.dropTarget?.row, -1, name)
            XCTAssertEqual(s.b.list.table.dropTarget?.operation, .on, name)
        }
        let drag = s.drag(["a/x.txt"])
        hoverList(s.b, drag, row: s.row("Thing.app", in: s.b), until: .move)
        XCTAssertTrue(drop(s.b, drag, row: -1))
        waitUntil { s.exists("b/x.txt") }
        XCTAssertEqual(s.names("b/Thing.app"), [], "nothing went into the package")
    }

    func testAFolderRowTakesTheDropItself() throws {
        let s = try setup()
        let drag = s.drag(["a/x.txt", "a/z.txt"])
        let row = s.row("inner", in: s.b)
        hoverList(s.b, drag, row: row, until: .move)
        XCTAssertEqual(s.b.list.table.dropTarget?.row, row)
        XCTAssertTrue(drop(s.b, drag, row: row))
        waitUntil { s.names("b/inner") == ["x.txt", "z.txt"] }
        XCTAssertEqual(s.names("a"), ["sub"])
        // Between rows means the folder on screen.
        let back = s.drag(["b/inner/x.txt"])
        hoverList(s.b, back, row: row, .above, until: .move)
        XCTAssertEqual(s.b.list.table.dropTarget?.row, -1)
    }

    func testOptionCopiesAndCommandMoves() throws {
        let s = try setup()
        let copy = s.drag(["a/x.txt"], mask: FakeDrag.option)
        hoverList(s.b, copy, row: -1, until: .copy)
        XCTAssertTrue(drop(s.b, copy, row: -1))
        XCTAssertEqual(s.center.undoAction, .copy(1))
        waitUntil { s.exists("b/x.txt") }
        idle(s)
        XCTAssertTrue(s.exists("a/x.txt"))

        // ⌘ onto another volume still moves; the source only allows it as generic.
        var services = s.services
        services.sameVolume = { _, _ in false }
        let other = DropCoordinator(services: services, sidebar: s.manager.sidebar)
        let move = s.drag(["a/z.txt"], mask: FakeDrag.command)
        waitUntil { other.update(move, target: s.url("c")) == .generic }
        XCTAssertTrue(other.perform(move, target: s.url("c"), from: s.b))
        waitUntil { s.exists("c/z.txt") && !s.exists("a/z.txt") }
    }

    func testAnotherVolumeCopies() throws {
        let s = try setup()
        var services = s.services
        services.sameVolume = { _, _ in false }
        let coordinator = DropCoordinator(services: services, sidebar: s.manager.sidebar)
        let drag = s.drag(["a/x.txt"])
        waitUntil { coordinator.update(drag, target: s.url("b")) == .copy }
        XCTAssertTrue(coordinator.perform(drag, target: s.url("b"), from: s.b))
        waitUntil { s.exists("b/x.txt") }
        idle(s)
        XCTAssertTrue(s.exists("a/x.txt"))
    }

    func testAFolderOntoItselfOrIntoItsOwnSubfolderOffersNothing() throws {
        let s = try setup()
        try s.scratch.folder("a/sub/deeper")
        let drag = s.drag(["a/sub"])
        XCTAssertEqual(settledHover(s.a, drag, row: s.row("sub", in: s.a)), [], "onto itself")
        XCTAssertEqual(drop(s.a, drag, row: s.row("sub", in: s.a)), false)
        s.b.go(to: s.url("a/sub/deeper"))
        s.b.waitForRows(of: s.url("a/sub/deeper"))
        XCTAssertEqual(settledHover(s.b, drag, row: -1), [], "below itself")
        let copy = s.drag(["a/sub"], mask: FakeDrag.option)
        XCTAssertEqual(settledHover(s.b, copy, row: -1), [], "not even a copy")
        XCTAssertTrue(s.center.jobs.isEmpty)
    }

    func testIntoTheSameFolderOnlyOptionCopiesWithACopyName() throws {
        let s = try setup()
        let drag = s.drag(["a/x.txt"])
        XCTAssertEqual(settledHover(s.a, drag, row: -1), [])
        XCTAssertFalse(drop(s.a, drag, row: -1))
        let copy = s.drag(["a/x.txt"], mask: FakeDrag.option)
        hoverList(s.a, copy, row: -1, until: .copy)
        XCTAssertTrue(drop(s.a, copy, row: -1))
        waitUntil { s.exists("a/x Kopie.txt") }
        XCTAssertTrue(s.exists("a/x.txt"))
    }

    func testFromSeveralFoldersWhatLiesInTheTargetDoesNotMove() throws {
        let s = try setup()
        let drag = s.drag(["a/x.txt", "b/y.txt"])
        hoverList(s.b, drag, row: -1, until: .move)
        XCTAssertTrue(drop(s.b, drag, row: -1))
        XCTAssertEqual(s.center.undoAction, .move(1))
        waitUntil { s.exists("b/x.txt") && !s.exists("a/x.txt") }
        idle(s)
        XCTAssertEqual(s.names("b"), ["Thing.app", "inner", "x.txt", "y.txt"])
        XCTAssertTrue(s.dialogs.shown.isEmpty, "no conflict with itself")
    }

    // MARK: - What the mouse shows is what happens

    func testADropWithoutAnAnswerForItsTargetDoesNothing() throws {
        let s = try setup()
        // Never asked here.
        XCTAssertFalse(drop(s.b, s.drag(["a/x.txt"]), row: -1))
        // Asked, but the answer is not in yet.
        let gate = Gate()
        // Enough for every lookup a window asks ahead, so that no worker stays held after the test.
        defer { gate.open(times: 200) }
        var services = s.services
        services.sameVolume = { _, _ in gate.wait(); return true }
        let slow = DropCoordinator(services: services, sidebar: s.manager.sidebar)
        let pending = s.drag(["a/x.txt"])
        XCTAssertEqual(slow.update(pending, target: s.url("b")), [])
        XCTAssertFalse(slow.perform(pending, target: s.url("b"), from: s.b))
        // Offered for another target.
        let elsewhere = s.drag(["a/x.txt"])
        hoverList(s.b, elsewhere, row: s.row("inner", in: s.b), until: .move)
        XCTAssertFalse(drop(s.b, elsewhere, row: -1))
        // Offered for this target by another drag.
        let first = s.drag(["a/x.txt"])
        hoverList(s.b, first, row: -1, until: .move)
        let second = s.drag(["a/z.txt"])
        XCTAssertFalse(drop(s.b, second, row: -1))
        // The last update offered nothing: the mouse moved over the folder itself.
        let moved = s.drag(["b/inner"])
        hoverList(s.b, moved, row: -1, until: [])
        XCTAssertEqual(settledHover(s.b, moved, row: s.row("inner", in: s.b)), [])
        XCTAssertFalse(drop(s.b, moved, row: s.row("inner", in: s.b)))
        XCTAssertTrue(s.center.jobs.isEmpty)
        XCTAssertEqual(s.names("a"), ["sub", "x.txt", "z.txt"])
    }

    func testTheDropDoesWhatTheLastUpdateOfferedWhateverTheKeysAreNow() throws {
        let s = try setup()
        let drag = s.drag(["a/x.txt"], mask: FakeDrag.option)
        hoverList(s.b, drag, row: -1, until: .copy)
        drag.mask = FakeDrag.none
        XCTAssertTrue(drop(s.b, drag, row: -1))
        XCTAssertEqual(s.center.undoAction, .copy(1))
        waitUntil { s.exists("b/x.txt") }
        idle(s)
        XCTAssertTrue(s.exists("a/x.txt"), "copied, as the mouse showed")
    }

    func testAReloadThatPutsAnotherRowUnderTheMouseRefusesTheDrop() throws {
        let s = try setup()
        let drag = s.drag(["a/x.txt"])
        let row = s.row("inner", in: s.b)
        hoverList(s.b, drag, row: row, until: .move)
        // A folder that sorts first comes in; the row under the mouse is another one now.
        try s.scratch.folder("b/aaa")
        s.b.reload()
        waitUntil { s.row("inner", in: s.b) != row }
        XCTAssertFalse(drop(s.b, drag, row: row))
        XCTAssertTrue(s.center.jobs.isEmpty)
        XCTAssertTrue(s.exists("a/x.txt"))
        XCTAssertEqual(s.names("b/aaa"), [])
    }

    func testRowsAndFreeAreaTakeNothingWhileAnotherFolderOpensOrTheListShowsAnError() throws {
        let s = try setup()
        let drag = s.drag(["a/x.txt"])
        hoverList(s.b, drag, row: -1, until: .move)
        s.b.go(to: s.url("c"))
        XCTAssertEqual(s.b.list.tableView(s.b.list.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on), [])
        XCTAssertFalse(drop(s.b, drag, row: -1), "the offer went with the update that refused")
        s.b.waitForRows(of: s.url("c"))

        let locked = try s.scratch.folder("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        s.b.go(to: locked)
        waitUntil { if case .failed = s.b.model.state { return true } else { return false } }
        let again = s.drag(["a/x.txt"])
        XCTAssertEqual(settledHover(s.b, again, row: -1), [])
        XCTAssertFalse(drop(s.b, again, row: -1))
        XCTAssertTrue(s.exists("a/x.txt"))
    }

    func testNothingIsOfferedOnOrFromAVolumeThatIsBeingEjected() throws {
        let recorder = EjectRecorder()
        recorder.holds = true
        var volume: Volume?
        let s = try setup(volumes: { scratch in
            let v = Volume(
                url: try scratch.folder("vol"), name: "Extern", isEjectable: true, isNetwork: false, freeBytes: 1,
                deviceID: "disk9", identity: "uuid:Extern")
            volume = v
            return [v]
        })
        try s.scratch.file("vol/on.txt", size: 1)
        var services = s.services
        services.eject = { try await recorder.eject($0) }
        let source = SidebarSource(services: services, observeSystem: false)
        waitUntil { source.volumes.count == 1 }
        let coordinator = DropCoordinator(services: services, sidebar: source)
        let ejecting = try XCTUnwrap(volume)
        Task { _ = await source.eject(ejecting) }
        waitUntil { source.isEjecting(ejecting) }
        XCTAssertEqual(settled(coordinator, s.drag(["a/x.txt"]), target: s.url("vol")), [], "onto it")
        XCTAssertEqual(settled(coordinator, s.drag(["vol/on.txt"]), target: s.url("c")), [], "from it")
        XCTAssertEqual(settled(coordinator, s.drag(["a/x.txt"]), target: s.url("c")), .move, "elsewhere as usual")
        recorder.release()
        waitUntil { !source.isEjecting(ejecting) }
    }

    // MARK: - One drag, its own lookups

    func testALookupOfOneDragNeverAnswersADragInAnotherWindow() throws {
        let gate = Gate()
        // Enough for every lookup a window asks ahead, so that no worker stays held after the test.
        defer { gate.open(times: 200) }
        let s = try setup(configure: { services in
            services.checkTimeout = 3
            services.sameVolume = { item, folder in
                if item.lastPathComponent == "x.txt" { gate.wait() }
                return OperationEnvironment.sameDevice(item, folder)
            }
        })
        let target = s.url("c")
        // The lookup of the first drag hangs, and window a gives up on it.
        let first = s.drag(["a/x.txt"])
        XCTAssertEqual(s.a.drops.update(first, target: target), [])
        waitUntil { !s.a.drops.isAskingAny(first) }
        XCTAssertEqual(s.a.drops.update(first, target: target), [])
        // The next drag, in window b, over the same target.
        let second = s.drag(["a/z.txt"])
        XCTAssertEqual(s.b.drops.update(second, target: target), [])
        gate.open()
        XCTAssertEqual(settled(s.b.drops, second, target: target), .move)
        XCTAssertTrue(s.b.drops.perform(second, target: target, from: s.b))
        waitUntil { s.exists("c/z.txt") }
        idle(s)
        XCTAssertEqual(s.names("c"), ["z.txt"], "the second drag dragged z.txt")
        XCTAssertTrue(s.exists("a/x.txt"))
    }

    func testALookupOfOneDragNeverAnswersTheNextDragInTheSameWindow() throws {
        let gate = Gate()
        // Enough for every lookup a window asks ahead, so that no worker stays held after the test.
        defer { gate.open(times: 200) }
        let s = try setup(configure: { services in
            services.checkTimeout = 3
            services.sameVolume = { item, folder in
                if item.lastPathComponent == "x.txt" { gate.wait() }
                return OperationEnvironment.sameDevice(item, folder)
            }
        })
        let target = s.url("c")
        let first = s.drag(["a/x.txt"])
        XCTAssertEqual(s.b.drops.update(first, target: target), [])
        waitUntil { !s.b.drops.isAskingAny(first) }
        let second = s.drag(["a/z.txt"])
        XCTAssertEqual(s.b.drops.update(second, target: target), [])
        gate.open()
        XCTAssertEqual(settled(s.b.drops, second, target: target), .move)
        XCTAssertTrue(s.b.drops.perform(second, target: target, from: s.b))
        waitUntil { s.exists("c/z.txt") }
        idle(s)
        XCTAssertEqual(s.names("c"), ["z.txt"])
        XCTAssertTrue(s.exists("a/x.txt"))
    }

    func testTwoHardLinksOfOneFileAreTwoItems() throws {
        let s = try setup()
        try FileManager.default.linkItem(at: s.url("a/x.txt"), to: s.url("a/x2.txt"))
        try FileManager.default.linkItem(at: s.url("a/x.txt"), to: s.url("b/x3.txt"))
        // Copied, from one folder and from two.
        let copy = s.drag(["a/x.txt", "a/x2.txt", "b/x3.txt"], mask: FakeDrag.option)
        XCTAssertEqual(settled(s.b.drops, copy, target: s.url("c")), .copy)
        XCTAssertTrue(s.b.drops.perform(copy, target: s.url("c"), from: s.b))
        XCTAssertEqual(s.center.undoAction, .copy(3))
        waitUntil { s.names("c") == ["x.txt", "x2.txt", "x3.txt"] }
        idle(s)
        // Moved, from one folder and from two.
        let move = s.drag(["a/x.txt", "a/x2.txt", "b/x3.txt"])
        XCTAssertEqual(settled(s.b.drops, move, target: s.url("a/sub")), .move)
        XCTAssertTrue(s.b.drops.perform(move, target: s.url("a/sub"), from: s.b))
        XCTAssertEqual(s.center.undoAction, .move(3))
        waitUntil { s.names("a/sub") == ["x.txt", "x2.txt", "x3.txt"] }
        idle(s)
        XCTAssertEqual(s.names("a"), ["sub", "z.txt"])
        XCTAssertEqual(s.names("b"), ["Thing.app", "inner", "y.txt"])
        XCTAssertTrue(s.dialogs.shown.isEmpty)
    }

    func testWhereTheFileSystemGivesInodeZeroPathsDecide() {
        typealias Node = DropCoordinator.Node
        let first = Node(device: 7, inode: 0, path: "/v/a")
        XCTAssertFalse(first.isSame(as: Node(device: 7, inode: 0, path: "/v/b")), "inode 0 tells nothing")
        XCTAssertTrue(first.isSame(as: Node(device: 7, inode: 0, path: "/v/a")))
        XCTAssertFalse(first.isSame(as: Node(device: 7, inode: 5, path: "/v/b")))
        XCTAssertTrue(Node(device: 7, inode: 5, path: "/v/a").isSame(as: Node(device: 7, inode: 5, path: "/v/A")))
        XCTAssertFalse(Node(device: 7, inode: 5, path: "/v/a").isSame(as: Node(device: 8, inode: 5, path: "/v/a")))
    }

    // MARK: - Unknown means nothing

    func testAnItemOrATargetThatCannotBeReadOffersNothing() throws {
        let s = try setup()
        XCTAssertEqual(settled(s.a.drops, s.drag(["a/weg.txt"]), target: s.url("b")), [], "a dragged item that is gone")
        XCTAssertEqual(settled(s.a.drops, s.drag(["a/x.txt", "a/weg.txt"]), target: s.url("b")), [], "one of them")
        XCTAssertEqual(settled(s.a.drops, s.drag(["a/x.txt"]), target: s.url("nicht-da")), [], "a target that is gone")
        let locked = try s.scratch.folder("verschlossen")
        try s.scratch.file("verschlossen/w.txt", size: 1)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        XCTAssertEqual(settled(s.a.drops, s.drag(["verschlossen/w.txt"]), target: s.url("b")), [], "an item that cannot be read")
        XCTAssertEqual(settled(s.a.drops, s.drag(["a/x.txt"]), target: s.url("verschlossen/innen")), [], "behind a closed folder")
        XCTAssertTrue(s.center.jobs.isEmpty)
    }

    // MARK: - The same item in another spelling

    func testTheTargetInOtherUpperAndLowerCaseIsTheSameFolder() throws {
        let s = try setup()
        try s.scratch.folder("a/sub/deeper")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: s.url("A/SUB").path), "a volume that tells case apart")
        XCTAssertEqual(settled(s.b.drops, s.drag(["a/sub"]), target: s.url("A/SUB")), [], "onto itself")
        XCTAssertEqual(
            settled(s.b.drops, s.drag(["a/sub"], mask: FakeDrag.option), target: s.url("A/Sub/Deeper")), [], "below itself")
        XCTAssertEqual(settled(s.b.drops, s.drag(["a/x.txt"]), target: s.url("A")), [], "where it lies already")
        XCTAssertEqual(
            settled(s.b.drops, s.drag(["a/x.txt"], mask: FakeDrag.option), target: s.url("A")), .copy, "a copy is fine")
        XCTAssertTrue(s.center.jobs.isEmpty)
    }

    func testTheTargetThroughALinkInItsPathIsTheSameFolder() throws {
        let s = try setup()
        try s.scratch.folder("a/sub/deeper")
        try FileManager.default.createSymbolicLink(at: s.url("c/zu-a"), withDestinationURL: s.url("a"))
        try FileManager.default.createSymbolicLink(at: s.url("c/zu-b"), withDestinationURL: s.url("b"))
        XCTAssertEqual(settled(s.b.drops, s.drag(["a/sub"]), target: s.url("c/zu-a/sub")), [], "onto itself")
        XCTAssertEqual(
            settled(s.b.drops, s.drag(["a/sub"], mask: FakeDrag.option), target: s.url("c/zu-a/sub/deeper")), [],
            "below itself")
        XCTAssertEqual(settled(s.b.drops, s.drag(["a/x.txt"]), target: s.url("c/zu-a")), [], "where it lies already")
        // From several folders: what lies in the target already stays where it is.
        let drag = s.drag(["a/x.txt", "b/y.txt"])
        XCTAssertEqual(settled(s.b.drops, drag, target: s.url("c/zu-b")), .move)
        XCTAssertTrue(s.b.drops.perform(drag, target: s.url("c/zu-b"), from: s.b))
        XCTAssertEqual(s.center.undoAction, .move(1))
        waitUntil { s.exists("b/x.txt") }
        idle(s)
        XCTAssertEqual(s.names("b"), ["Thing.app", "inner", "x.txt", "y.txt"])
        XCTAssertTrue(s.dialogs.shown.isEmpty, "no conflict with itself")
    }

    /// The answer of `coordinator` once its lookup for the target is in.
    private func settled(_ coordinator: DropCoordinator, _ drag: FakeDrag, target: URL) -> NSDragOperation {
        settle(coordinator, drag) { coordinator.update(drag, target: target) }
    }

    // MARK: - Path bar

    private func pathPoint(_ window: BrowserWindowController, title: String) throws -> NSPoint {
        let area = window.pathBar.pathAreaForTests
        let button = try XCTUnwrap(area.subviews.compactMap { $0 as? NSButton }.first { $0.title == title && !$0.isHidden })
        return button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
    }

    func testPathBarSegmentsTakeDropsAlsoTheLastOne() throws {
        let s = try setup()
        s.b.go(to: s.url("b/inner"))
        s.b.waitForRows(of: s.url("b/inner"))
        s.b.window?.contentView?.layoutSubtreeIfNeeded()
        let area = s.b.pathBar.pathAreaForTests
        let drag = s.drag(["a/x.txt"])
        drag.location = try pathPoint(s.b, title: "b")
        waitUntil { area.draggingUpdated(drag) == .move }
        XCTAssertTrue(area.performDragOperation(drag))
        waitUntil { s.exists("b/x.txt") }

        let last = s.drag(["a/z.txt"])
        last.location = try pathPoint(s.b, title: "inner")
        waitUntil { area.draggingUpdated(last) == .move }
        XCTAssertTrue(area.performDragOperation(last))
        waitUntil { s.exists("b/inner/z.txt") }
        idle(s)
    }

    func testPathBarGapsTheCollapsedSegmentsAndTheFieldTakeNothing() throws {
        let s = try setup()
        var deep = "c"
        for index in 1...8 {
            deep += "/ein recht langer Ordnername \(index)"
        }
        try s.scratch.folder(deep)
        s.b.go(to: s.url(deep))
        s.b.waitForRows(of: s.url(deep))
        s.b.window?.setContentSize(NSSize(width: 600, height: 400))
        s.b.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(s.b.pathBar.collapsedTitles.isEmpty)
        let area = s.b.pathBar.pathAreaForTests
        let ellipsis = try pathPoint(s.b, title: Strings.collapsedSegments)
        let drag = s.drag(["a/x.txt"])
        drag.location = ellipsis
        XCTAssertEqual(settledPath(s.b, drag), [])
        // After the last segment.
        let free = s.drag(["a/x.txt"])
        free.location = area.convert(NSPoint(x: area.bounds.maxX - 4, y: area.bounds.midY), to: nil)
        XCTAssertEqual(settledPath(s.b, free), [])
        XCTAssertFalse(area.performDragOperation(free))
        s.b.pathBar.beginEditing(text: "/")
        XCTAssertTrue(area.isHidden, "the text field is no target")
        s.b.pathBar.cancelEditing()
    }

    private func settledPath(_ window: BrowserWindowController, _ drag: FakeDrag) -> NSDragOperation {
        settle(window.drops, drag) { window.pathBar.pathAreaForTests.draggingUpdated(drag) }
    }

    // MARK: - Sidebar

    func testFavoritesAndDevicesTakeDropsOnThem() throws {
        let s = try setup(favorites: ["c"], volumes: { scratch in
            [Volume(
                url: try scratch.folder("vol"), name: "Extern", isEjectable: true, isNetwork: false, freeBytes: 1,
                deviceID: "disk9", identity: "uuid:Extern")]
        })
        let sidebar = s.b.sidebar
        waitUntil { sidebar.rowInfos.map(\.title).contains("Extern") }
        let favorite = try XCTUnwrap(sidebar.rowInfos.firstIndex { $0.title == "c" })
        let device = try XCTUnwrap(sidebar.rowInfos.firstIndex { $0.title == "Extern" })
        let drag = s.drag(["a/x.txt"])
        waitUntil { sidebar.tableView(sidebar.table, validateDrop: drag, proposedRow: favorite, proposedDropOperation: .on) == .move }
        XCTAssertTrue(sidebar.tableView(sidebar.table, acceptDrop: drag, row: favorite, dropOperation: .on))
        waitUntil { s.exists("c/x.txt") }
        let toDevice = s.drag(["a/z.txt"])
        waitUntil { sidebar.tableView(sidebar.table, validateDrop: toDevice, proposedRow: device, proposedDropOperation: .on) == .move }
        XCTAssertTrue(sidebar.tableView(sidebar.table, acceptDrop: toDevice, row: device, dropOperation: .on))
        waitUntil { s.exists("vol/z.txt") }
        idle(s)
        XCTAssertEqual(s.services.favorites.value.folders.count, 1, "no favourite was added")
    }

    func testTheFolderOnScreenTakesNothingWhileAnotherOneOpensAlsoThroughTheSidebar() throws {
        let s = try setup(favorites: ["b"])
        let sidebar = s.b.sidebar
        waitUntil { sidebar.rowInfos.contains { $0.title == "b" } }
        let row = try XCTUnwrap(sidebar.rowInfos.firstIndex { $0.title == "b" })
        let drag = s.drag(["a/x.txt"])
        waitUntil { sidebar.tableView(sidebar.table, validateDrop: drag, proposedRow: row, proposedDropOperation: .on) == .move }
        s.b.go(to: s.url("c"))
        XCTAssertEqual(sidebar.tableView(sidebar.table, validateDrop: drag, proposedRow: row, proposedDropOperation: .on), [])
        XCTAssertFalse(sidebar.tableView(sidebar.table, acceptDrop: drag, row: row, dropOperation: .on))
        XCTAssertEqual(s.beeps.count, 0)
        s.b.waitForRows(of: s.url("c"))
        // Once another folder is on screen, b is a folder like any other.
        waitUntil { sidebar.tableView(sidebar.table, validateDrop: drag, proposedRow: row, proposedDropOperation: .on) == .move }
        XCTAssertTrue(sidebar.tableView(sidebar.table, acceptDrop: drag, row: row, dropOperation: .on))
        waitUntil { s.exists("b/x.txt") }
        idle(s)
    }

    func testAMissingFavoriteAndADraggedFavoriteTakeNothing() throws {
        let s = try setup(favorites: ["c", "gone"])
        let sidebar = s.b.sidebar
        waitUntil { sidebar.rowInfos.contains { $0.title == "gone" && $0.isDimmed } }
        let gone = try XCTUnwrap(sidebar.rowInfos.firstIndex { $0.title == "gone" })
        let drag = s.drag(["a/x.txt"])
        XCTAssertEqual(sidebar.tableView(sidebar.table, validateDrop: drag, proposedRow: gone, proposedDropOperation: .on), [])
        XCTAssertFalse(sidebar.tableView(sidebar.table, acceptDrop: drag, row: gone, dropOperation: .on))

        let item = NSPasteboardItem()
        item.setString(s.url("c").absoluteString, forType: SidebarController.favoriteType)
        let favorite = FakeDrag(items: [item], on: s.scratch.pasteboard(), mask: .generic)
        let c = try XCTUnwrap(sidebar.rowInfos.firstIndex { $0.title == "c" })
        XCTAssertEqual(sidebar.tableView(sidebar.table, validateDrop: favorite, proposedRow: c, proposedDropOperation: .on), [])
        XCTAssertFalse(sidebar.tableView(sidebar.table, acceptDrop: favorite, row: c, dropOperation: .on))
        XCTAssertTrue(s.exists("a/x.txt"))
    }

    func testBetweenFavoritesADragFromTheListStillOnlyLinks() throws {
        let s = try setup(favorites: ["c"])
        let sidebar = s.b.sidebar
        waitUntil { sidebar.rowInfos.contains { $0.title == "c" } }
        let drag = s.drag(["a/sub"], mask: FileListController.localDragMask)
        XCTAssertEqual(sidebar.tableView(sidebar.table, validateDrop: drag, proposedRow: 1, proposedDropOperation: .above), .link)
        XCTAssertTrue(sidebar.tableView(sidebar.table, acceptDrop: drag, row: 1, dropOperation: .above))
        waitUntil { s.services.favorites.value.folders.count == 2 }
        XCTAssertTrue(s.exists("a/sub"), "linked, not moved")
        XCTAssertTrue(s.center.jobs.isEmpty)
    }

    func testBetweenFavoritesCommandLinksAndOptionTakesNothing() throws {
        let s = try setup(favorites: ["c"])
        let sidebar = s.b.sidebar
        waitUntil { sidebar.rowInfos.contains { $0.title == "c" } }
        let copy = s.drag(["a/sub"], mask: FakeDrag.option)
        XCTAssertEqual(sidebar.tableView(sidebar.table, validateDrop: copy, proposedRow: 1, proposedDropOperation: .above), [])
        let link = s.drag(["a/sub"], mask: FakeDrag.command)
        XCTAssertEqual(
            sidebar.tableView(sidebar.table, validateDrop: link, proposedRow: 1, proposedDropOperation: .above), .generic)
        XCTAssertTrue(sidebar.tableView(sidebar.table, acceptDrop: link, row: 1, dropOperation: .above))
        waitUntil { s.services.favorites.value.folders.count == 2 }
        XCTAssertTrue(s.exists("a/sub"), "linked, not moved")
        XCTAssertTrue(s.center.jobs.isEmpty)
    }

    // MARK: - Dragging out

    func testTheListOffersEveryOperationInsideAndTheTrashOutside() {
        XCTAssertEqual(FileListController.localDragMask, [.copy, .move, .generic, .link])
        XCTAssertEqual(FileListController.externalDragMask, [.copy, .move, .generic, .link, .delete])
    }

    func testARowWhoseRenameIsNotAnsweredCannotBeDraggedAndARenamedOneGoesByItsNewName() throws {
        let s = try setup()
        let list = s.a.list
        let x = s.row("x.txt", in: s.a)
        list.showSelection(["x.txt"])
        s.a.renameSelection(nil)
        XCTAssertNotNil(s.a.renameSession)
        XCTAssertNil(list.tableView(list.table, pasteboardWriterForRow: x), "its name is not known yet")
        let z = try XCTUnwrap(list.tableView(list.table, pasteboardWriterForRow: s.row("z.txt", in: s.a)) as? NSURL)
        XCTAssertEqual(z.lastPathComponent, "z.txt")
        s.a.renameSession?.cancel()
        XCTAssertNil(s.a.renameSession)

        // Renamed a moment ago, and the list does not show it yet.
        let item = list.items[x]
        s.a.answeredRenames.append(AnsweredRename(
            folder: s.url("a"), fileID: item.fileID, old: "x.txt", new: "neu.txt", shownLoad: s.a.model.shownLoad))
        let renamed = try XCTUnwrap(list.tableView(list.table, pasteboardWriterForRow: x) as? NSURL)
        XCTAssertEqual(renamed as URL, s.url("a/neu.txt"))
    }

    func testEndingOnTheTrashTrashesExactlyTheDraggedItemsOnce() throws {
        let s = try setup()
        let list = s.a.list
        let drag = NSObject()
        list.beginDragOut(rows: IndexSet([s.row("x.txt", in: s.a), s.row("z.txt", in: s.a)]), session: drag)
        // Whatever is selected or shown by then.
        list.showSelection(["sub"])
        s.a.go(to: s.url("b"))
        s.a.waitForRows(of: s.url("b"))
        list.endDragOut(session: drag, operation: .delete)
        list.endDragOut(session: drag, operation: .delete)
        waitUntil { !s.exists("a/x.txt") && !s.exists("a/z.txt") }
        idle(s)
        XCTAssertEqual(s.names("trash"), ["x.txt", "z.txt"])
        XCTAssertEqual(s.names("a"), ["sub"])
        XCTAssertEqual(s.center.undoAction, .trash(2))
    }

    func testTheTrashInTheDockGetsTheItemsAlsoWhenTheWindowIsClosedMeanwhile() throws {
        let s = try setup()
        let list = s.a.list
        let drag = NSObject()
        list.beginDragOut(rows: IndexSet([s.row("x.txt", in: s.a)]), session: drag)
        s.a.window?.close()
        XCTAssertTrue(s.a.isClosed)
        list.endDragOut(session: drag, operation: .delete)
        waitUntil { !s.exists("a/x.txt") }
        idle(s)
        XCTAssertEqual(s.names("trash"), ["x.txt"])
        XCTAssertEqual(s.b.list.statusBar.messageText, "„x.txt“ in den Papierkorb gelegt. ⌘Z holt es zurück.")
    }

    func testTheTrashInTheDockGetsTheItemsAlsoWhenTheWindowIsReleasedMeanwhile() throws {
        let s = try setup()
        weak var released: BrowserWindowController?
        var list: FileListController?
        let drag = NSObject()
        autoreleasepool {
            let window = BrowserWindowController(folder: s.url("a"), select: [], services: s.services)
            window.waitForRows(of: s.url("a"))
            released = window
            list = window.list
            window.list.beginDragOut(rows: IndexSet([s.row("x.txt", in: window)]), session: drag)
        }
        list?.endDragOut(session: drag, operation: .delete)
        waitUntil { !s.exists("a/x.txt") }
        idle(s)
        XCTAssertEqual(s.names("trash"), ["x.txt"])
        _ = released
    }

    func testALaterDragThatEndedReleasesTheWindowOfADragWhoseEndNeverCame() throws {
        let s = try setup()
        weak var released: BrowserWindowController?
        let lost = NSObject()
        autoreleasepool {
            let window = BrowserWindowController(folder: s.url("a"), select: [], services: s.services)
            window.waitForRows(of: s.url("a"))
            released = window
            window.list.beginDragOut(rows: IndexSet([s.row("x.txt", in: window)]), session: lost)
        }
        XCTAssertNotNil(released, "held while its drag is under way")
        let next = NSObject()
        s.b.list.beginDragOut(rows: IndexSet([s.row("y.txt", in: s.b)]), session: next)
        XCTAssertNotNil(released, "a drag that only began releases nothing: the first one may still end late")
        s.b.list.endDragOut(session: next, operation: .copy)
        waitUntil { released == nil }
        XCTAssertTrue(s.exists("a/x.txt"))
        XCTAssertTrue(s.exists("b/y.txt"))
    }

    func testATrashedDragLeavesASelectionElsewhereAlone() throws {
        let s = try setup()
        let list = s.a.list
        let drag = NSObject()
        list.beginDragOut(rows: IndexSet([s.row("x.txt", in: s.a)]), session: drag)
        list.showSelection(["sub"])
        list.endDragOut(session: drag, operation: .delete)
        waitUntil { !s.exists("a/x.txt") }
        idle(s)
        XCTAssertEqual(list.selectedItems.map(\.name), ["sub"])
        XCTAssertEqual(s.names("a"), ["sub", "z.txt"])
    }

    func testAMoveByAnotherAppLeavesTheItemsAlone() throws {
        let s = try setup()
        let list = s.a.list
        let first = NSObject()
        list.beginDragOut(rows: IndexSet([s.row("x.txt", in: s.a)]), session: first)
        list.endDragOut(session: first, operation: .move)
        let second = NSObject()
        list.beginDragOut(rows: IndexSet([s.row("z.txt", in: s.a)]), session: second)
        list.endDragOut(session: second, operation: .copy)
        XCTAssertTrue(s.center.jobs.isEmpty)
        XCTAssertNil(s.center.undoAction)
        XCTAssertEqual(s.names("a"), ["sub", "x.txt", "z.txt"])
        XCTAssertEqual(s.names("trash"), [])
    }

    // MARK: - Two drags out at once

    func testTheLateEndOfADragTrashesItsOwnItemsNeverThoseOfTheNextOne() throws {
        let s = try setup()
        let list = s.a.list
        let first = NSObject()
        let second = NSObject()
        list.beginDragOut(rows: IndexSet([s.row("x.txt", in: s.a)]), session: first)
        list.beginDragOut(rows: IndexSet([s.row("z.txt", in: s.a)]), session: second)
        list.endDragOut(session: first, operation: .delete)
        waitUntil { !s.exists("a/x.txt") }
        idle(s)
        XCTAssertEqual(s.names("trash"), ["x.txt"])
        list.endDragOut(session: second, operation: .copy)
        idle(s)
        XCTAssertEqual(s.names("a"), ["sub", "z.txt"])
        XCTAssertEqual(s.names("trash"), ["x.txt"])
    }

    func testTwoDragsOfTwoListsWhoseEndsComeLateEachTrashTheirOwn() throws {
        let s = try setup()
        let first = NSObject()
        let second = NSObject()
        s.a.list.beginDragOut(rows: IndexSet([s.row("x.txt", in: s.a)]), session: first)
        s.b.list.beginDragOut(rows: IndexSet([s.row("y.txt", in: s.b)]), session: second)
        s.a.list.endDragOut(session: first, operation: .delete)
        waitUntil { !s.exists("a/x.txt") }
        idle(s)
        XCTAssertTrue(s.exists("b/y.txt"))
        s.b.list.endDragOut(session: second, operation: .delete)
        waitUntil { !s.exists("b/y.txt") }
        idle(s)
        XCTAssertEqual(s.names("trash"), ["x.txt", "y.txt"])
        XCTAssertTrue(s.exists("a/z.txt"))
    }

    func testEndsInTheOtherOrderNeverTrashTheItemsOfTheOtherDrag() throws {
        for sameList in [true, false] {
            let s = try setup()
            let first = NSObject()
            let second = NSObject()
            let other = sameList ? s.a : s.b
            let otherName = sameList ? "z.txt" : "y.txt"
            let otherFolder = sameList ? "a" : "b"
            s.a.list.beginDragOut(rows: IndexSet([s.row("x.txt", in: s.a)]), session: first)
            other.list.beginDragOut(rows: IndexSet([s.row(otherName, in: other)]), session: second)
            other.list.endDragOut(session: second, operation: .delete)
            waitUntil { !s.exists("\(otherFolder)/\(otherName)") }
            idle(s)
            // The later drag has ended: the first one, still without an end, is let go of. Its late end changes
            // nothing, and never takes the items of the other drag.
            s.a.list.endDragOut(session: first, operation: .delete)
            other.list.endDragOut(session: second, operation: .delete)
            idle(s)
            XCTAssertEqual(s.names("trash"), [otherName], "same list: \(sameList)")
            XCTAssertTrue(s.exists("a/x.txt"), "same list: \(sameList)")
        }
    }
}
