import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// A drag asks ahead for the facts of the targets it can reach in a window, so that the one under the pointer is
/// offered at once. What a drop does is still decided only from facts read in the background for that drag and
/// target.
@MainActor
final class DropAheadTests: XCTestCase {
    /// Lookups by target path, counted on the worker threads.
    final class Asks: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func add(_ folder: URL) {
            lock.lock()
            counts[folder.standardizedFileURL.path, default: 0] += 1
            lock.unlock()
        }
        func count(_ folder: URL) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[folder.standardizedFileURL.path] ?? 0
        }
        var all: [String: Int] {
            lock.lock()
            defer { lock.unlock() }
            return counts
        }
    }

    private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let window: BrowserWindowController
        let asks: Asks

        func url(_ path: String) -> URL { scratch.url.appendingPathComponent(path, isDirectory: true) }
        func drag(_ paths: [String]) -> FakeDrag {
            FakeDrag(paths.map { scratch.url.appendingPathComponent($0) }, on: scratch.pasteboard())
        }
    }

    /// Window on "a" (x.txt, folders sub and sub2, link to c), "b" (folder inner, package Thing.app), "c".
    private func setup(
        favorites: [String] = ["c"], volumes: (Scratch) throws -> [Volume] = { _ in [] },
        configure: (inout Services) -> Void = { _ in }
    ) throws -> Setup {
        let scratch = try Scratch()
        try scratch.file("a/x.txt", size: 3)
        try scratch.folder("a/sub")
        try scratch.folder("a/sub2")
        try scratch.folder("b/inner")
        try scratch.folder("b/Thing.app")
        try scratch.folder("c")
        try FileManager.default.createSymbolicLink(at: scratch.url.appendingPathComponent("a/link"), withDestinationURL: scratch.url.appendingPathComponent("c"))
        let asks = Asks()
        var services = try testServices(scratch)
        services.favorites.value = Favorites(folders: favorites.map { scratch.url.appendingPathComponent($0, isDirectory: true) })
        let listed = try volumes(scratch)
        services.volumes = { listed }
        services.sameVolume = { item, folder in
            asks.add(folder)
            return OperationEnvironment.sameDevice(item, folder)
        }
        configure(&services)
        let manager = WindowManager(services: services, showsWindows: false)
        let a = scratch.url.appendingPathComponent("a", isDirectory: true)
        let window = manager.newWindow(at: a)
        window.waitForRows(of: a)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        waitUntil { manager.sidebar.volumes == listed && window.sidebar.dropTargets.count == favorites.count + listed.count }
        window.drops.isDragGoingOn = { true }
        return Setup(scratch: scratch, services: services, manager: manager, window: window, asks: asks)
    }

    private func row(_ name: String, in window: BrowserWindowController) -> Int {
        window.list.items.firstIndex { $0.name == name } ?? -1
    }

    private func hover(_ s: Setup, _ drag: FakeDrag, row: Int) -> NSDragOperation {
        s.window.list.tableView(s.window.list.table, validateDrop: drag, proposedRow: row, proposedDropOperation: .on)
    }

    func testEnteringAWindowAsksOnceForEveryTargetInReach() throws {
        // No time limit a slow machine could reach: a time-out would start a second lookup.
        let s = try setup(configure: { $0.checkTimeout = 30 })
        let drag = s.drag(["b/inner"])
        // The pointer comes in over a file row: the folder shown.
        XCTAssertEqual(hover(s, drag, row: row("x.txt", in: s.window)), [])
        waitUntil { !s.window.drops.isAskingAny(drag) }
        let asked = s.window.drops.askedTargets(drag)
        for path in ["a", "a/sub", "a/sub2", "c"] {
            XCTAssertTrue(asked.contains(s.url(path).standardizedFileURL.path), path)
            XCTAssertEqual(s.asks.count(s.url(path)), 1, path)
        }
        XCTAssertFalse(asked.contains(s.url("a/link").standardizedFileURL.path), "a link takes no drop in the list")
        for segment in s.window.pathBar.dropTargets { XCTAssertTrue(asked.contains(segment.standardizedFileURL.path)) }
        XCTAssertLessThanOrEqual(asked.count, DropCoordinator.aheadLimit + 1)
        // Hovering on does not ask again.
        for name in ["sub", "sub2", "x.txt"] { _ = hover(s, drag, row: row(name, in: s.window)) }
        _ = s.window.drops.update(drag, target: s.url("c"))
        drainMainQueue()
        XCTAssertTrue(s.asks.all.values.allSatisfy { $0 == 1 }, "\(s.asks.all)")
    }

    /// The ask ahead for the target under the pointer is answered, and its run is gone, before the pointer's update
    /// decides: the answer waits on the main queue behind that very update. The pointer must not look up again.
    func testAnAnswerNotAppliedYetIsNotAskedForAgainByThePointer() throws {
        // No time limit a stalled machine could reach: a time-out would start the pointer's own lookup.
        let s = try setup(configure: { $0.checkTimeout = 30 })
        let drag = s.drag(["b/inner"])
        let drops = s.window.drops
        drops.now = {
            // Called by the update once an ask ahead is running (not yet while the asks are only queued): hold the
            // main thread, without running its queue, until that lookup has ended.
            // All of them (the count is stable while the main thread is held), so the one for "a" is done for sure.
            let running = drops.runningAhead(drag)
            if running >= 1 {
                let deadline = Date().addingTimeInterval(30)
                while drops.finishedChecks(drag) < running && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
                XCTAssertGreaterThanOrEqual(drops.finishedChecks(drag), running, "the lookups ended")
            }
            return ProcessInfo.processInfo.systemUptime
        }
        _ = drops.update(drag, target: s.url("a"))
        drops.now = { ProcessInfo.processInfo.systemUptime }
        waitUntil { !drops.isAskingAny(drag) }
        drainMainQueue()
        XCTAssertEqual(s.asks.count(s.url("a")), 1, "looked up once for this drag")
        XCTAssertNotEqual(drops.update(drag, target: s.url("a")), [], "and the answer is in")
    }

    /// The pointer got to a target while its ask ahead ran, and that ask runs out of time: the pointer's own budget
    /// starts then, and the lookup, slow but alive, still answers it.
    func testASlowAskAheadStillAnswersThePointerWhoJoinedIt() throws {
        let valve = Valve { $0.standardizedFileURL.path.hasSuffix("/a") }
        defer { valve.open() }
        // The ask ahead gives up after 0.2 s; the pointer's own limit is as long as any wait of the test.
        let s = try valveSetup(valve, timeout: 30)
        let drag = s.drag(["b/inner"])
        let drops = s.window.drops
        drops.aheadTimeLimit = 0.2
        _ = drops.update(drag, target: s.url("a"))
        // The ask ahead for "a" is held; its time-out comes and is applied.
        waitUntil { drops.runningAhead(drag) == 0 }
        valve.open()
        waitUntil { drops.update(drag, target: s.url("a")) == .move }
    }

    /// The same, but the lookup never answers: the pointer's own time-out is the answer, once, for the drag.
    func testAPointerTargetWhoseLookupNeverAnswersEndsInTheTimeOutAnswer() throws {
        let valve = Valve { $0.standardizedFileURL.path.hasSuffix("/a") }
        defer { valve.open() }
        let s = try valveSetup(valve, timeout: 0.3)
        let drag = s.drag(["b/inner"])
        _ = s.window.drops.update(drag, target: s.url("a"))
        waitUntil { !s.window.drops.isAskingAny(drag) }
        XCTAssertEqual(s.window.drops.update(drag, target: s.url("a")), [], "nothing is offered for a time-out")
        XCTAssertFalse(s.window.drops.isAskingAny(drag), "and nothing asks again for this drag")
    }

    func testATargetWhoseFactsAreInIsOfferedInTheSameCall() throws {
        let s = try setup()
        let drag = s.drag(["b/inner"])
        _ = hover(s, drag, row: row("x.txt", in: s.window))
        waitUntil { !s.window.drops.isAskingAny(drag) }
        XCTAssertEqual(s.window.drops.update(drag, target: s.url("c")), .move, "the favourite at once")
        XCTAssertEqual(hover(s, drag, row: row("sub", in: s.window)), .move, "the first call over the row")
        XCTAssertTrue(s.window.list.tableView(s.window.list.table, acceptDrop: drag, row: row("sub", in: s.window), dropOperation: .on))
        waitUntil { FileManager.default.fileExists(atPath: s.url("a/sub/inner").path) }
        waitUntil { s.services.isSettled }
    }

    func testTheFolderOpenedDuringTheDragIsAskedForAndOnlyWhileADragGoesOn() throws {
        let s = try setup()
        let drag = s.drag(["a/x.txt"])
        _ = hover(s, drag, row: row("sub", in: s.window))
        waitUntil { !s.window.drops.isAskingAny(drag) }
        s.window.go(to: s.url("b"))
        s.window.waitForRows(of: s.url("b"))
        waitUntil { s.window.drops.askedTargets(drag).contains(s.url("b/inner").standardizedFileURL.path) }
        XCTAssertFalse(s.window.drops.askedTargets(drag).contains(s.url("b/Thing.app").standardizedFileURL.path), "a package is no target")
        waitUntil { !s.window.drops.isAskingAny(drag) }
        // The drag is over: going elsewhere asks nothing.
        s.window.drops.isDragGoingOn = { false }
        let before = s.window.drops.askedTargets(drag)
        s.window.go(to: s.url("a"))
        s.window.waitForRows(of: s.url("a"))
        drainMainQueue()
        XCTAssertEqual(s.window.drops.askedTargets(drag), before)
    }

    func testFolderRowsThatScrollInAreAskedFor() throws {
        let s = try setup()
        let many = try s.scratch.folder("many")
        for index in 0..<150 { try s.scratch.folder(String(format: "many/f%03d", index)) }
        s.window.window?.setContentSize(NSSize(width: 900, height: 400))
        s.window.go(to: many)
        s.window.waitForRows(of: many)
        s.window.window?.contentView?.layoutSubtreeIfNeeded()
        let drag = s.drag(["a/x.txt"])
        XCTAssertEqual(hover(s, drag, row: 0), [])
        waitUntil { !s.window.drops.isAskingAny(drag) }
        let last = many.appendingPathComponent("f149").standardizedFileURL.path
        XCTAssertFalse(s.window.drops.askedTargets(drag).contains(last), "not in sight yet")
        s.window.list.table.scrollRowToVisible(149)
        waitUntil { s.window.drops.askedTargets(drag).contains(last) }
        waitUntil { !s.window.drops.isAskingAny(drag) }
        XCTAssertEqual(hover(s, drag, row: 149), .move)
    }

    func testTheLookupsOfOneDragAreNotSharedWithTheNext() throws {
        let s = try setup(configure: { $0.checkTimeout = 30 })
        let first = s.drag(["b/inner"])
        _ = hover(s, first, row: row("x.txt", in: s.window))
        waitUntil { !s.window.drops.isAskingAny(first) }
        let second = s.drag(["b/inner"])
        _ = hover(s, second, row: row("x.txt", in: s.window))
        waitUntil { !s.window.drops.isAskingAny(second) }
        XCTAssertEqual(s.asks.count(s.url("a/sub")), 2, "each drag reads for itself")
        XCTAssertEqual(s.asks.count(s.url("c")), 2)
    }

    func testNothingIsAskedAheadForAVolumeThatIsBeingEjected() throws {
        let recorder = EjectRecorder()
        recorder.holds = true
        var volume: Volume?
        let s = try setup(
            volumes: { scratch in
                let v = Volume(
                    url: try scratch.folder("vol"), name: "Extern", isEjectable: true, isNetwork: false, freeBytes: 1,
                    deviceID: "disk9", identity: "uuid:Extern")
                volume = v
                return [v]
            },
            configure: { services in services.eject = { try await recorder.eject($0) } })
        let ejecting = try XCTUnwrap(volume)
        Task { _ = await s.manager.sidebar.eject(ejecting) }
        waitUntil { s.manager.sidebar.isEjecting(ejecting) }
        let drag = s.drag(["a/x.txt"])
        _ = hover(s, drag, row: row("sub", in: s.window))
        waitUntil { !s.window.drops.isAskingAny(drag) }
        XCTAssertFalse(s.window.drops.askedTargets(drag).contains(s.url("vol").standardizedFileURL.path))
        XCTAssertEqual(s.asks.count(s.url("vol")), 0)
        XCTAssertTrue(s.window.drops.askedTargets(drag).contains(s.url("c").standardizedFileURL.path), "the others as usual")
        recorder.release()
        waitUntil { !s.manager.sidebar.isEjecting(ejecting) }
    }
    // MARK: - Width, order, time-outs (fix round 1, F3)

    /// Lookups of the held targets wait until it opens; counts how many run at once.
    final class Valve: @unchecked Sendable {
        private let condition = NSCondition()
        private var isOpen = false
        private var running = 0
        private var passes = 0
        private(set) var mostAtOnce = 0
        let holds: @Sendable (URL) -> Bool

        init(holds: @escaping @Sendable (URL) -> Bool) { self.holds = holds }

        func pass(_ folder: URL) {
            condition.lock()
            passes += 1
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            while !isOpen && holds(folder) { condition.wait() }
            running -= 1
            condition.unlock()
        }

        func open() {
            condition.lock()
            isOpen = true
            condition.broadcast()
            condition.unlock()
        }

        var most: Int {
            condition.lock()
            defer { condition.unlock() }
            return mostAtOnce
        }

        /// How many looks came to the valve, held or not.
        var total: Int {
            condition.lock()
            defer { condition.unlock() }
            return passes
        }
    }

    private func valveSetup(_ valve: Valve, timeout: TimeInterval = 30, favorites: [String] = ["c"]) throws -> Setup {
        try setup(favorites: favorites, configure: { services in
            services.checkTimeout = timeout
            services.sameVolume = { item, folder in
                valve.pass(folder)
                return OperationEnvironment.sameDevice(item, folder)
            }
        })
    }

    /// A tall window on a folder with more folder rows in sight than the cap.
    private func many(_ s: Setup, count: Int = 80) throws -> URL {
        let many = try s.scratch.folder("many")
        for index in 0..<count { try s.scratch.folder(String(format: "many/f%03d", index)) }
        s.window.window?.setContentSize(NSSize(width: 900, height: 3_000))
        s.window.go(to: many)
        s.window.waitForRows(of: many)
        s.window.window?.contentView?.layoutSubtreeIfNeeded()
        return many
    }

    func testNoMoreThanTheWidthRunAtOnceAndTheCapHolds() throws {
        let valve = Valve { _ in true }
        defer { valve.open() }
        let s = try valveSetup(valve)
        let many = try many(s)
        XCTAssertGreaterThan(s.window.list.rowDropTargets.count, DropCoordinator.aheadLimit, "more in sight than the cap")
        let drag = s.drag(["a/x.txt"])
        _ = hover(s, drag, row: -1)
        waitUntil { s.window.drops.runningAhead(drag) == DropCoordinator.aheadWidth }
        drainMainQueue()
        XCTAssertEqual(s.window.drops.runningAhead(drag), DropCoordinator.aheadWidth)
        valve.open()
        waitUntil { !s.window.drops.isAskingAny(drag) }
        XCTAssertLessThanOrEqual(valve.most, DropCoordinator.aheadWidth + 1, "the width, and the pointer's own ask")
        XCTAssertEqual(s.window.drops.aheadOrder(drag).count, DropCoordinator.aheadLimit, "the cap")
        XCTAssertEqual(s.window.drops.askedTargets(drag).count, DropCoordinator.aheadLimit)
        _ = many
    }

    /// No update for longer than the gap: the drag ended outside the window, or in another one. What waits in its
    /// queue is not started when a running ask ahead finishes.
    func testAQueueOfADragThatEndedStartsNothing() throws {
        let valve = Valve { _ in true }
        defer { valve.open() }
        let s = try valveSetup(valve)
        let many = try many(s)
        var clock: TimeInterval = 100
        s.window.drops.now = { clock }
        let drag = s.drag(["a/x.txt"])
        _ = hover(s, drag, row: -1)
        waitUntil { s.window.drops.runningAhead(drag) == DropCoordinator.aheadWidth }
        clock += 5
        valve.open()
        waitUntil { s.window.drops.runningAhead(drag) == 0 }
        drainMainQueue()
        // What could still be on its way to the valve gets there: a started ask is counted when it looks.
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertLessThanOrEqual(valve.total, DropCoordinator.aheadWidth + 1, "the width and the pointer's ask, no more")
        XCTAssertFalse(s.window.drops.isAskingAny(drag), "the queue is dropped: nothing waits for it")
        _ = many
    }

    func testTheShownFolderThenSidebarAndPathThenRowsFromThePointerOut() throws {
        let s = try setup()
        let many = try many(s, count: 60)
        let drag = s.drag(["a/x.txt"])
        _ = hover(s, drag, row: 30)
        waitUntil { !s.window.drops.isAskingAny(drag) }
        let order = s.window.drops.aheadOrder(drag)
        let head = [many] + s.window.sidebar.dropTargets + s.window.pathBar.dropTargets.filter { !$0.isSamePlace(as: many) }
        XCTAssertEqual(Array(order.prefix(head.count)), head.map { $0.standardizedFileURL.path })
        let rows = order.dropFirst(head.count).map { ($0 as NSString).lastPathComponent }
        XCTAssertEqual(Array(rows.prefix(3)), ["f030", "f031", "f029"], "from the row under the pointer outwards")
    }

    func testThePointersTargetIsAnsweredWhileAsksAheadAreHeld() throws {
        let sub = "a/sub"
        let valve = Valve { !$0.standardizedFileURL.path.hasSuffix(sub) }
        defer { valve.open() }
        // The folder shown and three favourites fill the width before the rows: the row "sub" waits in the queue.
        let s = try valveSetup(valve, favorites: ["c", "b", "b/inner"])
        let drag = s.drag(["a/x.txt"])
        _ = hover(s, drag, row: row("x.txt", in: s.window))
        waitUntil { s.window.drops.runningAhead(drag) == DropCoordinator.aheadWidth }
        XCTAssertFalse(s.window.drops.aheadOrder(drag).prefix(DropCoordinator.aheadWidth).contains(s.url("a/sub").standardizedFileURL.path))
        waitUntil { self.hover(s, drag, row: self.row("sub", in: s.window)) == .move }
        valve.open()
        waitUntil { !s.window.drops.isAskingAny(drag) }
    }

    func testAnAskAheadThatRanOutIsAskedAgainUnderThePointer() throws {
        let valve = Valve { $0.standardizedFileURL.path.hasSuffix("a/sub") }
        defer { valve.open() }
        let s = try valveSetup(valve, timeout: 0.2)
        let drag = s.drag(["b/inner"])
        _ = hover(s, drag, row: row("x.txt", in: s.window))
        let sub = s.url("a/sub").standardizedFileURL.path
        waitUntil { s.window.drops.aheadOrder(drag).contains(sub) && !s.window.drops.isAskingAny(drag) }
        XCTAssertFalse(s.window.drops.askedTargets(drag).contains(sub), "ran out ahead: not taken as the answer")
        valve.open()
        waitUntil { self.hover(s, drag, row: self.row("sub", in: s.window)) == .move }
    }

    func testAnEndedDragAsksNothing() throws {
        let s = try setup()
        var clock: TimeInterval = 100
        s.window.drops.now = { clock }
        let drag = s.drag(["a/x.txt"])
        _ = hover(s, drag, row: row("sub", in: s.window))
        waitUntil { !s.window.drops.isAskingAny(drag) }
        // No update for a while: the drag ended or left the window, while the button is down for something else.
        clock += 5
        let before = s.window.drops.askedTargets(drag)
        s.window.go(to: s.url("b"))
        s.window.waitForRows(of: s.url("b"))
        drainMainQueue()
        XCTAssertEqual(s.window.drops.askedTargets(drag), before)
        // A drop ends the drag: it is forgotten.
        _ = hover(s, drag, row: row("inner", in: s.window))
        waitUntil { self.hover(s, drag, row: self.row("inner", in: s.window)) == .move }
        XCTAssertTrue(s.window.list.tableView(s.window.list.table, acceptDrop: drag, row: row("inner", in: s.window), dropOperation: .on))
        XCTAssertEqual(s.window.drops.askedTargets(drag), [])
        waitUntil { s.services.isSettled }
    }
}
