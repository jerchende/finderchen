import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

@MainActor
final class BrowserWindowTests: XCTestCase {
    private func controller(at folder: URL, select: Set<String> = [], _ services: Services) -> BrowserWindowController {
        let controller = BrowserWindowController(folder: folder, select: select, services: services)
        controller.waitForRows(of: folder)
        return controller
    }

    func testSortIsRememberedPerFolder() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        try scratch.file("a/small.txt", size: 10)
        try scratch.file("a/large.txt", size: 9000)
        try scratch.file("a/middle.txt", size: 500)
        try scratch.file("b/x.txt")
        let window = controller(at: a, try testServices(scratch))
        XCTAssertEqual(window.model.rows.map(\.name), ["large.txt", "middle.txt", "small.txt"])
        window.list.onSort?(.size)
        XCTAssertEqual(window.model.sort, SortOrder(key: .size, ascending: false))
        window.go(to: b)
        window.waitForRows(of: b)
        XCTAssertEqual(window.model.sort, .byName)
        window.goBack(nil)
        window.waitForRows(of: a)
        XCTAssertEqual(window.model.sort, SortOrder(key: .size, ascending: false))
        XCTAssertEqual(window.model.rows.map(\.name), ["large.txt", "middle.txt", "small.txt"])
    }

    func testSortFollowsInOtherWindows() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt", size: 1)
        try scratch.file("a/two.txt", size: 2)
        let manager = WindowManager(services: try testServices(scratch), showsWindows: false)
        let first = manager.newWindow(at: a)
        let second = manager.newWindow(at: a)
        first.waitForRows(of: a)
        second.waitForRows(of: a)
        first.list.onSort?(.size)
        waitUntil { second.model.sort.key == .size && second.model.rows.first?.name == "two.txt" }
    }

    func testUpSelectsLeftFolder() throws {
        let scratch = try Scratch()
        try scratch.folder("a/sub")
        try scratch.folder("a/other")
        let sub = scratch.url.appendingPathComponent("a/sub", isDirectory: true)
        let window = controller(at: sub, try testServices(scratch))
        window.goToEnclosingFolder(nil)
        let parent = scratch.url.appendingPathComponent("a", isDirectory: true)
        window.waitForRows(of: parent)
        waitUntil { window.list.selectedItems.map(\.name) == ["sub"] }
        XCTAssertEqual(window.model.selection, ["sub"])
    }

    func testUpIsDisabledAtRoot() throws {
        let scratch = try Scratch()
        let window = controller(at: try scratch.folder("a"), try testServices(scratch))
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        window.go(to: root)
        window.waitForRows(of: root)
        let item = NSMenuItem(title: "up", action: #selector(BrowserActions.goToEnclosingFolder(_:)), keyEquivalent: "")
        XCTAssertFalse(window.validateMenuItem(item))
    }

    func testBackRestoresSelectionAndScroll() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        for number in 0..<300 { try scratch.file(String(format: "a/file %03d.txt", number)) }
        try scratch.file("b/x.txt")
        let window = controller(at: a, try testServices(scratch))
        window.window?.contentView?.layoutSubtreeIfNeeded()
        window.list.scrollY = 1200
        window.list.table.selectRowIndexes([60, 61], byExtendingSelection: false)
        XCTAssertEqual(window.model.selection, ["file 060.txt", "file 061.txt"])
        let scrolled = window.list.scrollY
        XCTAssertGreaterThan(scrolled, 1000)

        window.go(to: b)
        window.waitForRows(of: b)
        XCTAssertEqual(window.list.scrollY, 0)
        XCTAssertTrue(window.model.selection.isEmpty)

        window.goBack(nil)
        window.waitForRows(of: a)
        waitUntil { window.model.selection == ["file 060.txt", "file 061.txt"] }
        XCTAssertEqual(window.list.selectedItems.map(\.name), ["file 060.txt", "file 061.txt"])
        XCTAssertEqual(window.list.scrollY, scrolled, accuracy: 1)

        window.goForward(nil)
        window.waitForRows(of: b)
        XCTAssertFalse(window.history.canGoForward)
    }

    func testBackAndForwardAreDisabledWithoutHistory() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let window = controller(at: a, try testServices(scratch))
        let back = NSMenuItem(title: "back", action: #selector(BrowserActions.goBack(_:)), keyEquivalent: "")
        let forward = NSMenuItem(title: "forward", action: #selector(BrowserActions.goForward(_:)), keyEquivalent: "")
        XCTAssertFalse(window.validateMenuItem(back))
        XCTAssertFalse(window.validateMenuItem(forward))
        XCTAssertFalse(window.pathBar.canGoBack)
        window.go(to: b)
        window.waitForRows(of: b)
        XCTAssertTrue(window.validateMenuItem(back))
        XCTAssertTrue(window.pathBar.canGoBack)
        XCTAssertFalse(window.validateMenuItem(forward))
        window.goBack(nil)
        window.waitForRows(of: a)
        XCTAssertTrue(window.validateMenuItem(forward))
        XCTAssertTrue(window.pathBar.canGoForward)
        XCTAssertFalse(window.validateMenuItem(back))
    }

    func testFastNavigationKeepsHistory() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let c = try scratch.folder("c")
        try scratch.file("a/one.txt")
        let window = controller(at: a, try testServices(scratch))
        window.go(to: b)
        window.go(to: c)
        window.waitForRows(of: c)
        XCTAssertEqual(window.history.current, c)
        XCTAssertEqual(window.history.backFolders, [a])
        window.goBack(nil)
        window.waitForRows(of: a)
        XCTAssertEqual(window.history.current, a)
        XCTAssertEqual(window.history.forwardFolders, [c])
    }

    func testBackSkipsFoldersThatAreGone() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let c = try scratch.folder("c")
        let window = controller(at: a, try testServices(scratch))
        window.go(to: b)
        window.waitForRows(of: b)
        window.go(to: c)
        window.waitForRows(of: c)
        try FileManager.default.removeItem(at: b)
        window.goBack(nil)
        window.waitForRows(of: a)
        XCTAssertEqual(window.history.current, a)
        XCTAssertEqual(window.history.forwardFolders, [c])
    }

    func testVanishedFolderWhileBrowsing() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let window = controller(at: a, try testServices(scratch))
        window.go(to: b)
        window.waitForRows(of: b)
        try FileManager.default.removeItem(at: b)
        let parent = scratch.url
        waitUntil { window.model.folder.isSamePlace(as: parent) && window.model.state == .loaded }
        XCTAssertEqual(window.history.current, parent)
        XCTAssertEqual(window.window?.representedURL, parent)
        waitUntil { window.pathBar.visibleTitles.last == parent.lastPathComponent }
        // "Back" leads to the folder before, not into the vanished one and not in a loop.
        window.goBack(nil)
        window.waitForRows(of: a)
        XCTAssertEqual(window.history.current, a)
    }

    func testSelectOnGoIsAppliedWhenRowsArrive() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        for name in ["x.txt", "y.txt", "z.txt"] { try scratch.file("b/\(name)") }
        let window = controller(at: a, try testServices(scratch))
        window.go(to: b, select: ["y.txt"])
        window.waitForRows(of: b)
        waitUntil { window.list.selectedItems.map(\.name) == ["y.txt"] }
    }

    func testCopyPath() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/one.txt")
        try scratch.file("a/two.txt")
        let services = try testServices(scratch)
        let window = controller(at: a, services)
        window.copyPath(nil)
        XCTAssertEqual(services.pasteboard.string(forType: .string), a.path)
        window.list.table.selectRowIndexes([0, 1], byExtendingSelection: false)
        window.copyPath(nil)
        XCTAssertEqual(services.pasteboard.string(forType: .string), "\(a.path)/one.txt\n\(a.path)/two.txt")
        XCTAssertNotEqual(NSPasteboard.general.string(forType: .string), "\(a.path)/one.txt\n\(a.path)/two.txt")
    }

    func testOpenFileUsesOpener() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/note.txt")
        try scratch.folder("a/Thing.app")
        let log = OpenerLog()
        let window = controller(at: a, try testServices(scratch, opened: log))
        let note = try XCTUnwrap(window.model.rows.first { $0.name == "note.txt" })
        window.open([note], newWindow: false)
        XCTAssertEqual(log.urls, [a.appendingPathComponent("note.txt")])
        let package = try XCTUnwrap(window.model.rows.first { $0.name == "Thing.app" })
        XCTAssertEqual(package.kind, .package)
        window.open([package], newWindow: false)
        XCTAssertEqual(log.urls.last?.path, a.appendingPathComponent("Thing.app").path)
        XCTAssertTrue(window.model.folder.isSamePlace(as: a))
    }

    func testOpenSymlinkToFolderNavigates() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let target = try scratch.folder("target")
        try scratch.file("target/inside.txt")
        let link = a.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let log = OpenerLog()
        let window = controller(at: a, try testServices(scratch, opened: log))
        let item = try XCTUnwrap(window.model.rows.first { $0.name == "link" })
        XCTAssertEqual(item.kind, .folder)
        window.open([item], newWindow: false)
        waitUntil { window.model.folder.isSamePlace(as: link) && window.model.state == .loaded }
        XCTAssertEqual(window.model.rows.map(\.name), ["inside.txt"])
        XCTAssertTrue(log.urls.isEmpty)
    }

    func testSeveralFoldersOpenInNewWindowsUpToTen() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        for number in 0..<12 { try scratch.folder("a/dir \(number)") }
        try scratch.file("a/note.txt")
        let log = OpenerLog()
        let window = controller(at: a, try testServices(scratch, opened: log))
        var opened: [URL] = []
        window.onOpenInNewWindow = { opened.append($0) }
        window.open(window.model.rows, newWindow: false)
        XCTAssertEqual(opened.count, 10)
        XCTAssertEqual(log.urls, [a.appendingPathComponent("note.txt")])
        XCTAssertTrue(window.model.folder.isSamePlace(as: a))
        opened = []
        window.open([window.model.rows[0]], newWindow: true)
        XCTAssertEqual(opened, [a.appendingPathComponent("dir 0", isDirectory: true)])
    }

    func testTitleAndFreeSpace() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = controller(at: a, try testServices(scratch))
        waitUntil { window.window?.title == "a" }
        XCTAssertEqual(window.window?.representedURL, a)
        waitUntil { window.list.statusBar.freeSpaceText != nil }
        XCTAssertEqual(window.window?.minSize, NSSize(width: 560, height: 320))
    }

    func testHiddenFilesAreOneSettingForAllWindows() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/.secret")
        try scratch.file("a/visible.txt")
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let first = manager.newWindow(at: a)
        let second = manager.newWindow(at: a)
        first.waitForRows(of: a)
        second.waitForRows(of: a)
        XCTAssertEqual(second.model.rows.map(\.name), ["visible.txt"])
        let item = NSMenuItem(title: "hidden", action: #selector(BrowserActions.toggleHiddenFiles(_:)), keyEquivalent: "")
        XCTAssertTrue(first.validateMenuItem(item))
        XCTAssertEqual(item.state, .off)
        first.toggleHiddenFiles(nil)
        XCTAssertEqual(item.state, .off)
        XCTAssertTrue(first.validateMenuItem(item))
        XCTAssertEqual(item.state, .on)
        waitUntil { second.model.rows.map(\.name) == [".secret", "visible.txt"] }
        XCTAssertTrue(services.view.value.showHidden)
    }

    func testNetworkFoldersAreReadAgainWhenTheWindowBecomesKey() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        var services = try testServices(scratch)
        services.isNetwork = { _ in false }
        let local = controller(at: a, services)
        local.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(local.reloadsRequested, 0)

        services.isNetwork = { _ in true }
        let remote = controller(at: a, services)
        remote.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        waitUntil { remote.reloadsRequested == 1 }
    }

    func testReloadAction() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = controller(at: a, try testServices(scratch))
        window.reloadFolder(nil)
        XCTAssertEqual(window.reloadsRequested, 1)
    }
}
