import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Voluntarily slow or blocked file system calls, released by the test.
final class Gate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func open(times: Int = 1) { for _ in 0..<times { semaphore.signal() } }
}

/// Stands in for the system's eject: records what it was asked and what the windows showed then.
@MainActor
final class EjectRecorder {
    var ejected: [Volume] = []
    var foldersAtCall: [URL] = []
    var failure: Error?
    var folder: () -> [URL] = { [] }
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var holds = false

    func eject(_ volume: Volume) async throws {
        ejected.append(volume)
        foldersAtCall = folder()
        if holds { await withCheckedContinuation { waiting.append($0) } }
        if let failure { throw failure }
    }

    func release() {
        holds = false
        for continuation in waiting { continuation.resume() }
        waiting.removeAll()
    }
}

/// A list of volumes the test can change while the source asks for it.
final class VolumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Volume]
    init(_ volumes: [Volume]) { stored = volumes }
    var value: [Volume] {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

@MainActor
final class SidebarFixture {
    let scratch: Scratch
    var services: Services
    let source: SidebarSource
    let controller: SidebarController
    let window: NSWindow
    var opened: [(URL, Bool)] = []
    var ejectRequests: [Volume] = []
    let box: VolumeBox

    init(favorites: [URL], volumes: [Volume] = [], existing: Scratch? = nil) throws {
        _ = NSApplication.shared
        scratch = try existing ?? Scratch()
        services = try testServices(scratch)
        services.favorites.value = Favorites(folders: favorites)
        let list = volumes
        box = VolumeBox(volumes)
        let box = box
        services.volumes = { box.value }
        source = SidebarSource(services: services, observeSystem: false)
        controller = SidebarController(source: source)
        // Not deferred: on macOS 26 a button does not track the mouse in a window that does not exist yet.
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        controller.view.frame = NSRect(x: 0, y: 0, width: 220, height: 400)
        controller.onOpen = { [unowned self] in opened.append(($0, $1)) }
        controller.onEject = { [unowned self] in ejectRequests.append($0) }
        waitUntil { self.source.volumes == list && self.controller.rowInfos.count == 2 + favorites.count + list.count }
        controller.view.layoutSubtreeIfNeeded()
    }

    var titles: [String] { controller.rowInfos.map(\.title) }

    func row(_ title: String) -> Int { titles.firstIndex(of: title) ?? -1 }

    /// Waits until the source lists exactly `volumes`.
    func setVolumes(_ volumes: [Volume]) {
        box.value = volumes
        source.refreshVolumes()
        waitUntil { self.source.volumes == volumes }
    }

    func point(row: Int) -> NSPoint {
        let rect = controller.table.rect(ofRow: row)
        return controller.table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
    }

    func event(_ type: NSEvent.EventType, at point: NSPoint, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    /// A click with the mouse: down on `row`, up on `releaseOn` (default the same row).
    func click(row: Int, releaseOn: Int? = nil, flags: NSEvent.ModifierFlags = []) throws {
        controller.table.releasePoint = { [self] in point(row: releaseOn ?? row) }
        NSApp.postEvent(try event(.leftMouseUp, at: point(row: row), flags: flags), atStart: false)
        controller.table.mouseDown(with: try event(.leftMouseDown, at: point(row: row), flags: flags))
    }

    /// A click on the eject symbol of `row`.
    func clickEject(row: Int) throws {
        let button = try XCTUnwrap(controller.ejectButton(row: row))
        controller.table.layoutSubtreeIfNeeded()
        let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let hit = window.contentView?.superview?.hitTest(center)
        XCTAssertTrue(hit === button, "something else takes the click: \(String(describing: hit))")
        // The button tracks the mouse until the release, which is queued first.
        NSApp.postEvent(try event(.leftMouseUp, at: center), atStart: false)
        button.mouseDown(with: try event(.leftMouseDown, at: center))
    }

    func volume(_ name: String, ejectable: Bool = true, network: Bool = false, device: String? = "disk9", free: Int64? = 5_000_000_000) throws -> Volume {
        Volume(
            url: try scratch.folder("vol-\(name)"), name: name, isEjectable: ejectable, isNetwork: network, freeBytes: free,
            deviceID: network ? nil : device, identity: "uuid:\(name)")
    }
}

@MainActor
final class SidebarTests: XCTestCase {
    private func fixture(_ folderNames: [String] = ["Alpha", "Beta", "Gamma"], volumes: (Scratch) throws -> [Volume] = { _ in [] }) throws
        -> SidebarFixture
    {
        let scratch = try Scratch()
        let folders = try folderNames.map { try scratch.folder("fav/\($0)") }
        return try SidebarFixture(favorites: folders, volumes: try volumes(scratch), existing: scratch)
    }

    private func device(_ scratch: Scratch, _ name: String, ejectable: Bool, network: Bool = false, device: String? = "disk9") throws -> Volume {
        Volume(
            url: try scratch.folder("vol-\(name)"), name: name, isEjectable: ejectable, isNetwork: network, freeBytes: 5_000_000_000,
            deviceID: network ? nil : device, identity: "uuid:\(name)")
    }

    // MARK: - Content

    func testShowsFavoritesAndVolumes() throws {
        let f = try fixture(volumes: { [try self.device($0, "Startvolume", ejectable: false, device: "disk0"), try self.device($0, "Extern", ejectable: true)] })
        XCTAssertEqual(f.titles, ["Favoriten", "Alpha", "Beta", "Gamma", "Geräte", "Startvolume", "Extern"])
        XCTAssertEqual(f.controller.rowInfos.filter(\.isHeader).count, 2)
        XCTAssertEqual(f.controller.rowInfos[5].tooltip, "5,0 GB frei")
    }

    func testEjectControlOnlyForEjectableVolumes() throws {
        let f = try fixture(volumes: { [try self.device($0, "Startvolume", ejectable: false, device: "disk0"), try self.device($0, "Extern", ejectable: true)] })
        let fixed = try XCTUnwrap(f.controller.ejectControl(row: f.row("Startvolume")))
        XCTAssertFalse(fixed.isVisible)
        let external = try XCTUnwrap(f.controller.ejectControl(row: f.row("Extern")))
        XCTAssertTrue(external.isVisible)
        XCTAssertEqual(external.label, "Extern auswerfen")
        f.controller.pressEject(row: f.row("Extern"))
        XCTAssertEqual(f.ejectRequests.map(\.name), ["Extern"])
    }

    func testClickOpensAndCommandClickOpensInNewWindow() throws {
        let f = try fixture()
        f.controller.activate(row: f.row("Beta"), newWindow: false)
        f.controller.activate(row: f.row("Gamma"), newWindow: true)
        f.controller.activate(row: f.row("Favoriten"), newWindow: false)
        XCTAssertEqual(f.opened.map(\.0.lastPathComponent), ["Beta", "Gamma"])
        XCTAssertEqual(f.opened.map(\.1), [false, true])
    }

    func testMissingFavoriteIsDimmedAndDoesNotOpen() throws {
        let scratch = try Scratch()
        let present = try scratch.folder("fav/Alpha")
        let missing = scratch.url.appendingPathComponent("fav/Weg", isDirectory: true)
        let f = try SidebarFixture(favorites: [present, missing], existing: scratch)
        waitUntil { f.controller.rowInfos[2].isDimmed }
        XCTAssertFalse(f.controller.rowInfos[1].isDimmed)
        XCTAssertEqual(f.controller.rowInfos[2].tooltip, "Ordner nicht gefunden")
        f.controller.activate(row: 2, newWindow: false)
        XCTAssertTrue(f.opened.isEmpty)
        XCTAssertEqual(f.controller.menu(forRow: 2)?.items.first?.isEnabled, false)

        // The folder is back: normal again after the next refresh.
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        f.source.refresh()
        waitUntil { !f.controller.rowInfos[2].isDimmed }
        XCTAssertNil(f.controller.rowInfos[2].tooltip)
        f.controller.activate(row: 2, newWindow: false)
        XCTAssertEqual(f.opened.count, 1)
    }

    func testHungFavoriteDoesNotBlockTheOthers() throws {
        let scratch = try Scratch()
        let hung = try scratch.folder("fav/Haengt")
        let gone = scratch.url.appendingPathComponent("fav/Weg", isDirectory: true)
        let gate = Gate()
        var services = try testServices(scratch)
        services.favorites.value = Favorites(folders: [hung, gone])
        services.folderExists = { url in
            if url.lastPathComponent == "Haengt" { gate.wait() }
            return FileManager.default.fileExists(atPath: url.path)
        }
        let source = SidebarSource(services: services, observeSystem: false)
        defer { gate.open(times: 2) }
        waitUntil { source.favorites.last?.exists == false }
        XCTAssertEqual(source.favorites.first?.exists, true, "unknown counts as present")
    }

    // MARK: - Dropping

    func testDropFolderAddsFavorite() throws {
        let f = try fixture(["Alpha", "Beta"])
        let folder = try f.scratch.folder("neu/Ordner")
        var done = false
        XCTAssertTrue(f.controller.acceptDrop(.urls([folder]), row: 2) { done = true })
        waitUntil { done }
        XCTAssertEqual(f.titles, ["Favoriten", "Alpha", "Ordner", "Beta", "Geräte"])
        XCTAssertEqual(f.services.favorites.value.folders.map(\.lastPathComponent), ["Alpha", "Ordner", "Beta"])
        // Dropping touched nothing on disk.
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testDropSeveralFoldersKeepsTheirOrder() throws {
        let f = try fixture(["Alpha"])
        let one = try f.scratch.folder("neu/Eins")
        let two = try f.scratch.folder("neu/Zwei")
        var done = false
        f.controller.acceptDrop(.urls([one, two]), row: 1) { done = true }
        waitUntil { done }
        XCTAssertEqual(f.titles, ["Favoriten", "Eins", "Zwei", "Alpha", "Geräte"])
    }

    func testDropRefusesFilesAndPackages() throws {
        let f = try fixture(["Alpha"])
        let file = try f.scratch.file("neu/Datei.txt")
        let package = try f.scratch.folder("neu/Programm.app")
        let missing = f.scratch.url.appendingPathComponent("neu/nichts", isDirectory: true)
        var done = false
        f.controller.acceptDrop(.urls([file, package, missing]), row: 1) { done = true }
        waitUntil { done }
        XCTAssertEqual(f.titles, ["Favoriten", "Alpha", "Geräte"])
    }

    func testDroppedItemThatCannotBeCheckedInTimeIsReportedAsNotResponding() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("neu/Haengt")
        var services = try testServices(scratch)
        let gate = Gate()
        services.isDroppableFolder = { _ in
            gate.wait()
            return true
        }
        services.checkTimeout = 0.05
        let source = SidebarSource(services: services, observeSystem: false)
        let controller = SidebarController(source: source)
        _ = controller.view
        defer { gate.open() }
        var timedOut: Bool?
        controller.onRefusedDrop = { timedOut = $0 }
        var done = false
        controller.acceptDrop(.urls([folder]), row: 1) { done = true }
        waitUntil { done }
        XCTAssertEqual(timedOut, true)
        XCTAssertTrue(source.favorites.isEmpty)
        XCTAssertEqual(Strings.driveNotResponding, "Das Laufwerk antwortet nicht.")
    }

    func testDropOfExistingFolderMovesIt() throws {
        let f = try fixture(["Alpha", "Beta", "Gamma"])
        let gamma = f.services.favorites.value.folders[2]
        var done = false
        f.controller.acceptDrop(.urls([gamma]), row: 1) { done = true }
        waitUntil { done }
        XCTAssertEqual(f.services.favorites.value.folders.map(\.lastPathComponent), ["Gamma", "Alpha", "Beta"])
        // A folder moved down: the position counts before the removal, so above Gamma (row 3)
        // is "after Beta".
        done = false
        let alpha = f.services.favorites.value.folders[1]
        f.controller.acceptDrop(.urls([alpha]), row: 4) { done = true }
        waitUntil { done }
        XCTAssertEqual(f.services.favorites.value.folders.map(\.lastPathComponent), ["Gamma", "Beta", "Alpha"])
    }

    func testFolderDraggedFromTheListCanBeLinkedIntoTheFavoritesButNeverCopiedOrMoved() throws {
        let f = try fixture(["Alpha", "Beta"])
        let urls = SidebarController.DropPayload.urls([f.scratch.url])
        XCTAssertTrue(FileListController.localDragMask.contains(.link))
        let operation = f.controller.dropOperation(
            for: urls, row: 2, operation: .above, sourceMask: FileListController.localDragMask)
        XCTAssertEqual(operation, .link)
    }

    func testDropOperationsNeverMoveOrCopyAndRefuseDevicesAndRows() throws {
        let f = try fixture(["Alpha", "Beta"], volumes: { [try self.device($0, "Extern", ejectable: true)] })
        let urls = SidebarController.DropPayload.urls([f.scratch.url])
        let all: NSDragOperation = [.copy, .link, .generic, .move, .delete]
        let c = f.controller
        XCTAssertEqual(c.dropOperation(for: urls, row: 2, operation: .above, sourceMask: all), .link)
        XCTAssertEqual(c.dropOperation(for: urls, row: 1, operation: .above, sourceMask: all), .link)
        XCTAssertEqual(c.dropOperation(for: urls, row: 3, operation: .above, sourceMask: all), .link, "end of the favorites")
        XCTAssertEqual(c.dropOperation(for: urls, row: 2, operation: .above, sourceMask: [.generic]), .generic)
        XCTAssertEqual(c.dropOperation(for: urls, row: 2, operation: .above, sourceMask: [.copy, .move]), [])
        XCTAssertEqual(c.dropOperation(for: urls, row: 2, operation: .on, sourceMask: all), [], "onto a row")
        XCTAssertEqual(c.dropOperation(for: urls, row: 0, operation: .above, sourceMask: all), [], "above the header")
        XCTAssertEqual(c.dropOperation(for: urls, row: 5, operation: .above, sourceMask: all), [], "between devices")
        XCTAssertEqual(c.dropOperation(for: urls, row: 6, operation: .above, sourceMask: all), [], "after the devices")
        XCTAssertEqual(c.dropOperation(for: .favorite(f.services.favorites.value.folders[0]), row: 2, operation: .above, sourceMask: all), .generic)
        XCTAssertEqual(c.dropOperation(for: .favorite(f.scratch.url), row: 2, operation: .above, sourceMask: all), [], "not one of ours")
        XCTAssertFalse(c.acceptDrop(urls, row: 4))
        XCTAssertFalse(c.acceptDrop(urls, row: 0))
    }

    // MARK: - A list that changes under the mouse

    private func two(_ scratch: Scratch) throws -> [Volume] {
        [try device(scratch, "Eins", ejectable: true, device: "disk1"), try device(scratch, "Zwei", ejectable: true, device: "disk2")]
    }

    func testClickActsOnTheEntryThatWasPressedWhenTheVolumesSwapPlaces() throws {
        let scratch = try Scratch()
        let pair = try two(scratch)
        let f = try SidebarFixture(favorites: [], volumes: pair, existing: scratch)
        let eins = f.row("Eins")
        f.controller.pressHook = { f.setVolumes(pair.reversed()) }
        try f.click(row: eins)
        XCTAssertEqual(f.opened.map(\.0), [pair[0].url], "the one pressed, not the one that moved under the pointer")
        // Caught up afterwards.
        XCTAssertEqual(f.titles, ["Favoriten", "Geräte", "Zwei", "Eins"])
    }

    func testClickDoesNothingWhenThePressedVolumeIsGone() throws {
        let scratch = try Scratch()
        let pair = try two(scratch)
        let f = try SidebarFixture(favorites: [], volumes: pair, existing: scratch)
        f.controller.pressHook = { f.setVolumes([pair[1]]) }
        try f.click(row: f.row("Eins"))
        XCTAssertTrue(f.opened.isEmpty)
        XCTAssertEqual(f.titles, ["Favoriten", "Geräte", "Zwei"])
    }

    func testClickReleasedOnAnotherRowDoesNothing() throws {
        let f = try fixture(["Alpha", "Beta"])
        try f.click(row: 1, releaseOn: 2)
        XCTAssertTrue(f.opened.isEmpty)
        try f.click(row: 1)
        XCTAssertEqual(f.opened.map(\.0.lastPathComponent), ["Alpha"])
    }

    func testClickOnTheEjectSymbolEjects() throws {
        let scratch = try Scratch()
        let f = try SidebarFixture(favorites: [], volumes: try two(scratch), existing: scratch)
        try f.clickEject(row: f.row("Eins"))
        XCTAssertEqual(f.ejectRequests.map(\.name), ["Eins"])
        XCTAssertTrue(f.opened.isEmpty, "the symbol does not open the volume")
    }

    func testEjectSymbolActsOnTheVolumeThatWasPressedWhenTheVolumesSwapPlaces() throws {
        let scratch = try Scratch()
        let pair = try two(scratch)
        let f = try SidebarFixture(favorites: [], volumes: pair, existing: scratch)
        let row = f.row("Eins")
        f.controller.pressHook = { f.setVolumes(pair.reversed()) }
        try f.clickEject(row: row)
        XCTAssertEqual(f.ejectRequests.map(\.name), ["Eins"])
        XCTAssertEqual(f.titles, ["Favoriten", "Geräte", "Zwei", "Eins"])
    }

    func testEjectSymbolDoesNothingWhenItsVolumeIsGone() throws {
        let scratch = try Scratch()
        let pair = try two(scratch)
        let f = try SidebarFixture(favorites: [], volumes: pair, existing: scratch)
        let row = f.row("Eins")
        f.controller.pressHook = { f.setVolumes([pair[1]]) }
        try f.clickEject(row: row)
        XCTAssertTrue(f.ejectRequests.isEmpty)
    }

    func testMenuActionsNeedTheirVolumeToBeStillThere() throws {
        let scratch = try Scratch()
        let pair = try two(scratch)
        let f = try SidebarFixture(favorites: [], volumes: pair, existing: scratch)
        let menu = try XCTUnwrap(f.controller.menu(forRow: f.row("Eins")))
        f.setVolumes([pair[1]])
        for item in menu.items where !item.isSeparatorItem { _ = item.target?.perform(item.action, with: item) }
        XCTAssertTrue(f.opened.isEmpty)
        XCTAssertTrue(f.ejectRequests.isEmpty)
    }

    func testEjectSymbolIsLabelledForVoiceOverWhileBusy() throws {
        let scratch = try Scratch()
        let f = try SidebarFixture(favorites: [], volumes: [try device(scratch, "Eins", ejectable: true)], existing: scratch)
        XCTAssertEqual(Strings.ejectingVolume("Eins"), "Eins wird ausgeworfen")
        XCTAssertEqual(f.controller.ejectControl(row: f.row("Eins"))?.label, "Eins auswerfen")
    }

    // MARK: - The highlight after a press

    func testHighlightComesBackAfterClicksThatDoNotNavigate() throws {
        let f = try fixture(["Alpha", "Beta", "Gamma"])
        let folders = f.services.favorites.value.folders
        f.controller.show(current: folders[0])
        XCTAssertEqual(f.controller.highlightedTitle, "Alpha")

        // Command click: opens elsewhere, the highlight stays on the current folder.
        try f.click(row: f.row("Beta"), flags: .command)
        XCTAssertEqual(f.opened.last?.1, true)
        XCTAssertEqual(f.controller.highlightedTitle, "Alpha")

        // Released on another row: nothing opens, the highlight stays.
        let before = f.opened.count
        try f.click(row: f.row("Beta"), releaseOn: f.row("Gamma"))
        XCTAssertEqual(f.opened.count, before)
        XCTAssertEqual(f.controller.highlightedTitle, "Alpha")

        // A click whose target did not navigate (the owner refused it): still on the current folder.
        try f.click(row: f.row("Gamma"))
        XCTAssertEqual(f.opened.count, before + 1)
        XCTAssertEqual(f.controller.highlightedTitle, "Alpha")
    }

    func testShowCurrentDuringAPressIsNotLost() throws {
        let f = try fixture(["Alpha", "Beta"])
        let folders = f.services.favorites.value.folders
        f.controller.show(current: folders[0])
        f.controller.pressHook = { f.controller.show(current: folders[1]) }
        try f.click(row: f.row("Alpha"), releaseOn: f.row("Beta"))
        XCTAssertEqual(f.controller.highlightedTitle, "Beta")
        XCTAssertTrue(f.opened.isEmpty)
    }

    // MARK: - Reordering and menu

    func testReorder() throws {
        let f = try fixture(["Alpha", "Beta", "Gamma"])
        let folders = f.services.favorites.value.folders
        let (alpha, beta, gamma) = (folders[0], folders[1], folders[2])
        // Alpha above Gamma's row: the target row counts before the removal.
        XCTAssertTrue(f.controller.acceptDrop(.favorite(alpha), row: 3))
        XCTAssertEqual(f.titles, ["Favoriten", "Beta", "Alpha", "Gamma", "Geräte"])
        XCTAssertTrue(f.controller.acceptDrop(.favorite(gamma), row: 1))
        XCTAssertEqual(f.titles, ["Favoriten", "Gamma", "Beta", "Alpha", "Geräte"])
        XCTAssertTrue(f.controller.acceptDrop(.favorite(gamma), row: 4))
        XCTAssertEqual(f.titles, ["Favoriten", "Beta", "Alpha", "Gamma", "Geräte"], "to the very end")
        XCTAssertTrue(f.controller.acceptDrop(.favorite(alpha), row: 3), "onto itself: no change")
        XCTAssertEqual(f.titles, ["Favoriten", "Beta", "Alpha", "Gamma", "Geräte"])
        XCTAssertEqual(f.services.favorites.value.folders.map(\.lastPathComponent), ["Beta", "Alpha", "Gamma"])
        // A favorite that was removed meanwhile is not brought back or mixed up with another one.
        f.source.removeFavorite(beta)
        XCTAssertTrue(f.controller.acceptDrop(.favorite(beta), row: 1))
        XCTAssertEqual(f.titles, ["Favoriten", "Alpha", "Gamma", "Geräte"])
    }

    func testDropPositionFollowsItsNeighbourWhenTheListChanges() throws {
        let f = try fixture(["Alpha", "Beta", "Gamma"])
        let folders = f.services.favorites.value.folders
        let neu = try f.scratch.folder("neu/Neu")
        var done = false
        // Dropped above Beta (row 2), but Alpha disappears before the check is through.
        f.controller.acceptDrop(.urls([neu]), row: 2) { done = true }
        f.source.removeFavorite(folders[0])
        waitUntil { done }
        XCTAssertEqual(f.services.favorites.value.folders.map(\.lastPathComponent), ["Neu", "Beta", "Gamma"])
    }

    func testDroppedFileIsRefusedWithAMessage() throws {
        let f = try fixture(["Alpha"])
        let file = try f.scratch.file("neu/Datei.txt")
        var refused = 0
        var timedOut = true
        f.controller.onRefusedDrop = {
            refused += 1
            timedOut = $0
        }
        var done = false
        f.controller.acceptDrop(.urls([file]), row: 1) { done = true }
        waitUntil { done }
        XCTAssertEqual(refused, 1)
        XCTAssertFalse(timedOut)
        XCTAssertEqual(f.titles, ["Favoriten", "Alpha", "Geräte"])
        XCTAssertEqual(Strings.onlyFolders, "Nur Ordner können Favoriten sein.")
    }

    func testRemoveFromMenu() throws {
        let f = try fixture(["Alpha", "Beta"])
        let folder = f.services.favorites.value.folders[0]
        let menu = try XCTUnwrap(f.controller.menu(forRow: f.row("Alpha")))
        XCTAssertEqual(menu.items.map(\.title), ["Öffnen", "In neuem Fenster öffnen", "", "Aus Favoriten entfernen"])
        let remove = try XCTUnwrap(menu.items.last)
        _ = remove.target?.perform(remove.action, with: remove)
        XCTAssertEqual(f.titles, ["Favoriten", "Beta", "Geräte"])
        XCTAssertEqual(f.services.favorites.value.folders.map(\.lastPathComponent), ["Beta"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "the folder itself stays")
    }

    func testDeviceMenu() throws {
        let f = try fixture([], volumes: { [try self.device($0, "Startvolume", ejectable: false, device: "disk0"), try self.device($0, "Extern", ejectable: true)] })
        XCTAssertEqual(f.controller.menu(forRow: f.row("Startvolume"))?.items.map(\.title), ["Öffnen", "In neuem Fenster öffnen"])
        let menu = try XCTUnwrap(f.controller.menu(forRow: f.row("Extern")))
        XCTAssertEqual(menu.items.map(\.title), ["Öffnen", "In neuem Fenster öffnen", "", "Auswerfen"])
        let eject = try XCTUnwrap(menu.items.last)
        _ = eject.target?.perform(eject.action, with: eject)
        XCTAssertEqual(f.ejectRequests.map(\.name), ["Extern"])
        XCTAssertNil(f.controller.menu(forRow: f.row("Geräte")))
    }

    // MARK: - Highlight

    func testCurrentFolderIsHighlighted() throws {
        let f = try fixture(["Alpha", "Beta"], volumes: { [try self.device($0, "Extern", ejectable: true)] })
        let alpha = f.services.favorites.value.folders[0]
        f.controller.show(current: alpha)
        XCTAssertEqual(f.controller.highlightedTitle, "Alpha")
        f.controller.show(current: alpha.appendingPathComponent("unter", isDirectory: true))
        XCTAssertNil(f.controller.highlightedTitle, "a subfolder highlights nothing")
        f.controller.show(current: f.source.volumes[0].url)
        XCTAssertEqual(f.controller.highlightedTitle, "Extern")
        f.controller.show(current: f.source.volumes[0].url.appendingPathComponent("unter", isDirectory: true))
        XCTAssertNil(f.controller.highlightedTitle, "a folder on a device does not highlight the device")
        XCTAssertTrue(f.opened.isEmpty, "highlighting never navigates")
    }

    func testFavoriteWinsOverDeviceForTheSameFolder() throws {
        let scratch = try Scratch()
        let volume = try device(scratch, "Extern", ejectable: true)
        let f = try SidebarFixture(favorites: [volume.url], volumes: [volume], existing: scratch)
        f.controller.show(current: volume.url)
        XCTAssertEqual(f.controller.table.selectedRow, 1)
        XCTAssertTrue(f.opened.isEmpty)
    }

    func testHighlightFollowsFavoritesChanges() throws {
        let f = try fixture(["Alpha", "Beta"])
        let beta = f.services.favorites.value.folders[1]
        f.controller.show(current: beta)
        XCTAssertEqual(f.controller.highlightedTitle, "Beta")
        f.controller.acceptDrop(.favorite(beta), row: 1)
        XCTAssertEqual(f.controller.highlightedTitle, "Beta")
        XCTAssertEqual(f.controller.table.selectedRow, 1)
        XCTAssertTrue(f.opened.isEmpty)
    }

    // MARK: - Shared source

    func testVolumeQueryRunsOnlyOnceAtATime() throws {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let gate = Gate()
        let counter = Counter()
        services.volumes = {
            counter.increment()
            gate.wait()
            return []
        }
        let source = SidebarSource(services: services, observeSystem: false)
        waitUntil { counter.value == 1 }
        for _ in 0..<5 { source.refreshVolumes() }
        // `refreshVolumes` decides on the main thread at once, so for the right behaviour the count is final here.
        // A second query by mistake would start on another thread with no sign to wait for; this pause can only
        // make the test miss that on a slow machine, never fail it.
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(counter.value, 1, "a hung query is never joined by a second one")
        gate.open(times: 2)
        waitUntil { counter.value == 2 }
        // Over when nothing runs and nothing waits to run again.
        waitUntil { !source.isQueryingVolumesForTests }
        XCTAssertEqual(counter.value, 2, "the five requests ran once more, together")
    }

    func testMountNotificationsRefreshVolumes() throws {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let counter = Counter()
        services.volumes = {
            counter.increment()
            return []
        }
        let source = SidebarSource(services: services, observeSystem: true)
        waitUntil { counter.value == 1 }
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            let before = counter.value
            NSWorkspace.shared.notificationCenter.post(name: name, object: NSWorkspace.shared)
            waitUntil { counter.value > before }
        }
        let before = counter.value
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        waitUntil { counter.value > before }
        withExtendedLifetime(source) {}
    }

    func testSourceKeepsNoClosedSidebarAlive() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        let source = SidebarSource(services: services, observeSystem: false)
        weak var weakController: SidebarController?
        autoreleasepool {
            let controller = SidebarController(source: source)
            weakController = controller
            XCTAssertEqual(source.observerCount, 1)
        }
        XCTAssertNil(weakController)
        XCTAssertEqual(source.observerCount, 0)
    }

    func testClosedWindowsAreNotKeptAliveByTheSharedSource() throws {
        let scratch = try Scratch()
        let manager = WindowManager(services: try testServices(scratch), showsWindows: false)
        weak var weakWindow: BrowserWindowController?
        weak var weakSidebar: SidebarController?
        try autoreleasepool {
            let window = manager.newWindow(at: try scratch.folder("a"))
            window.waitForRows(of: scratch.url.appendingPathComponent("a"))
            weakWindow = window
            weakSidebar = window.sidebar
            XCTAssertEqual(manager.sidebar.observerCount, 1)
            window.window?.close()
        }
        waitUntil { weakWindow == nil && weakSidebar == nil }
        XCTAssertEqual(manager.sidebar.observerCount, 0)
    }

    // MARK: - Width

    func testRestoredWindowOfAnotherSizeKeepsItsSidebarWidth() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        let source = WindowManager(services: services, showsWindows: false)
        let window = source.newWindow(at: try scratch.folder("a"), frame: NSRect(x: 60, y: 80, width: 700, height: 420))
        window.sidebarWidth = 250
        source.saveState()
        XCTAssertEqual(services.windows.value.first?.sidebarWidth, 250)
        XCTAssertNotEqual(services.windows.value.first?.frame, "")

        let again = WindowManager(services: services, showsWindows: false)
        again.restore()
        let restored = try XCTUnwrap(again.controllers.first)
        restored.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNotEqual(restored.window?.frame.width, BrowserWindowController.defaultSize.width, "a different size came back")
        XCTAssertEqual(restored.sidebarWidth, 250)
    }

    /// AppKit sizes the column while the window is still being built, and from the second window on
    /// it then stayed at 85 points, whatever the width of the sidebar.
    func testRowsFillTheSidebarInEveryWindowAtEveryWidth() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        services.favorites.value = Favorites(folders: [try scratch.folder("fav/Muster")])
        let manager = WindowManager(services: services, showsWindows: false)
        for number in 1...3 {
            let window = manager.newWindow(at: try scratch.folder("a"))
            for width in [200.0, 320, 140, 240] {
                window.sidebarWidth = width
                window.window?.contentView?.layoutSubtreeIfNeeded()
                let table = window.sidebar.table
                let cell = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true))
                let frame = cell.convert(cell.bounds, to: table)
                XCTAssertEqual(table.bounds.width, width, "window \(number)")
                XCTAssertEqual(width - frame.maxX, frame.minX, accuracy: 1, "window \(number) at \(width): same margin on both sides")
            }
        }
    }

    func testSidebarWidthIsStandardResizableAndSaved() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let first = manager.newWindow(at: try scratch.folder("a"))
        first.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(first.sidebarWidth, 200)
        first.sidebarWidth = 260
        XCTAssertEqual(first.sidebarWidth, 260)
        first.sidebarWidth = 10
        XCTAssertEqual(first.sidebarWidth, 140)
        first.sidebarWidth = 900
        XCTAssertEqual(first.sidebarWidth, 320)
        first.sidebarWidth = 240
        manager.saveState()
        XCTAssertEqual(services.windows.value.first?.sidebarWidth, 240)

        let again = WindowManager(services: services, showsWindows: false)
        again.restore()
        again.controllers[0].window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(again.controllers[0].sidebarWidth, 240)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

// MARK: - Ejecting

@MainActor
final class SidebarEjectTests: XCTestCase {
    private struct Setup {
        let scratch: Scratch
        let manager: WindowManager
        let recorder: EjectRecorder
        let backup: Volume
        let data: Volume
        let window: BrowserWindowController
        let sheets: SheetLog
    }

    final class SheetLog {
        var alerts: [NSAlert] = []
    }

    private func makeSetup(second: Bool = false, network: Bool = false, diskImage: Bool = false, volumesBox: VolumeBox? = nil) throws -> Setup {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let backup = Volume(
            url: try scratch.folder("vol/Backup"), name: "Backup", isEjectable: true, isNetwork: network, freeBytes: 1,
            deviceID: network ? nil : "disk9", identity: "uuid:B", isDiskImage: diskImage)
        let data = Volume(
            url: try scratch.folder("vol/Daten"), name: "Daten", isEjectable: true, isNetwork: false, freeBytes: 1,
            deviceID: "disk9", identity: "uuid:D")
        let list = second ? [backup, data] : [backup]
        let box = volumesBox ?? VolumeBox(list)
        box.value = list
        services.volumes = { box.value }
        let recorder = EjectRecorder()
        services.eject = { try await recorder.eject($0) }
        let manager = WindowManager(services: services, showsWindows: false)
        let inside = try scratch.folder("vol/Backup/Unterordner")
        let window = manager.newWindow(at: inside)
        window.waitForRows(of: inside)
        let sheets = SheetLog()
        window.presentSheet = { sheets.alerts.append($0) }
        waitUntil { manager.sidebar.volumes == list }
        recorder.folder = { manager.controllers.map { $0.model.requestedFolder } }
        return Setup(scratch: scratch, manager: manager, recorder: recorder, backup: backup, data: data, window: window, sheets: sheets)
    }

    func testEjectLeavesVolumeFirst() throws {
        let s = try makeSetup()
        let other = try s.scratch.folder("vol/Backup/Anderer")
        let second = s.manager.newWindow(at: other)
        second.waitForRows(of: other)
        let outside = try s.scratch.folder("elsewhere")
        let third = s.manager.newWindow(at: outside)
        third.waitForRows(of: outside)

        s.window.ejectVolume(nil)
        waitUntil { !s.recorder.ejected.isEmpty }
        XCTAssertEqual(s.recorder.ejected.map(\.name), ["Backup"])
        // At the moment of ejecting, no window was on the volume any more; the third stayed.
        XCTAssertFalse(s.recorder.foldersAtCall.contains { s.backup.url.contains($0) })
        XCTAssertTrue(s.recorder.foldersAtCall.contains { $0.isSamePlace(as: outside) })
        XCTAssertEqual(s.recorder.foldersAtCall.filter { $0.lastPathComponent == "home" }.count, 2)
    }

    func testEjectMenuItemNamesTheVolumeOfTheShownFolder() throws {
        let s = try makeSetup()
        let item = NSMenuItem(title: Strings.eject, action: #selector(BrowserActions.ejectVolume(_:)), keyEquivalent: "e")
        XCTAssertTrue(s.window.validateMenuItem(item))
        XCTAssertEqual(item.title, "\u{201E}Backup\u{201C} auswerfen")
        // Outside of the volume the item is off and has its plain name again.
        let outside = try s.scratch.folder("elsewhere")
        let other = s.manager.newWindow(at: outside)
        other.waitForRows(of: outside)
        XCTAssertFalse(other.validateMenuItem(item))
        XCTAssertEqual(item.title, "Auswerfen")
        XCTAssertTrue(s.recorder.ejected.isEmpty, "only looked at, never ejected")
    }

    func testDiskImageMessageHasNoUnplugSentence() throws {
        let s = try makeSetup(diskImage: true)
        s.window.ejectVolume(nil)
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "Backup ausgeworfen.")
    }

    func testNothingOpensOnAVolumeThatIsBeingEjected() throws {
        let s = try makeSetup()
        let inside = try s.scratch.folder("vol/Backup/Anderer")
        s.recorder.holds = true
        s.window.ejectVolume(nil)
        waitUntil { !s.recorder.ejected.isEmpty }
        let home = s.window.model.requestedFolder
        let bar = s.window.list.statusBar
        let windows = s.manager.controllers.count

        s.window.go(to: inside)
        XCTAssertTrue(s.window.model.requestedFolder.isSamePlace(as: home), "go(to:)")
        XCTAssertEqual(bar.messageText, "Backup wird gerade ausgeworfen.")

        bar.clearMessage()
        s.window.goBack(nil)
        // Back first asks the file system in the background; the step has ended when that is answered.
        waitUntil { !s.window.isStepping }
        XCTAssertTrue(s.window.model.requestedFolder.isSamePlace(as: home), "Back")
        XCTAssertEqual(bar.messageText, "Backup wird gerade ausgeworfen.")

        bar.clearMessage()
        let row = try XCTUnwrap(s.window.sidebar.rowInfos.firstIndex { $0.title == "Backup" })
        s.window.sidebar.activate(row: row, newWindow: true)
        XCTAssertEqual(s.manager.controllers.count, windows, "no new window")
        XCTAssertEqual(bar.messageText, "Backup wird gerade ausgeworfen.")
        s.window.sidebar.activate(row: row, newWindow: false)
        XCTAssertTrue(s.window.model.requestedFolder.isSamePlace(as: home), "sidebar")

        // The block ends with the eject, however it ended.
        s.recorder.failure = EjectError(volumeName: "Backup", reason: .systemRefused)
        s.recorder.release()
        waitUntil { !s.sheets.alerts.isEmpty }
        XCTAssertNil(s.manager.sidebar.ejectionRefusal(for: inside))
        s.window.go(to: inside)
        s.window.waitForRows(of: inside)
    }

    func testBackChecksTheEntryThatWouldReallyBeShown() throws {
        let s = try makeSetup()
        let mid = try s.scratch.folder("mid")
        let onVolume = try s.scratch.folder("vol/Backup/Anderer")
        let gone = try s.scratch.folder("gone")
        let other = try s.scratch.folder("other")
        for folder in [mid, onVolume, gone, other] {
            s.window.go(to: folder)
            s.window.waitForRows(of: folder)
        }
        try FileManager.default.removeItem(at: gone)
        s.recorder.holds = true
        s.window.eject(s.backup)
        waitUntil { !s.recorder.ejected.isEmpty }
        let history = s.window.history
        s.window.goBack(nil)
        waitUntil { !s.window.isStepping }
        XCTAssertTrue(s.window.model.requestedFolder.isSamePlace(as: other), "stays where it is")
        XCTAssertEqual(s.window.history.backFolders, history.backFolders, "history is untouched")
        XCTAssertEqual(s.window.list.statusBar.messageText, "Backup wird gerade ausgeworfen.")
        s.recorder.release()
        waitUntil { s.window.list.statusBar.messageText?.hasSuffix("abziehen.") == true }
    }

    func testAWindowBackOnTheVolumeBlocksTheEjectRightBeforeIt() throws {
        let s = try makeSetup()
        s.manager.sidebar.isUsingVolume = { _, _ in true }
        s.window.ejectVolume(nil)
        waitUntil { !s.sheets.alerts.isEmpty }
        XCTAssertEqual(s.sheets.alerts[0].messageText, "Backup lässt sich nicht auswerfen: finderchen benutzt es noch.")
        XCTAssertTrue(s.recorder.ejected.isEmpty)
        XCTAssertNil(s.manager.sidebar.ejectionRefusal(for: s.backup.url))
    }

    func testEjectedVolumeLeavesTheListAtOnceAndAStaleAnswerDoesNotBringItBack() throws {
        let box = VolumeBox([])
        let s = try makeSetup(volumesBox: box)  // lists the backup volume
        var services = try testServices(s.scratch)
        services.eject = { _ in }
        // Now a query is running that will answer with the old list while the eject goes through.
        let hold = Gate()
        let running = Counter()
        let reading = Counter()
        var copy = services
        copy.volumes = {
            let known = box.value
            reading.increment()
            if running.value == 1 { hold.wait() }
            running.increment()
            return known
        }
        let source = SidebarSource(services: copy, observeSystem: false)
        waitUntil { running.value == 1 && source.volumes == [s.backup] }
        source.refreshVolumes()
        // The second query has read the list that is about to become stale.
        waitUntil { reading.value == 2 }
        var outcome: SidebarSource.EjectOutcome?
        var finished = false
        let backup = s.backup
        Task { @MainActor in
            outcome = await source.eject(backup)
            finished = true
        }
        waitUntil { finished }
        XCTAssertEqual(outcome, .ejected(names: ["Backup"], isNetwork: false, isDiskImage: false))
        XCTAssertTrue(source.volumes.isEmpty, "gone at once: no second click possible")
        box.value = []
        // From here every change of the source is written down: a later query would put things right again, so
        // only the list at each change shows whether the stale answer was ever taken.
        var listsSeen: [[Volume]] = []
        source.observe(self) { [unowned source] in listsSeen.append(source.volumes) }
        hold.open()
        // The stale answer has come in and been dealt with when no query runs or waits to run any more.
        waitUntil { running.value >= 2 && !source.isQueryingVolumesForTests }
        XCTAssertTrue(source.volumes.isEmpty, "the stale answer is dropped")
        XCTAssertFalse(listsSeen.contains { $0.contains(backup) }, "the volume was never in the list again")
    }

    func testTabReachesTheSidebarAndComesBackThroughTheKeyViewLoop() throws {
        let s = try makeSetup()
        let window = try XCTUnwrap(s.window.window)
        window.contentView?.layoutSubtreeIfNeeded()
        window.recalculateKeyViewLoop()
        window.makeFirstResponder(s.window.list.table)
        var chain: [NSView] = []
        var view: NSView = s.window.list.table
        for _ in 0..<60 {
            guard let next = view.nextValidKeyView else { break }
            chain.append(next)
            view = next
            if next === s.window.list.table { break }
        }
        XCTAssertTrue(chain.contains { $0 === s.window.sidebar.table }, "Tab reaches the sidebar")
        XCTAssertTrue(chain.last === s.window.list.table, "and the loop leads back to the list")
        XCTAssertTrue(s.window.sidebar.table.acceptsFirstResponder)
    }

    func testEjectShowsMessageInStatusBarWithoutDialog() throws {
        let s = try makeSetup()
        s.window.ejectVolume(nil)
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "Backup ausgeworfen. Du kannst das Gerät jetzt abziehen.")
        XCTAssertTrue(s.sheets.alerts.isEmpty)
    }

    func testSeveralVolumesText() throws {
        let s = try makeSetup(second: true)
        s.window.ejectVolume(nil)
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "Backup und Daten ausgeworfen. Du kannst das Gerät jetzt abziehen.")
        XCTAssertEqual(s.recorder.ejected.map(\.name), ["Backup"], "one call ejects the whole device")
        XCTAssertEqual(Strings.ejected(["A", "B", "C"], isNetwork: false), "A, B und C ausgeworfen. Du kannst das Gerät jetzt abziehen.")
    }

    func testNetworkVolumeText() throws {
        let s = try makeSetup(network: true)
        s.window.ejectVolume(nil)
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertEqual(s.window.list.statusBar.messageText, "Backup getrennt.")
    }

    func testEjectErrorText() throws {
        let s = try makeSetup()
        s.recorder.failure = EjectError(volumeName: "Backup", reason: .systemRefused, blockers: ["Vorschau"], systemMessage: "busy")
        s.window.ejectVolume(nil)
        waitUntil { !s.sheets.alerts.isEmpty }
        XCTAssertEqual(s.sheets.alerts[0].messageText, "Backup lässt sich nicht auswerfen: Vorschau benutzt es noch.")
        XCTAssertNil(s.window.list.statusBar.messageText)
    }

    func testFailureTexts() {
        func text(_ error: EjectError) -> String { Strings.ejectFailure(error).title }
        XCTAssertEqual(
            text(EjectError(volumeName: "Backup", reason: .systemRefused, blockers: ["Vorschau", "Mail"])),
            "Backup lässt sich nicht auswerfen: Vorschau und Mail benutzen es noch.")
        let plain = Strings.ejectFailure(EjectError(volumeName: "Backup", reason: .systemRefused, systemMessage: "Es ist etwas schiefgegangen."))
        XCTAssertEqual(plain.title, "Backup lässt sich nicht auswerfen.")
        XCTAssertEqual(plain.detail, "Es ist etwas schiefgegangen.")
        XCTAssertNil(Strings.ejectFailure(EjectError(volumeName: "Backup", reason: .systemRefused)).detail)
        XCTAssertEqual(
            text(EjectError(volumeName: "Backup", reason: .volumeChanged)),
            "Backup hat sich geändert und wurde nicht ausgeworfen. Bitte noch einmal versuchen.")
        XCTAssertEqual(text(EjectError(volumeName: "Backup", reason: .notEjectable)), "Backup lässt sich nicht auswerfen.")
        XCTAssertEqual(Strings.ejectBlockedByWindow("Backup"), "Backup lässt sich nicht auswerfen: finderchen benutzt es noch.")
    }

    func testWindowThatDoesNotLetGoBlocksTheEject() throws {
        let s = try makeSetup()
        s.manager.sidebar.leaveVolume = { _, _ in false }
        s.window.ejectVolume(nil)
        waitUntil { !s.sheets.alerts.isEmpty }
        XCTAssertEqual(s.sheets.alerts[0].messageText, "Backup lässt sich nicht auswerfen: finderchen benutzt es noch.")
        XCTAssertTrue(s.recorder.ejected.isEmpty, "nothing is ejected unless all windows let go")
    }

    func testSecondRequestWhileEjectingDoesNothingAndSpinnerShows() throws {
        let s = try makeSetup()
        s.recorder.holds = true
        s.window.ejectVolume(nil)
        waitUntil { !s.recorder.ejected.isEmpty }
        XCTAssertTrue(s.manager.sidebar.isEjecting(s.backup))
        var changes = 0
        s.manager.sidebar.observe(self) { changes += 1 }
        s.window.ejectVolume(nil)
        s.window.eject(s.backup)
        // Both requests are turned away on the main thread before anything is started. A request that got through
        // would put its marks on the source, which says so to its observers, on that same turn.
        drainMainQueue()
        XCTAssertEqual(changes, 0, "neither request got past the guards")
        XCTAssertEqual(s.recorder.ejected.count, 1)
        let row = try XCTUnwrap(s.window.sidebar.rowInfos.firstIndex { $0.title == "Backup" })
        XCTAssertEqual(s.window.sidebar.ejectControl(row: row)?.isBusy, true)
        XCTAssertEqual(s.window.sidebar.ejectControl(row: row)?.isVisible, false, "the spinner replaces the symbol")
        XCTAssertFalse(s.window.validateMenuItem(ejectItem))
        s.recorder.release()
        waitUntil { s.window.list.statusBar.messageText != nil }
        XCTAssertFalse(s.manager.sidebar.isEjecting(s.backup))
    }

    func testNoMessageWhenTheWindowIsGone() throws {
        let s = try makeSetup()
        let outside = try s.scratch.folder("elsewhere")
        let keep = s.manager.newWindow(at: outside)
        keep.waitForRows(of: outside)
        s.recorder.holds = true
        s.recorder.failure = EjectError(volumeName: "Backup", reason: .systemRefused)
        let sheets = s.sheets
        s.window.ejectVolume(nil)
        waitUntil { !s.recorder.ejected.isEmpty }
        s.window.window?.close()
        s.recorder.release()
        waitUntil { !s.manager.sidebar.isEjecting(s.backup) }
        XCTAssertNil(s.window.list.statusBar.messageText)
        XCTAssertTrue(sheets.alerts.isEmpty)
        XCTAssertNil(keep.list.statusBar.messageText)
    }

    func testClickKeepsKeyboardFocusInTheFileList() throws {
        let s = try makeSetup()
        let target = try s.scratch.folder("fav/Ziel")
        s.manager.sidebar.addFavorites([target], at: 0)
        waitUntil { s.window.sidebar.rowInfos.contains { $0.title == "Ziel" } }
        let window = try XCTUnwrap(s.window.window)
        window.layoutIfNeeded()
        window.makeFirstResponder(s.window.list.table)
        let table = s.window.sidebar.table
        var givenBack = 0
        let giveBack = s.window.sidebar.returnFocus
        s.window.sidebar.returnFocus = {
            givenBack += 1
            giveBack?()
        }
        let row = try XCTUnwrap(s.window.sidebar.rowInfos.firstIndex { $0.title == "Ziel" })
        table.releasePoint = { table.convert(NSPoint(x: table.rect(ofRow: row).midX, y: table.rect(ofRow: row).midY), to: nil) }
        let point = table.convert(NSPoint(x: table.rect(ofRow: row).midX, y: table.rect(ofRow: row).midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        // Mouse up is posted first so the table's tracking loop ends at once.
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        table.mouseDown(with: try event(.leftMouseDown))
        s.window.waitForRows(of: target)
        XCTAssertEqual(givenBack, 1, "a click from the file list gives the focus back")
        XCTAssertTrue(window.firstResponder === s.window.list.table, "typing still filters")
        XCTAssertEqual(s.window.sidebar.highlightedTitle, "Ziel")

        // Reached with Tab, the sidebar keeps the focus for the keyboard.
        window.makeFirstResponder(table)
        XCTAssertTrue(window.firstResponder === table)
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        table.mouseDown(with: try event(.leftMouseDown))
        XCTAssertEqual(givenBack, 1)
        XCTAssertTrue(window.firstResponder === table)
    }

    func testMenuItemIsEnabledOnlyOnEjectableVolume() throws {
        let s = try makeSetup()
        XCTAssertTrue(s.window.validateMenuItem(ejectItem))
        let outside = try s.scratch.folder("elsewhere")
        s.window.go(to: outside)
        s.window.waitForRows(of: outside)
        XCTAssertFalse(s.window.validateMenuItem(ejectItem))
        s.window.ejectVolume(nil)
        // An eject starts on the main thread with its marks; after one turn the absence of them says it did not start.
        drainMainQueue()
        XCTAssertFalse(s.manager.sidebar.isEjecting(s.backup))
        XCTAssertTrue(s.recorder.ejected.isEmpty)
    }

    private var ejectItem: NSMenuItem {
        NSMenuItem(title: Strings.eject, action: #selector(BrowserActions.ejectVolume(_:)), keyEquivalent: "e")
    }

    // MARK: - Status message

    func testStatusMessageDisappearsAfterTheTimerAndWithTheNextAction() throws {
        let s = try makeSetup()
        let bar = s.window.list.statusBar
        bar.messageDuration = 0.05
        bar.showMessage("Hallo")
        XCTAssertEqual(bar.messageText, "Hallo")
        waitUntil { bar.messageText == nil }

        bar.messageDuration = 60
        bar.showMessage("Noch da")
        let folder = try s.scratch.folder("elsewhere")
        s.window.go(to: folder)
        XCTAssertNil(bar.messageText, "navigating is the next action")

        bar.showMessage("Wieder")
        s.window.waitForRows(of: folder)
        XCTAssertEqual(bar.messageText, "Wieder")
        bar.update(filter: "x", shown: 0, total: 0, selected: 0)
        XCTAssertNil(bar.messageText, "so is typing a filter")
    }

    func testClickOnSidebarEntryClearsMessageAndNavigates() throws {
        let s = try makeSetup()
        let target = try s.scratch.folder("fav/Ziel")
        s.manager.sidebar.addFavorites([target], at: 0)
        waitUntil { s.window.sidebar.rowInfos.contains { $0.title == "Ziel" } }
        s.window.list.statusBar.showMessage("Hallo")
        let row = try XCTUnwrap(s.window.sidebar.rowInfos.firstIndex { $0.title == "Ziel" })
        s.window.sidebar.activate(row: row, newWindow: false)
        s.window.waitForRows(of: target)
        XCTAssertNil(s.window.list.statusBar.messageText)
        XCTAssertEqual(s.window.sidebar.highlightedTitle, "Ziel")
        // The entry of the shown folder: nothing happens, the filter stays.
        s.window.list.statusBar.showMessage("Bleibt")
        s.window.model.filter = "ab"
        s.window.sidebar.activate(row: row, newWindow: false)
        XCTAssertEqual(s.window.model.filter, "ab")
        // Both windows show the new favorite at once.
        let other = s.manager.newWindow(at: s.scratch.url)
        XCTAssertTrue(other.sidebar.rowInfos.contains { $0.title == "Ziel" })
    }
}
