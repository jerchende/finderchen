import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The windows and the one operation center they share.
@MainActor
final class OperationWiringTests: XCTestCase {
    func testAllWindowsShareOneCenterThatNeverTouchesTheRealTrash() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        let copy = services
        XCTAssertTrue(services.operations === copy.operations)
        let environment = services.operations.environment
        XCTAssertTrue(environment.trasher is FakeTrasher)
    }

    func testEveryWindowOnAChangedFolderReloadsAtOnce() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let first = manager.newWindow(at: a)
        let second = manager.newWindow(at: a)
        let other = manager.newWindow(at: b)
        for window in [first, second] { window.waitForRows(of: a) }
        other.waitForRows(of: b)
        let loads = [first, second, other].map(\.model.loadToken)
        // Straight from the center, so that no file watcher can be what reloads.
        services.operations.onFoldersChanged?([a])
        XCTAssertEqual(first.model.loadToken, loads[0] + 1)
        XCTAssertEqual(second.model.loadToken, loads[1] + 1)
        XCTAssertEqual(other.model.loadToken, loads[2])
    }

    func testARenameShowsInEveryWindowWithoutWaitingForTheWatcher() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let first = manager.newWindow(at: a)
        let second = manager.newWindow(at: a)
        first.waitForRows(of: a)
        second.waitForRows(of: a)
        var result: Result<URL, FileFailure>?
        Task { result = await services.operations.rename(a.appendingPathComponent("one.txt"), to: "two.txt") }
        waitUntil { result != nil }
        XCTAssertEqual(try result?.get().lastPathComponent, "two.txt")
        waitUntil { first.model.rows.map(\.name) == ["two.txt"] && second.model.rows.map(\.name) == ["two.txt"] }
    }

    func testAWindowFollowsAFolderThatWasRenamed() throws {
        let scratch = try Scratch()
        let sub = try scratch.folder("a/sub")
        let deep = try scratch.folder("a/sub/deep")
        try scratch.file("a/sub/deep/x.txt")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let inside = manager.newWindow(at: sub)
        let below = manager.newWindow(at: deep)
        let unrelated = manager.newWindow(at: try scratch.folder("b"))
        inside.waitForRows(of: sub)
        below.waitForRows(of: deep)
        unrelated.waitForRows(of: scratch.url.appendingPathComponent("b"))
        let renamed = scratch.url.appendingPathComponent("a/renamed", isDirectory: true)
        try FileManager.default.moveItem(at: sub, to: renamed)
        services.operations.onMoved?(sub, renamed)
        let newDeep = renamed.appendingPathComponent("deep", isDirectory: true)
        inside.waitForRows(of: renamed)
        below.waitForRows(of: newDeep)
        XCTAssertEqual(below.model.rows.map(\.name), ["x.txt"])
        XCTAssertTrue(unrelated.model.folder.isSamePlace(as: scratch.url.appendingPathComponent("b")))
        // The history now names the new place.
        XCTAssertTrue(inside.history.current.isSamePlace(as: renamed))
    }

    func testAWindowStillOpeningAMovedFolderFollowsIt() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let sub = try scratch.folder("a/sub")
        try scratch.file("a/sub/x.txt")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: a)
        window.waitForRows(of: a)
        window.go(to: sub)
        XCTAssertTrue(window.model.requestedFolder.isSamePlace(as: sub))
        let renamed = scratch.url.appendingPathComponent("a/renamed", isDirectory: true)
        try FileManager.default.moveItem(at: sub, to: renamed)
        services.operations.onMoved?(sub, renamed)
        window.waitForRows(of: renamed)
        XCTAssertEqual(window.model.rows.map(\.name), ["x.txt"])
        // One visit, not two: Back goes to `a`.
        window.goBack(nil)
        window.waitForRows(of: a)
    }

    func testMovedFolderTakesSortOrderAndFavouriteAlong() throws {
        let scratch = try Scratch()
        let sub = try scratch.folder("a/sub")
        let renamed = scratch.url.appendingPathComponent("a/renamed", isDirectory: true)
        let services = try testServices(scratch)
        let bySize = FinderchenKit.SortOrder(key: .size, ascending: false)
        services.sorts.value.set(bySize, for: sub)
        services.favorites.value = Favorites(folders: [sub])
        let manager = WindowManager(services: services, showsWindows: false)
        services.operations.onMoved?(sub, renamed)
        XCTAssertEqual(services.sorts.value.order(for: renamed), bySize)
        XCTAssertEqual(services.sorts.value.order(for: sub), .byName)
        XCTAssertEqual(services.favorites.value.folders.map(\.path), [renamed.path])
        XCTAssertEqual(manager.sidebar.favorites.map(\.url.path), [renamed.path])
    }

    func testNothingIsWrittenWhenNothingMoves() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        _ = WindowManager(services: services, showsWindows: false)
        services.flushStores()
        let support = scratch.url.appendingPathComponent("support")
        let sorts = support.appendingPathComponent("sorts.json")
        let favorites = support.appendingPathComponent("favorites.json")
        // A file is written atomically, so a rewrite gives it a new file number.
        func numbers() -> [Int?] {
            [sorts, favorites].map { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.systemFileNumber] as? Int }
        }
        let before = numbers()
        services.operations.onMoved?(
            scratch.url.appendingPathComponent("x", isDirectory: true), scratch.url.appendingPathComponent("y", isDirectory: true))
        services.flushStores()
        XCTAssertEqual(before, numbers())
    }

    func testLeftoversOfACrashAreRemovedWhenAWindowHasArrived() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/keep.txt")
        let services = try testServices(scratch)
        let installation = PartialNames.installation(in: scratch.url.appendingPathComponent("support"))
        // A process id above any real one: its writer is certainly dead.
        let leftover = a.appendingPathComponent(".finderchen-\(installation)-2000000000-\(UUID().uuidString).partial")
        try Data(count: 10).write(to: leftover)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: a)
        window.waitForRows(of: a)
        waitUntil { !FileManager.default.fileExists(atPath: leftover.path) }
        XCTAssertEqual(window.model.rows.map(\.name), ["keep.txt"])
    }
}
