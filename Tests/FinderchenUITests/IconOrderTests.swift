import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// One line of icon requests for all windows: the front window first, then other windows that are seen, then the rest.
/// The worker is held in its first icon until all requests are made, so the order does not depend on speed.
@MainActor
final class IconOrderTests: XCTestCase {
    private let light = NSAppearance(named: .aqua)!
    private let root = URL(fileURLWithPath: "/finderchen-icon-order", isDirectory: true)

    /// What the worker loaded, in order; safe from any thread.
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        private var held = false
        let entered = DispatchSemaphore(value: 0)
        let hold = DispatchSemaphore(value: 0)

        var loaded: [String] { lock.lock(); defer { lock.unlock() }; return names }

        func record(_ path: String) {
            let name = String(path.split(separator: "/").last ?? "")
            lock.lock()
            names.append(name)
            let first = !held
            held = true
            lock.unlock()
            if first {
                entered.signal()
                hold.wait()
            }
        }
    }

    private struct Rig {
        let provider: IconProvider
        let log: Log
        let windows: [String: IconProvider.Requester]
    }

    private let owners = (0..<4).map { _ in NSObject() }

    private func rig(limit: Int = 64, _ names: [String]) -> Rig {
        let log = Log()
        let provider = IconProvider(backlogLimit: limit) { path in
            log.record(path)
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        var windows: [String: IconProvider.Requester] = [:]
        for (index, name) in names.enumerated() { windows[name] = ObjectIdentifier(owners[index]) }
        return Rig(provider: provider, log: log, windows: windows)
    }

    /// Asks for the icon of `name` for `window`; the callback adds the name to `delivered`.
    private func ask(_ rig: Rig, _ window: String, _ name: String, into delivered: Delivered) {
        _ = rig.provider.icon(for: FinderchenUITests.folder(name), in: root, appearance: light, requester: rig.windows[window]) { _ in
            delivered.names.append(name)
        }
    }

    private final class Delivered { var names: [String] = [] }

    /// Holds the worker in a first request, so everything after it queues up; returns once the worker holds.
    private func hold(_ rig: Rig, _ delivered: Delivered) {
        _ = rig.provider.icon(for: FinderchenUITests.folder("held"), in: root, appearance: light, requester: nil) { _ in delivered.names.append("held") }
        XCTAssertEqual(rig.log.entered.wait(timeout: .now() + 30), .success, "the worker holds the first icon")
    }

    private func finish(_ rig: Rig) {
        rig.log.hold.signal()
        waitUntil { rig.provider.pendingCount == 0 }
    }

    func testFrontWindowIsServedFirstThenOthersNewestFirst() {
        let r = rig(["a", "b"])
        let delivered = Delivered()
        r.provider.setFront(r.windows["b"])
        hold(r, delivered)
        for name in ["a1", "a2", "a3"] { ask(r, "a", name, into: delivered) }
        for name in ["b1", "b2"] { ask(r, "b", name, into: delivered) }
        finish(r)
        XCTAssertEqual(r.log.loaded, ["held", "b2", "b1", "a3", "a2", "a1"])
        XCTAssertEqual(Set(delivered.names), ["held", "a1", "a2", "a3", "b1", "b2"], "every row gets its icon")
    }

    func testFrontChangeReordersWhatWaits() {
        let r = rig(["a", "b"])
        let delivered = Delivered()
        r.provider.setFront(r.windows["b"])
        hold(r, delivered)
        for name in ["a1", "a2"] { ask(r, "a", name, into: delivered) }
        ask(r, "b", "b1", into: delivered)
        r.provider.setFront(r.windows["a"])
        finish(r)
        XCTAssertEqual(r.log.loaded, ["held", "a2", "a1", "b1"])
    }

    func testWindowsOfEqualRankTakeTurns() {
        let r = rig(["a", "b", "c"])
        let delivered = Delivered()
        r.provider.setFront(r.windows["c"])
        hold(r, delivered)
        for name in ["a1", "a2", "a3"] { ask(r, "a", name, into: delivered) }
        for name in ["b1", "b2", "b3"] { ask(r, "b", name, into: delivered) }
        finish(r)
        let order = Array(r.log.loaded.dropFirst())
        XCTAssertEqual(order.count, 6)
        for pair in stride(from: 0, to: 6, by: 2) {
            XCTAssertNotEqual(order[pair].first, order[pair + 1].first, "neither window waits for the other to finish: \(order)")
        }
    }

    func testWindowsThatAreNotSeenComeLast() {
        let r = rig(["a", "b", "c"])
        let delivered = Delivered()
        r.provider.setFront(r.windows["c"])
        r.provider.setSeen(r.windows["a"]!, false)
        hold(r, delivered)
        ask(r, "a", "a1", into: delivered)
        ask(r, "b", "b1", into: delivered)
        ask(r, "c", "c1", into: delivered)
        finish(r)
        XCTAssertEqual(r.log.loaded, ["held", "c1", "b1", "a1"])
    }

    func testFastScrollingWindowCannotPushOutAnother() {
        let r = rig(limit: 3, ["a", "b"])
        let delivered = Delivered()
        r.provider.setFront(r.windows["b"])
        hold(r, delivered)
        for name in ["a1", "a2"] { ask(r, "a", name, into: delivered) }
        for index in 0..<40 { ask(r, "b", "b\(index)", into: delivered) }
        XCTAssertEqual(r.provider.pendingCount, 1 + 2 + 3, "the held one, both of a, the newest three of b")
        finish(r)
        XCTAssertTrue(delivered.names.contains("a1") && delivered.names.contains("a2"), "the other window is served in the end")
        XCTAssertEqual(r.log.loaded.count, 6)
    }

    func testPathAskedByTwoWindowsGoesToBoth() {
        let r = rig(["a", "b"])
        let delivered = Delivered()
        hold(r, delivered)
        ask(r, "a", "shared", into: delivered)
        ask(r, "b", "shared", into: delivered)
        XCTAssertEqual(r.provider.pendingCount, 2, "one path in flight, one waiting")
        finish(r)
        XCTAssertEqual(delivered.names.filter { $0 == "shared" }.count, 2)
    }

    func testClosedWindowIsNotServed() {
        let r = rig(["a", "b"])
        let delivered = Delivered()
        hold(r, delivered)
        ask(r, "a", "a1", into: delivered)
        ask(r, "b", "b1", into: delivered)
        r.provider.forget(r.windows["a"]!)
        XCTAssertEqual(r.provider.pendingCount, 2, "the held one and b1")
        finish(r)
        XCTAssertEqual(r.log.loaded, ["held", "b1"])
        XCTAssertFalse(delivered.names.contains("a1"))
    }

    /// Two real windows of a manager, an icon provider that records what it loads, and its first load held.
    private struct Windows {
        let manager: WindowManager
        let first: BrowserWindowController
        let second: BrowserWindowController
        let provider: IconProvider
        let log: Log
        let delivered = Delivered()
        let scratch: Scratch
    }

    private func windows(isSeen: ((BrowserWindowController) -> Bool)? = nil) throws -> Windows {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let log = Log()
        services.icons = IconProvider { path in
            log.record(path)
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        let manager = WindowManager(services: services, showsWindows: false)
        if let isSeen { manager.isShowingJobs = isSeen }
        let first = manager.newWindow(at: try scratch.folder("one"))
        let second = manager.newWindow(at: try scratch.folder("two"))
        let rig = Windows(manager: manager, first: first, second: second, provider: services.icons, log: log, scratch: scratch)
        _ = rig.provider.icon(for: FinderchenUITests.folder("held"), in: root, appearance: light) { _ in }
        XCTAssertEqual(log.entered.wait(timeout: .now() + 30), .success)
        return rig
    }

    private func ask(_ rig: Windows, _ controller: BrowserWindowController, _ names: [String]) {
        for name in names {
            _ = rig.provider.icon(
                for: FinderchenUITests.folder(name), in: root, appearance: light, requester: ObjectIdentifier(controller.list)
            ) { _ in rig.delivered.names.append(name) }
        }
    }

    private func finish(_ rig: Windows) {
        rig.log.hold.signal()
        waitUntil { rig.provider.pendingCount == 0 }
    }

    /// Both windows stay open and ask; the one that becomes key is served first.
    func testWindowThatBecomesKeyIsServedFirst() throws {
        let rig = try windows()
        ask(rig, rig.first, ["f1", "f2", "f3"])
        ask(rig, rig.second, ["s1", "s2", "s3"])
        rig.second.onBecomeKey?(rig.second)
        finish(rig)
        XCTAssertEqual(Array(rig.log.loaded.dropFirst()), ["s3", "s2", "s1", "f3", "f2", "f1"])

        // And the other way round: the first comes to the front, what waits changes places.
        let again = try windows()
        ask(again, again.first, ["f1", "f2", "f3"])
        ask(again, again.second, ["s1", "s2", "s3"])
        again.first.onBecomeKey?(again.first)
        finish(again)
        XCTAssertEqual(Array(again.log.loaded.dropFirst()), ["f3", "f2", "f1", "s3", "s2", "s1"])
    }

    /// A window that is not seen (covered, minimized) is told through the occlusion notification and is served last.
    func testWindowThatIsNotSeenIsServedLast() throws {
        var hidden: BrowserWindowController?
        let rig = try windows { $0 !== hidden }
        hidden = rig.first
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: rig.first.window)
        ask(rig, rig.first, ["f1", "f2"])
        ask(rig, rig.second, ["s1", "s2"])
        finish(rig)
        XCTAssertEqual(Array(rig.log.loaded.dropFirst()), ["s2", "s1", "f2", "f1"])
    }

    /// A closed window is forgotten: what it waited for is not loaded.
    func testClosedWindowIsForgotten() throws {
        let rig = try windows()
        ask(rig, rig.first, ["f1", "f2"])
        ask(rig, rig.second, ["s1"])
        rig.first.window?.close()
        XCTAssertEqual(rig.provider.pendingCount, 2, "the held one and s1")
        finish(rig)
        XCTAssertEqual(rig.log.loaded, ["held", "s1"])
    }
}
