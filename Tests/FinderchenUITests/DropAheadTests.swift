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
        let s = try setup()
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
        let s = try setup()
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
}
