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
        var checked = 0
        local.onNetworkCheck = { checked += 1 }
        local.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        waitUntil { checked == 1 }
        XCTAssertEqual(local.reloadsRequested, 0)

        services.isNetwork = { _ in true }
        let remote = controller(at: a, services)
        remote.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        waitUntil { remote.reloadsRequested == 1 }
    }

    func testFilterTypedBeforeRowsArriveWinsOverSelection() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        for name in ["x.txt", "y.txt", "z.txt"] { try scratch.file("b/\(name)") }
        let window = controller(at: a, try testServices(scratch))
        window.go(to: b, select: ["y.txt"])
        window.model.filter = "z"
        window.waitForRows(of: b)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(window.model.selection, ["z.txt"])
        XCTAssertEqual(window.list.selectedItems.map(\.name), ["z.txt"])
    }

    func testWindowAtRootCountsAsArrived() throws {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        services.names = DisplayNames(fetch: { _ in "Startvolume" })
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let window = BrowserWindowController(folder: root, select: [], services: services)
        window.waitForRows(of: root)
        waitUntil { window.window?.title == "Startvolume" && window.list.statusBar.freeSpaceText != nil }
        XCTAssertEqual(window.history.current, root)
        // Selection also works at the root once the rows are there.
        let other = BrowserWindowController(folder: root, select: ["System"], services: services)
        other.waitForRows(of: root)
        waitUntil { other.model.selection == ["System"] || !other.model.rows.contains { $0.name == "System" } }
    }

    func testEnteringTheCurrentFolderOrAFileInItClosesTheField() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.file("a/here.txt")
        try scratch.file("a/other.txt")
        let window = controller(at: a, try testServices(scratch))
        window.enterPath(nil)
        window.pathBar.text = a.appendingPathComponent("here.txt").path
        window.pathBar.submit()
        waitUntil { !window.pathBar.isEditing }
        XCTAssertEqual(window.list.selectedItems.map(\.name), ["here.txt"])
        window.enterPath(nil)
        window.pathBar.text = a.path
        window.pathBar.submit()
        waitUntil { !window.pathBar.isEditing }
    }

    // MARK: - Back and Forward presses

    private func visit(_ window: BrowserWindowController, _ folders: [URL]) {
        for folder in folders {
            window.go(to: folder)
            window.waitForRows(of: folder)
        }
    }

    func testQuickBackPressesGoBackTwoSteps() throws {
        let scratch = try Scratch()
        let folders = try ["a", "b", "c", "d"].map { try scratch.folder($0) }
        let window = controller(at: folders[0], try testServices(scratch))
        visit(window, Array(folders.dropFirst()))
        window.goBack(nil)
        window.goBack(nil)
        window.waitForRows(of: folders[1])
        XCTAssertEqual(window.history.current, folders[1])
        XCTAssertEqual(window.history.forwardFolders, [folders[2], folders[3]])
        window.goForward(nil)
        window.goForward(nil)
        window.waitForRows(of: folders[3])
    }

    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        let release = DispatchSemaphore(value: 0)
        func next() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
    }

    func testBackAfterAVisitArrivedInBetweenLooksAgain() throws {
        let scratch = try Scratch()
        let folders = try ["a", "b", "c"].map { try scratch.folder($0) }
        var services = try testServices(scratch)
        let gate = Gate()
        let gone = folders[0].standardizedFileURL.path
        // The old history only knows "a", which is gone; the new one knows "b" first.
        services.folderExists = { url in
            if gate.next() == 1 { gate.release.wait() }
            return url.standardizedFileURL.path != gone
        }
        let window = controller(at: folders[0], services)
        window.go(to: folders[1])
        window.waitForRows(of: folders[1])
        window.go(to: folders[2])
        // Back asks the file system (and waits there) while the visit to c is still running or has just arrived.
        window.goBack(nil)
        window.waitForRows(of: folders[2])
        gate.release.signal()
        // The first answer was made for the old history: back goes to b, not to a.
        window.waitForRows(of: folders[1])
        XCTAssertEqual(window.history.current, folders[1])
    }

    func testBackWhileAVisitIsStillLoadingReturnsToTheShownFolder() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        for number in 0..<300 { try scratch.file(String(format: "a/file %03d.txt", number)) }
        try scratch.file("b/x.txt")
        let window = controller(at: a, try testServices(scratch))
        window.window?.contentView?.layoutSubtreeIfNeeded()
        window.list.scrollY = 900
        window.list.table.selectRowIndexes([40], byExtendingSelection: false)
        let scrolled = window.list.scrollY
        window.go(to: b)
        window.goBack(nil)
        window.waitForRows(of: a)
        waitUntil { window.model.selection == ["file 040.txt"] }
        XCTAssertEqual(window.list.scrollY, scrolled, accuracy: 1)
        XCTAssertEqual(window.history.current, a)
        XCTAssertEqual(window.history.forwardFolders, [b])
        window.goForward(nil)
        window.waitForRows(of: b)
    }

    func testAnUnansweredCheckSkipsTheRestOfTheVolumeAndKeepsTheHistory() throws {
        let scratch = try Scratch()
        let folders = try ["a", "b", "c", "d"].map { try scratch.folder($0) }
        var services = try testServices(scratch)
        services.checkTimeout = 0.3
        let hold = DispatchSemaphore(value: 0)
        let counter = Gate()
        services.folderExists = { _ in
            _ = counter.next()
            _ = hold.wait(timeout: .now() + 5)
            return true
        }
        let window = controller(at: folders[0], services)
        visit(window, Array(folders.dropFirst()))
        let started = Date()
        window.goBack(nil)
        // One timeout, then everything else on the same volume is skipped without asking.
        waitUntil { counter.next() >= 2 }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertEqual(window.history.current, folders[3])
        XCTAssertEqual(window.history.backFolders, [folders[2], folders[1], folders[0]], "nothing is dropped")
        hold.signal()
    }

    func testACheckRunByAnotherWindowIsNotTakenForGone() throws {
        let scratch = try Scratch()
        let folders = try ["a", "b", "c"].map { try scratch.folder($0) }
        var services = try testServices(scratch)
        services.checkTimeout = 5
        let gate = Gate()
        services.folderExists = { _ in
            if gate.next() == 1 { gate.release.wait() }
            return true
        }
        let first = controller(at: folders[0], services)
        let second = controller(at: folders[0], services)
        visit(first, [folders[1], folders[2]])
        visit(second, [folders[1], folders[2]])
        first.goBack(nil)
        let key = "folder:" + folders[1].standardizedFileURL.path
        waitUntil { services.folderChecks.waitingCount(key) == 1 }
        second.goBack(nil)
        waitUntil { services.folderChecks.waitingCount(key) == 2 }
        gate.release.signal()
        first.waitForRows(of: folders[1])
        second.waitForRows(of: folders[1])
    }

    func testFreeSpaceIsSharedAndKeptWhileTheNewOneIsLoading() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        var services = try testServices(scratch)
        let gate = Gate()
        services.freeSpace = { _ in
            if gate.next() == 1 { gate.release.wait() }
            return 7_000_000
        }
        let first = BrowserWindowController(folder: a, select: [], services: services)
        let second = BrowserWindowController(folder: a, select: [], services: services)
        first.waitForRows(of: a)
        second.waitForRows(of: a)
        // Quick reloads while the first lookup still runs: they join it, nobody clears the value.
        first.reloadFolder(nil)
        first.reloadFolder(nil)
        second.reloadFolder(nil)
        gate.release.signal()
        waitUntil { first.list.statusBar.freeSpaceText != nil && second.list.statusBar.freeSpaceText != nil }
        XCTAssertEqual(gate.next(), 2, "one lookup served everybody")
        // The old value stays while a new lookup runs.
        let held = Gate()
        services.freeSpaceLookups = Lookups<Int64?>()
        services.freeSpace = { _ in
            held.release.wait()
            return 8_000_000
        }
        let third = BrowserWindowController(folder: a, select: [], services: services)
        third.waitForRows(of: a)
        held.release.signal()
        waitUntil { third.list.statusBar.freeSpaceText != nil }
        let shown = third.list.statusBar.freeSpaceText
        third.reloadFolder(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(third.list.statusBar.freeSpaceText, shown)
        held.release.signal()
    }

    func testReloadAction() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = controller(at: a, try testServices(scratch))
        window.reloadFolder(nil)
        XCTAssertEqual(window.reloadsRequested, 1)
    }
}
