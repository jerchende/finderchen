import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

@MainActor
final class WindowManagerTests: XCTestCase {
    func testNewWindowUsesCurrentFolder() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let manager = WindowManager(services: try testServices(scratch), showsWindows: false)
        let first = manager.newWindow(at: a)
        first.waitForRows(of: a)
        first.go(to: b)
        first.waitForRows(of: b)
        first.newBrowserWindow(nil)
        XCTAssertEqual(manager.controllers.count, 2)
        let second = manager.controllers[1]
        XCTAssertTrue(second.model.requestedFolder.isSamePlace(as: b))
        // New windows are offset, not stacked exactly.
        XCTAssertNotEqual(first.window?.frame.origin, second.window?.frame.origin)
    }

    // MARK: - Start

    func testStartOpensOneWindowInTheStartFolderWithTheFrameOfTheWindowUsedLast() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let start = try scratch.folder("start")
        let services = try testServices(scratch)
        let source = WindowManager(services: services, showsWindows: false)
        let first = source.newWindow(at: a, frame: NSRect(x: 60, y: 80, width: 700, height: 420))
        let second = source.newWindow(at: b, frame: NSRect(x: 100, y: 120, width: 800, height: 500))
        first.sidebarWidth = 250
        second.sidebarWidth = 180
        first.waitForRows(of: a)
        second.waitForRows(of: b)
        // The first one was in front last, though the second is newer.
        first.onBecomeKey?(first)
        source.saveState()
        services.windows.flush()

        let again = try testServices(scratch)
        again.view.value.newWindowFolder = start
        let manager = WindowManager(services: again, showsWindows: false)
        manager.restore()
        XCTAssertEqual(manager.controllers.count, 1, "one window, not the windows of the last run")
        let window = manager.controllers[0]
        window.waitForRows(of: start)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.sidebarWidth, 250)
        let screens = NSScreen.screens.map(\.visibleFrame)
        if !screens.isEmpty {
            XCTAssertEqual(window.window?.frame.size, WindowManager.fit(NSRect(x: 60, y: 80, width: 700, height: 420), onto: screens).size)
        }
    }

    func testTheStartFolderIsDownloadsUnlessSet() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        let downloads = try scratch.folder("home/Downloads")
        XCTAssertNil(services.view.value.newWindowFolder)
        let manager = WindowManager(services: services, showsWindows: false)
        manager.restore()
        XCTAssertEqual(manager.controllers.count, 1)
        manager.controllers[0].waitForRows(of: downloads)
    }

    func testAStartFolderThatIsGoneOpensHome() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        // The folder above exists, so the usual way up would end there and not at home.
        services.view.value.newWindowFolder = try scratch.folder("other").appendingPathComponent("gone", isDirectory: true)
        let manager = WindowManager(services: services, showsWindows: false)
        manager.restore()
        let window = manager.controllers[0]
        window.waitForRows(of: services.home)
        XCTAssertTrue(window.model.requestedFolder.isSamePlace(as: services.home))
    }

    func testWithoutAWindowNewWindowsOpenInTheStartFolder() throws {
        let scratch = try Scratch()
        let start = try scratch.folder("start")
        let services = try testServices(scratch)
        services.view.value.newWindowFolder = start
        let manager = WindowManager(services: services, showsWindows: false)
        manager.newStartWindow().waitForRows(of: start)
        manager.controllers[0].close()
        XCTAssertTrue(manager.handleReopen(), "a click on the Dock icon without a window")
        XCTAssertEqual(manager.controllers.count, 1)
        manager.controllers[0].waitForRows(of: start)
    }

    func testTheWindowUsedLastIsSavedAndKeptWhenAllClose() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let services = try testServices(scratch)
        let source = WindowManager(services: services, showsWindows: false)
        let first = source.newWindow(at: a, frame: NSRect(x: 60, y: 80, width: 700, height: 420))
        let second = source.newWindow(at: b, frame: NSRect(x: 100, y: 120, width: 800, height: 500))
        first.waitForRows(of: a)
        second.waitForRows(of: b)
        first.sidebarWidth = 230
        first.onBecomeKey?(first)
        source.saveState()
        XCTAssertEqual(services.windows.value.count, 1)
        let saved = try XCTUnwrap(first.window?.frameDescriptor)
        XCTAssertEqual(services.windows.value.first?.frame, saved)
        XCTAssertEqual(services.windows.value.first?.sidebarWidth, 230)
        second.close()
        first.close()
        XCTAssertTrue(source.controllers.isEmpty)
        services.windows.flush()
        let again = try testServices(scratch)
        XCTAssertEqual(again.windows.value.first?.frame, saved)
        XCTAssertEqual(again.windows.value.first?.sidebarWidth, 230, "the last window closed by hand is still the one used last")
    }

    func testFramesOutsideAllScreensMoveOntoOne() {
        let screens = [NSRect(x: 0, y: 0, width: 1440, height: 900)]
        let inside = NSRect(x: 100, y: 100, width: 800, height: 600)
        XCTAssertEqual(WindowManager.fit(inside, onto: screens), inside)
        let away = NSRect(x: 5000, y: 3000, width: 800, height: 600)
        let moved = WindowManager.fit(away, onto: screens)
        XCTAssertTrue(screens[0].contains(moved))
        XCTAssertEqual(moved.size, away.size)
        let huge = NSRect(x: 5000, y: 3000, width: 4000, height: 3000)
        XCTAssertTrue(screens[0].contains(WindowManager.fit(huge, onto: screens)))
        let edge = NSRect(x: 1430, y: 100, width: 800, height: 600)
        XCTAssertTrue(screens[0].contains(WindowManager.fit(edge, onto: screens)))
        XCTAssertEqual(WindowManager.fit(away, onto: []), away)
    }

    func testSavedWindowSurvivesQuitting() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        manager.newWindow(at: a).waitForRows(of: a)
        manager.newWindow(at: b, frame: NSRect(x: 100, y: 120, width: 800, height: 500)).waitForRows(of: b)
        manager.prepareForQuit()
        for controller in manager.controllers { controller.close() }
        XCTAssertTrue(manager.controllers.isEmpty)
        let again = try testServices(scratch)
        XCTAssertEqual(again.windows.value.map(\.folder.lastPathComponent), ["b"])
    }

    func testPrepareForQuitWritesAllFourStores() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let favorite = try scratch.folder("fav")
        let support = scratch.url.appendingPathComponent("support", isDirectory: true)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        manager.newWindow(at: a).waitForRows(of: a)
        // Large enough that the write in the background takes a while.
        var sorts = FolderSorts()
        for index in 0..<1_500 { sorts.set(SortOrder(key: .size, ascending: false), for: a.appendingPathComponent("f\(index)")) }
        services.sorts.value = sorts
        services.favorites.value = Favorites(folders: [favorite] + (0..<30_000).map { a.appendingPathComponent("fav\($0)") })
        services.view.value.showHidden = true
        manager.prepareForQuit()
        // Nothing is flushed by hand: the files must be there when the app quits.
        func text(_ name: String) -> String {
            (try? String(contentsOf: support.appendingPathComponent(name), encoding: .utf8)) ?? ""
        }
        XCTAssertTrue(text("windows.json").contains("/a"), "windows")
        XCTAssertTrue(text("view.json").contains("true"), "view")
        XCTAssertTrue(text("sorts.json").contains("size"), "sorts")
        XCTAssertTrue(text("favorites.json").contains("fav"), "favorites")
    }

    func testClosingReleasesEverything() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        weak var weakController: BrowserWindowController?
        weak var weakModel: FolderModel?
        weak var weakList: FileListController?
        weak var weakWindow: NSWindow?
        autoreleasepool {
            let controller = manager.newWindow(at: a)
            controller.waitForRows(of: a)
            controller.go(to: scratch.url)
            controller.waitForRows(of: scratch.url)
            controller.enterPath(nil)
            weakController = controller
            weakModel = controller.model
            weakList = controller.list
            weakWindow = controller.window
            controller.close()
        }
        XCTAssertTrue(manager.controllers.isEmpty)
        waitUntil { weakController == nil && weakModel == nil && weakList == nil && weakWindow == nil }
    }

    func testLeaveVolumeSendsWindowsHome() throws {
        let scratch = try Scratch()
        let volume = try scratch.folder("volume")
        let inside = try scratch.folder("volume/deep")
        let other = try scratch.folder("other")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let onVolume = manager.newWindow(at: inside)
        let elsewhere = manager.newWindow(at: other)
        onVolume.waitForRows(of: inside)
        elsewhere.waitForRows(of: other)
        let done = expectation(description: "left the volume")
        var released = false
        Task { @MainActor in
            released = await manager.leaveVolume(volume)
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        XCTAssertTrue(released)
        XCTAssertTrue(onVolume.model.folder.isSamePlace(as: services.home))
        XCTAssertFalse(volume.contains(onVolume.model.requestedFolder))
        XCTAssertTrue(elsewhere.model.folder.isSamePlace(as: other))
    }

    func testLeaveVolumeReportsWindowsThatDoNotLetGo() throws {
        let scratch = try Scratch()
        let volume = try scratch.folder("volume")
        let inside = try scratch.folder("volume/deep")
        var services = try testServices(scratch)
        // Home is on the "volume" too, so the window can never leave it.
        services.home = inside
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: inside)
        window.waitForRows(of: inside)
        let done = expectation(description: "answered")
        var released = true
        Task { @MainActor in
            released = await manager.leaveVolume(volume, limit: 0.2)
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        XCTAssertFalse(released)
    }

    func testDockReopenOpensAWindowOnlyWithoutAnyWindow() throws {
        let scratch = try Scratch()
        let manager = WindowManager(services: try testServices(scratch), showsWindows: false)
        var brought: [BrowserWindowController] = []
        manager.bringBack = { brought.append($0) }
        XCTAssertTrue(manager.handleReopen())
        XCTAssertEqual(manager.controllers.count, 1)
        XCTAssertTrue(brought.isEmpty)
    }

    func testDockReopenBringsBackTheMinimizedWindowUsedLast() throws {
        let scratch = try Scratch()
        let manager = WindowManager(services: try testServices(scratch), showsWindows: false)
        var brought: [BrowserWindowController] = []
        manager.bringBack = { brought.append($0) }
        let first = manager.newWindow(at: try scratch.folder("a"))
        let second = manager.newWindow(at: try scratch.folder("b"))
        let third = manager.newWindow(at: try scratch.folder("c"))
        // Windows that never show count as not on screen, like minimized ones.
        for window in [second, first, third, first] {
            window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        }
        XCTAssertTrue(manager.handleReopen())
        XCTAssertEqual(manager.controllers.count, 3, "no new window")
        XCTAssertTrue(brought.last === first)
        // Closing the window used last: the one before comes back.
        first.close()
        XCTAssertTrue(manager.handleReopen())
        XCTAssertTrue(brought.last === third)
        XCTAssertEqual(manager.controllers.count, 2)
    }

    func testSupportDirectoryFollowsTheEnvironment() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        XCTAssertEqual(
            Services.supportDirectory(environment: [:], home: home).path, "/Users/someone/Library/Application Support/finderchen")
        XCTAssertEqual(Services.supportDirectory(environment: ["FINDERCHEN_SUPPORT_DIR": "/tmp/x"], home: home).path, "/tmp/x")
        XCTAssertEqual(
            Services.supportDirectory(environment: ["FINDERCHEN_SUPPORT_DIR": ""], home: home).path,
            "/Users/someone/Library/Application Support/finderchen")
    }

    func testVolumeContainment() {
        let volume = URL(fileURLWithPath: "/Volumes/Backup", isDirectory: true)
        XCTAssertTrue(volume.contains(URL(fileURLWithPath: "/Volumes/Backup")))
        XCTAssertTrue(volume.contains(URL(fileURLWithPath: "/Volumes/Backup/x/y")))
        XCTAssertFalse(volume.contains(URL(fileURLWithPath: "/Volumes/Backup 2/x")))
        XCTAssertFalse(volume.contains(URL(fileURLWithPath: "/Volumes")))
    }

    /// Who holds a closed window in a test process is the autorelease pool of the test method: AppKit and our code
    /// hand out the controller and the window autoreleased, and a test that spins the run loop itself never drains that
    /// pool (`leaks --traceTree` on a closed controller shows `@autoreleasepool content` as a direct holder). The app
    /// drains one per event, so it lets go. This test keeps all of the app's own holders honest: with the pool drained, a
    /// closed window, its controller and its list are all gone, also after rows, a selection and a Trash job.
    func testClosedWindowIsReleasedOnceThePoolIsDrained() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        try scratch.file("a/x.txt", size: 3)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        weak var controller: BrowserWindowController?
        weak var window: NSWindow?
        weak var list: FileListController?
        autoreleasepool {
            let opened = manager.newWindow(at: folder)
            opened.waitForRows(of: folder)
            opened.list.showSelection(["x.txt"])
            opened.moveToTrash(nil)
            waitUntil { opened.list.statusBar.messageText != nil }
            controller = opened
            window = opened.window
            list = opened.list
            opened.window?.close()
        }
        waitUntil { controller == nil && window == nil && list == nil }
        XCTAssertTrue(manager.controllers.isEmpty)
    }
}
