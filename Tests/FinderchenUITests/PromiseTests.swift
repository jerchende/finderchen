import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Stands in for `NSFilePromiseReceiver`, which AppKit lets receive only inside a real drop: writes and reports
/// on the queue it is given, as another app would, after `gate` opens.
final class FakePromise: PromisedFile, @unchecked Sendable {
    enum Delivery {
        /// Writes the file into the folder and reports it.
        case file(String, contents: String = "neu")
        /// Writes a part of the file and reports it with an error.
        case failure(String)
        /// Reports this URL as delivered and writes nothing.
        case report(URL)
        /// Puts a link to `target` into the folder and reports the link.
        case link(String, to: URL)
        /// Writes the file into the folder and reports it through `folder`, a link to our folder.
        case throughLink(String, folder: URL)
    }

    let deliveries: [Delivery]
    let gate: Gate?
    private let lock = NSLock()
    private var askedFolders: [URL] = []

    init(_ deliveries: [Delivery], gate: Gate? = nil) {
        self.deliveries = deliveries
        self.gate = gate
    }

    var folders: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return askedFolders
    }

    var fileCount: Int { deliveries.count }

    func receive(into folder: URL, queue: OperationQueue, reader: @escaping @Sendable (URL, Error?) -> Void) {
        lock.lock()
        askedFolders.append(folder)
        lock.unlock()
        let deliveries = deliveries
        let gate = gate
        queue.addOperation {
            gate?.wait()
            for delivery in deliveries {
                switch delivery {
                case let .file(name, contents):
                    let url = folder.appendingPathComponent(name)
                    try? Data(contents.utf8).write(to: url)
                    reader(url, nil)
                case let .failure(name):
                    let url = folder.appendingPathComponent(name)
                    try? Data("halb".utf8).write(to: url)
                    reader(url, CocoaError(.fileWriteUnknown))
                case let .report(url):
                    reader(url, nil)
                case let .link(name, target):
                    let url = folder.appendingPathComponent(name)
                    try? FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
                    reader(url, nil)
                case let .throughLink(name, linked):
                    try? Data("neu".utf8).write(to: folder.appendingPathComponent(name))
                    try? FileManager.default.createSymbolicLink(at: linked, withDestinationURL: folder)
                    reader(linked.appendingPathComponent(name), nil)
                }
            }
        }
    }
}

@MainActor
final class PromiseTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        /// On "a" (empty) and "b" (y.txt).
        let a: BrowserWindowController
        let b: BrowserWindowController

        func url(_ path: String) -> URL { scratch.url.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
        /// Every name in the folder, hidden ones too.
        func names(_ folder: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url(folder).path)) ?? []).sorted()
        }
        func text(_ path: String) -> String? { try? String(contentsOf: url(path), encoding: .utf8) }
        var center: OperationCenter { services.operations }
        var dialogs: RecordingPresenter { services.recorded }

        /// A drag with one promise item per fake; the window's coordinator gets the fakes at the drop.
        func drag(_ promises: [FakePromise], on window: BrowserWindowController) -> FakeDrag {
            let items = promises.map { _ -> NSPasteboardItem in
                let item = NSPasteboardItem()
                item.setString("1", forType: NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"))
                return item
            }
            window.drops.promisedFiles = { _ in promises }
            return FakeDrag(items: items, on: scratch.pasteboard(), mask: FakeDrag.none)
        }
    }

    private func setup() throws -> Setup {
        let scratch = try Scratch()
        try scratch.folder("a")
        try scratch.file("b/y.txt", size: 3)
        try scratch.file("elsewhere/secret.txt", size: 5)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        func open(_ name: String) -> BrowserWindowController {
            let folder = scratch.url.appendingPathComponent(name, isDirectory: true)
            let window = manager.newWindow(at: folder)
            window.waitForRows(of: folder)
            window.window?.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        return Setup(scratch: scratch, services: services, manager: manager, a: open("a"), b: open("b"))
    }

    /// Hovers the free area of the list until a copy is offered, then drops there.
    @discardableResult
    private func drop(_ drag: FakeDrag, on window: BrowserWindowController, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let list = window.list
        waitUntil(file: file, line: line) {
            list.tableView(list.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on) == .copy
        }
        return list.tableView(list.table, acceptDrop: drag, row: -1, dropOperation: .on)
    }

    /// Our folder is gone, nothing waits, and no job runs.
    private func done(_ s: Setup, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil(file: file, line: line) {
            s.services.receptions.count == 0 && s.center.jobs.isEmpty
                && !s.names("b").contains { PartialNames.matches($0) }
        }
    }

    func testSeveralPromisesOfOneDropBecomeOneJobAndOneStepOfUndo() throws {
        let s = try setup()
        let gate = Gate()
        defer { gate.open(times: 4) }
        let promises = [FakePromise([.file("a.jpg")], gate: gate), FakePromise([.file("b.jpg"), .file("c.jpg")], gate: gate)]
        XCTAssertTrue(drop(s.drag(promises, on: s.b), on: s.b))
        // Into one folder of ours directly in the target, hidden from the list.
        let ours = try XCTUnwrap(promises[0].folders.first)
        XCTAssertEqual(promises[1].folders, [ours])
        XCTAssertEqual(ours.deletingLastPathComponent().standardizedFileURL, s.url("b").standardizedFileURL)
        XCTAssertTrue(PartialNames.matches(ours.lastPathComponent))
        XCTAssertEqual(s.b.list.statusBar.shownText, "Empfange 3 Dateien …")
        XCTAssertEqual(s.services.receptions.count(on: s.scratch.url), 1)
        s.b.reload()
        waitUntil { s.b.reloadsRequested > 0 && s.b.model.state == .loaded }
        XCTAssertEqual(s.b.list.items.map(\.name), ["y.txt"])

        gate.open(times: 2)
        waitUntil { s.exists("b/a.jpg") && s.exists("b/b.jpg") && s.exists("b/c.jpg") }
        done(s)
        XCTAssertEqual(s.names("b"), ["a.jpg", "b.jpg", "c.jpg", "y.txt"], "our folder is gone and nothing else")
        XCTAssertEqual(s.b.list.statusBar.messageText, "3 Objekte abgelegt.")
        XCTAssertEqual(s.center.undoAction, .copy(3), "one step")
        s.b.undoOperation(nil)
        waitUntil { s.names("b") == ["y.txt"] }
        XCTAssertEqual(s.names("trash"), ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertNil(s.b.list.statusBar.activityText)
    }

    func testWhatFailsIsNamedAndTheRestArrives() throws {
        let s = try setup()
        XCTAssertTrue(drop(s.drag([FakePromise([.file("a.jpg")]), FakePromise([.failure("b.jpg")])], on: s.b), on: s.b))
        waitUntil { s.exists("b/a.jpg") }
        done(s)
        XCTAssertEqual(s.names("b"), ["a.jpg", "y.txt"], "the part of b.jpg went with our folder")
        XCTAssertEqual(s.b.list.statusBar.messageText, "„a.jpg“ abgelegt. „b.jpg“ ist nicht angekommen.")
        XCTAssertEqual(s.center.undoAction, .copy(1))
    }

    func testWhenAllFailNothingArrivesAndTheyAreNamed() throws {
        let s = try setup()
        XCTAssertTrue(drop(s.drag([FakePromise([.failure("a.jpg"), .failure("b.jpg")])], on: s.b), on: s.b))
        waitUntil { s.b.list.statusBar.messageText != nil }
        done(s)
        XCTAssertEqual(s.b.list.statusBar.messageText, "Nicht angekommen: „a.jpg“ und „b.jpg“.")
        XCTAssertEqual(s.names("b"), ["y.txt"])
        XCTAssertNil(s.center.undoAction)
        XCTAssertTrue(s.dialogs.shown.isEmpty)
    }

    func testADeliveredURLOutsideOurFolderOrThroughALinkIsNeverUsed() throws {
        let s = try setup()
        let secret = s.url("elsewhere/secret.txt")
        let link = s.url("elsewhere/zu-uns")
        XCTAssertTrue(drop(s.drag([
            FakePromise([.report(secret)]), FakePromise([.report(s.url("b/y.txt"))]),
            FakePromise([.throughLink("c.jpg", folder: link)]),
        ], on: s.b), on: s.b))
        waitUntil { s.b.list.statusBar.messageText != nil }
        done(s)
        XCTAssertEqual(s.names("elsewhere"), ["secret.txt", "zu-uns"], "nothing outside was moved or removed")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: secret.path)[.size] as? Int, 5)
        XCTAssertEqual(s.names("b"), ["y.txt"], "c.jpg came only through a link and went with our folder")
        XCTAssertEqual(s.b.list.statusBar.messageText, "Nicht angekommen: „c.jpg“, „secret.txt“ und „y.txt“.")
        XCTAssertNil(s.center.undoAction)
    }

    func testALinkInOurFolderStaysALinkAndItsTargetIsLeftAlone() throws {
        let s = try setup()
        let secret = s.url("elsewhere/secret.txt")
        XCTAssertTrue(drop(s.drag([FakePromise([.link("verweis", to: secret)])], on: s.b), on: s.b))
        waitUntil { s.names("b").contains("verweis") }
        done(s)
        let placed = s.url("b/verweis").path
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: placed), secret.path)
        XCTAssertEqual(s.names("elsewhere"), ["secret.txt"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: secret.path)[.size] as? Int, 5)
        s.b.undoOperation(nil)
        waitUntil { s.names("trash") == ["verweis"] }
        XCTAssertTrue(s.exists("elsewhere/secret.txt"), "undo trashed the link, not what it points to")
    }

    func testATakenNameIsAskedAndEveryAnswerLeavesOnlyWhatItSays() throws {
        let answers: [(DialogChoice, [String], String?)] = [
            (.keepBoth, ["y 2.txt", "y.txt"], "xxx"),
            (.replace, ["y.txt"], "neu"),
            (.skip, ["y.txt"], "xxx"),
            (.cancel, ["y.txt"], "xxx"),
        ]
        for (choice, names, old) in answers {
            let s = try setup()
            try Data("xxx".utf8).write(to: s.url("b/y.txt"))
            XCTAssertTrue(drop(s.drag([FakePromise([.file("y.txt")])], on: s.b), on: s.b))
            waitUntil { s.dialogs.open.count == 1 }
            XCTAssertTrue(s.dialogs.open[0].window === s.b.window, "asked on the window that took the drop")
            s.dialogs.open[0].press(choice)
            done(s)
            XCTAssertEqual(s.names("b"), names, "\(choice)")
            XCTAssertEqual(s.text("b/y.txt"), old, "\(choice)")
            if choice == .replace { XCTAssertEqual(s.names("trash"), ["y.txt"]) }
        }
    }

    func testAFolderOfOursThatCannotBeMadeRefusesTheDropWithTheSheet() throws {
        let s = try setup()
        let locked = s.url("b")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        let promise = FakePromise([.file("a.jpg")])
        XCTAssertFalse(drop(s.drag([promise], on: s.b), on: s.b))
        XCTAssertEqual(promise.folders, [], "nothing was received")
        waitUntil { s.dialogs.open.count == 1 }
        XCTAssertTrue(s.dialogs.open[0].window === s.b.window)
        XCTAssertEqual(s.dialogs.open[0].content.title, Strings.message(for: FileFailure(url: locked, reason: .noPermission)))
        XCTAssertEqual(s.names("b"), ["y.txt"])
        XCTAssertEqual(s.services.receptions.count, 0)
        XCTAssertNil(s.b.list.statusBar.activityText)
    }

    func testTheWindowMayCloseWhileFilesArrive() throws {
        let s = try setup()
        let gate = Gate()
        defer { gate.open(times: 2) }
        XCTAssertTrue(drop(s.drag([FakePromise([.file("a.jpg")], gate: gate)], on: s.b), on: s.b))
        s.b.window?.close()
        XCTAssertTrue(s.b.isClosed)
        gate.open()
        waitUntil { s.exists("b/a.jpg") }
        done(s)
        XCTAssertEqual(s.names("b"), ["a.jpg", "y.txt"])
        XCTAssertEqual(s.a.list.statusBar.messageText, "„a.jpg“ abgelegt.", "the message goes to a window that is open")
        XCTAssertEqual(s.center.undoAction, .copy(1))
        s.a.undoOperation(nil)
        waitUntil { s.names("b") == ["y.txt"] }
    }

    func testNothingIsOfferedBeforeTheTargetIsKnownNorForAMixedDragNorWhereNoFolderIs() throws {
        let s = try setup()
        let gate = Gate()
        defer { gate.open(times: 4) }
        var services = s.services
        services.folderExists = { url in
            if url.lastPathComponent == "a" { gate.wait() }
            return Services.isFolder(url)
        }
        let coordinator = DropCoordinator(services: services, sidebar: s.manager.sidebar)
        let drag = s.drag([FakePromise([.file("a.jpg")])], on: s.b)
        for _ in 0..<3 { XCTAssertEqual(coordinator.update(drag, target: s.url("a")), []) }
        XCTAssertFalse(coordinator.perform(drag, target: s.url("a"), from: s.a))
        gate.open()
        waitUntil { coordinator.update(drag, target: s.url("a")) == .copy }
        XCTAssertEqual(coordinator.update(drag, target: s.url("a")), .copy, "also for a source that allows a move")
        let gone = s.url("nicht-da")
        _ = coordinator.update(drag, target: gone)
        waitUntil { !coordinator.isAskingAny(drag) }
        XCTAssertEqual(coordinator.update(drag, target: gone), [])

        let promise = NSPasteboardItem()
        promise.setString("1", forType: NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"))
        let file = NSPasteboardItem()
        file.setString(s.url("b/y.txt").absoluteString, forType: .fileURL)
        let mixed = FakeDrag(items: [promise, file], on: s.scratch.pasteboard())
        XCTAssertEqual(coordinator.update(mixed, target: s.url("a")), [])
        XCTAssertFalse(coordinator.isAskingAny(mixed))
        // An item that offers a promise and an address counts as a promise.
        let both = NSPasteboardItem()
        both.setString("1", forType: NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"))
        both.setString(s.url("b/y.txt").absoluteString, forType: .fileURL)
        let one = FakeDrag(items: [both], on: s.scratch.pasteboard())
        waitUntil { coordinator.update(one, target: s.url("b")) == .copy }
        XCTAssertTrue(s.center.jobs.isEmpty)
    }

    func testPromisesGoOntoFavoritesAndPathSegmentsToo() throws {
        let s = try setup()
        s.services.favorites.value = Favorites(folders: [s.url("a")])
        s.manager.sidebar.refresh()
        let sidebar = s.b.sidebar
        waitUntil { sidebar.rowInfos.contains { $0.title == "a" } }
        let row = try XCTUnwrap(sidebar.rowInfos.firstIndex { $0.title == "a" })
        let drag = s.drag([FakePromise([.file("a.jpg")])], on: s.b)
        waitUntil { sidebar.tableView(sidebar.table, validateDrop: drag, proposedRow: row, proposedDropOperation: .on) == .copy }
        XCTAssertTrue(sidebar.tableView(sidebar.table, acceptDrop: drag, row: row, dropOperation: .on))
        waitUntil { s.exists("a/a.jpg") }
        done(s)
        XCTAssertEqual(s.names("a"), ["a.jpg"])
    }
}
