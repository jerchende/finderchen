import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Stands in for `NSFilePromiseReceiver`, which AppKit lets receive only inside a real drop: writes and reports
/// on the queue it is given, as another app would, after `gate` opens. Its names and types are what the other app
/// declares; they need not match what it delivers.
final class FakePromise: PromisedFile, @unchecked Sendable {
    enum Delivery {
        /// Writes the file into the folder and reports it.
        case file(String, contents: String = "neu")
        /// Writes a part of the file (unless `writes` is false) and reports it with an error and `reported`, or the
        /// file's own URL.
        case failure(String, reported: URL? = nil, writes: Bool = true)
        /// Reports this URL as delivered and writes nothing.
        case report(URL)
        /// Puts a link to `target` into the folder and reports the link.
        case link(String, to: URL)
        /// Writes the file into the folder and reports it through `folder`, a link to our folder.
        case throughLink(String, folder: URL)
        /// Writes the file into the folder and reports nothing.
        case unreported(String)
        /// Waits until the gate opens.
        case pause(Gate)
        /// Writes a folder holding `files` and reports the folder.
        case folder(String, files: [String])
    }

    let deliveries: [Delivery]
    let gate: Gate?
    let fileNames: [String]
    let fileTypes: [String]
    /// Runs on the queue after the last delivery; set before the deliveries start.
    var afterDeliveries: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var askedFolders: [URL] = []

    /// `names` nil: the names of the deliveries, as an app that tells the truth declares them.
    init(_ deliveries: [Delivery], gate: Gate? = nil, names: [String]? = nil, types: Int? = nil) {
        self.deliveries = deliveries
        self.gate = gate
        let declared = names ?? deliveries.compactMap { delivery -> String? in
            switch delivery {
            case let .file(name, _), let .failure(name, _, _), let .link(name, _), let .throughLink(name, _): name
            case let .report(url): url.lastPathComponent
            case let .folder(name, _): name
            case .unreported, .pause: nil
            }
        }
        fileNames = declared
        fileTypes = Array(repeating: "public.data", count: types ?? declared.count)
    }

    var folders: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return askedFolders
    }

    func receive(into folder: URL, queue: OperationQueue, reader: @escaping @Sendable (URL, Error?) -> Void) {
        lock.lock()
        askedFolders.append(folder)
        lock.unlock()
        let deliveries = deliveries
        let gate = gate
        queue.addOperation { [self] in
            defer { afterDeliveries?() }
            gate?.wait()
            for delivery in deliveries {
                switch delivery {
                case let .file(name, contents):
                    let url = folder.appendingPathComponent(name)
                    try? Data(contents.utf8).write(to: url)
                    reader(url, nil)
                case let .failure(name, reported, writes):
                    let url = folder.appendingPathComponent(name)
                    if writes { try? Data("halb".utf8).write(to: url) }
                    reader(reported ?? url, CocoaError(.fileWriteUnknown))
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
                case let .unreported(name):
                    try? Data("neu".utf8).write(to: folder.appendingPathComponent(name))
                case let .pause(gate):
                    gate.wait()
                case let .folder(name, files):
                    let url = folder.appendingPathComponent(name, isDirectory: true)
                    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                    for file in files { try? Data("neu".utf8).write(to: url.appendingPathComponent(file)) }
                    reader(url, nil)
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
        func drag(
            _ promises: [FakePromise], on window: BrowserWindowController, mask: NSDragOperation = FakeDrag.none
        ) -> FakeDrag {
            let items = promises.map { _ -> NSPasteboardItem in
                let item = NSPasteboardItem()
                item.setString("1", forType: NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"))
                return item
            }
            window.drops.promisedFiles = { _ in promises }
            return FakeDrag(items: items, on: scratch.pasteboard(), mask: mask)
        }
    }

    private func setup() throws -> Setup {
        let scratch = try Scratch()
        try scratch.folder("a")
        try scratch.file("b/y.txt", size: 3)
        try scratch.file("elsewhere/secret.txt", size: 5)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        // The windows of the tests are never on screen; their status bars show the jobs all the same.
        manager.isShowingJobs = { _ in true }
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
            s.services.receptions.count == 0 && s.services.isSettled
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
        waitUntil { s.b.list.statusBar.jobView.text == "Empfange 3 Dateien …" }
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
        waitUntil { s.b.list.statusBar.jobView.text == nil }
    }

    func testWhatFailsIsNamedAndTheRestArrives() throws {
        let s = try setup()
        XCTAssertTrue(drop(s.drag([FakePromise([.file("a.jpg")]), FakePromise([.failure("b.jpg")])], on: s.b), on: s.b))
        waitUntil { s.exists("b/a.jpg") }
        done(s)
        // What the failing app wrote of b.jpg is never deleted: it is kept, and said to be damaged.
        XCTAssertEqual(s.names("b"), ["Empfangene Dateien", "a.jpg", "y.txt"])
        XCTAssertEqual(s.names("b/Empfangene Dateien"), ["b.jpg"])
        waitUntil {
            s.b.list.statusBar.messageText
                == "„a.jpg“ abgelegt. „b.jpg“ kam mit einem Fehler an; was davon da ist, liegt in „Empfangene Dateien“."
        }
        XCTAssertEqual(s.center.undoAction, .copy(1))
    }

    func testWhenAllFailWhatTheyWroteIsKeptAndNamed() throws {
        let s = try setup()
        XCTAssertTrue(drop(s.drag([FakePromise([.failure("a.jpg"), .failure("b.jpg")])], on: s.b), on: s.b))
        waitUntil { s.b.list.statusBar.messageText != nil }
        done(s)
        waitUntil {
            s.b.list.statusBar.messageText == "2 Dateien kamen mit einem Fehler an; was davon da ist, liegt in „Empfangene Dateien“."
        }
        XCTAssertEqual(s.names("b"), ["Empfangene Dateien", "y.txt"])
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
        // c.jpg came only through a link: it is not placed, but it lies in our folder, so it has arrived and is kept.
        XCTAssertEqual(s.names("b"), ["Empfangene Dateien", "y.txt"])
        XCTAssertEqual(s.names("b/Empfangene Dateien"), ["c.jpg"])
        waitUntil {
            s.b.list.statusBar.messageText == "Nicht angekommen: „secret.txt“ und „y.txt“. „c.jpg“ liegt in „Empfangene Dateien“."
        }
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
        waitUntil { s.b.list.statusBar.jobView.text == nil }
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

    // MARK: - How many files come

    func testTheNumberOfFilesComesFromTheirNamesNotFromTheirTypes() throws {
        let s = try setup()
        let promise = FakePromise([.file("a.jpg"), .file("b.jpg")], names: ["a.jpg", "b.jpg"], types: 1)
        XCTAssertTrue(drop(s.drag([promise], on: s.b), on: s.b))
        done(s)
        XCTAssertEqual(s.names("b"), ["a.jpg", "b.jpg", "y.txt"])
        XCTAssertEqual(s.b.list.statusBar.messageText, "2 Objekte abgelegt.")
    }

    func testWithoutNamesTheTypesCountAndWhatFailsIsCounted() throws {
        let s = try setup()
        let promise = FakePromise([
            .file("a.jpg"), .failure("b.jpg", writes: false), .failure("c.jpg", writes: false),
        ], names: [], types: 3)
        XCTAssertTrue(drop(s.drag([promise], on: s.b), on: s.b))
        waitUntil { s.exists("b/a.jpg") }
        done(s)
        XCTAssertEqual(s.names("b"), ["a.jpg", "y.txt"])
        XCTAssertEqual(s.b.list.statusBar.messageText, "„a.jpg“ abgelegt. 2 Dateien wurden nicht geliefert.")
    }

    func testAFailedFileIsNamedByItsDeclaredNameNeverByTheURLOfTheError() throws {
        let s = try setup()
        let promise = FakePromise([.failure("b.jpg", reported: s.url("elsewhere/secret.txt"))])
        XCTAssertTrue(drop(s.drag([promise], on: s.b), on: s.b))
        waitUntil { s.b.list.statusBar.messageText != nil }
        done(s)
        // The other app reported a failure but wrote the file: it lies in our folder and is kept, never called lost.
        waitUntil {
            s.b.list.statusBar.messageText == "„b.jpg“ kam mit einem Fehler an; was davon da ist, liegt in „Empfangene Dateien“."
        }
        XCTAssertEqual(s.names("elsewhere"), ["secret.txt"])
    }

    func testTheSameFileReportedTwiceLeavesTheMissingOneNamed() throws {
        let s = try setup()
        let promise = FakePromise([.file("a.jpg"), .file("a.jpg")], names: ["a.jpg", "b.jpg"])
        XCTAssertTrue(drop(s.drag([promise], on: s.b), on: s.b))
        waitUntil { s.exists("b/a.jpg") }
        done(s)
        XCTAssertEqual(s.names("b"), ["a.jpg", "y.txt"])
        XCTAssertEqual(s.b.list.statusBar.messageText, "„a.jpg“ abgelegt. „b.jpg“ ist nicht angekommen.")
    }

    func testAFileThatComesAfterTheEndIsNamed() throws {
        let s = try setup()
        let late = Gate()
        defer { late.open(times: 2) }
        let promise = FakePromise([.file("a.jpg"), .pause(late), .file("b.jpg")], names: ["a.jpg"])
        XCTAssertTrue(drop(s.drag([promise], on: s.b), on: s.b))
        done(s)
        XCTAssertEqual(s.b.list.statusBar.messageText, "„a.jpg“ abgelegt.")
        late.open()
        waitUntil { s.b.list.statusBar.messageText == "„b.jpg“ ist nicht angekommen." }
        XCTAssertEqual(s.names("b"), ["a.jpg", "y.txt"])
    }

    func testALateFileThatWasNamedAlreadySaysNothing() throws {
        let s = try setup()
        let late = Gate()
        defer { late.open(times: 2) }
        let promise = FakePromise([.file("a.jpg"), .file("a.jpg"), .pause(late), .file("b.jpg")], names: ["a.jpg", "b.jpg"])
        XCTAssertTrue(drop(s.drag([promise], on: s.b), on: s.b))
        done(s)
        let end = "„a.jpg“ abgelegt. „b.jpg“ ist nicht angekommen."
        XCTAssertEqual(s.b.list.statusBar.messageText, end)
        // Nothing would show: wait until the late call has been through the main thread, then look.
        let reached = expectation(description: "the late call is through")
        promise.afterDeliveries = { DispatchQueue.main.async { reached.fulfill() } }
        late.open()
        wait(for: [reached], timeout: 30)
        XCTAssertEqual(s.b.list.statusBar.messageText, end)
    }

    /// A file that comes after the end while our folder is still there has arrived: it is kept and named once.
    func testALateFileWhileOurFolderIsThereIsKept() throws {
        let s = try setup()
        var shown: [String] = []
        s.b.list.statusBar.announce = { shown.append($0) }
        let late = Gate()
        defer { late.open(times: 2) }
        let promise = FakePromise([.file("y.txt"), .pause(late), .file("c.jpg")], names: ["y.txt"])
        XCTAssertTrue(drop(s.drag([promise], on: s.b), on: s.b))
        // y.txt is taken: the transfer asks, and our folder stays until it is answered.
        waitUntil { s.dialogs.open.count == 1 }
        let reached = expectation(description: "the late call is through")
        promise.afterDeliveries = { DispatchQueue.main.async { reached.fulfill() } }
        late.open()
        wait(for: [reached], timeout: 30)
        drainMainQueue()
        s.dialogs.open[0].press(.keepBoth)
        done(s)
        waitUntil { s.b.list.statusBar.messageText == "„y 2.txt“ abgelegt. „c.jpg“ liegt in „Empfangene Dateien“." }
        XCTAssertEqual(shown.filter { $0.contains("c.jpg") }, ["„y 2.txt“ abgelegt. „c.jpg“ liegt in „Empfangene Dateien“."])
        XCTAssertEqual(s.names("b"), ["Empfangene Dateien", "y 2.txt", "y.txt"])
    }

    func testWhatLiesInOurFolderWithoutBeingReportedIsKeptAndNamed() throws {
        let s = try setup()
        XCTAssertTrue(drop(s.drag([FakePromise([.unreported("geist.txt"), .file("a.jpg")])], on: s.b), on: s.b))
        waitUntil { s.exists("b/a.jpg") }
        done(s)
        XCTAssertEqual(s.names("b"), ["Empfangene Dateien", "a.jpg", "y.txt"])
        XCTAssertEqual(s.names("b/Empfangene Dateien"), ["geist.txt"])
        waitUntil { s.b.list.statusBar.messageText == "„a.jpg“ abgelegt. „geist.txt“ liegt in „Empfangene Dateien“." }
    }

    func testAReceptionThatWaitsForFilesThatNeverComeCanBeFinished() throws {
        let s = try setup()
        let promise = FakePromise([.file("a.jpg")], names: ["a.jpg", "b.jpg"])
        XCTAssertTrue(drop(s.drag([promise], on: s.b), on: s.b))
        waitUntil { s.services.receptions.entries.first?.expected == 1 }
        let entry = try XCTUnwrap(s.services.receptions.entries.first)
        XCTAssertEqual(entry.target.standardizedFileURL, s.url("b").standardizedFileURL)
        waitUntil { s.b.list.statusBar.jobView.text == "Empfange 1 Datei …" }
        entry.finish()
        done(s)
        XCTAssertEqual(s.names("b"), ["a.jpg", "y.txt"])
        XCTAssertEqual(s.b.list.statusBar.messageText, "„a.jpg“ abgelegt. „b.jpg“ ist nicht angekommen.")
        waitUntil { s.b.list.statusBar.jobView.text == nil }
        entry.finish()
    }

    func testTheCrossInTheStatusBarFinishesAReceptionInEveryWindow() throws {
        let s = try setup()
        XCTAssertTrue(drop(s.drag([FakePromise([], names: [], types: 2)], on: s.b), on: s.b))
        waitUntil { s.a.list.statusBar.jobView.text == "Empfange 2 Dateien …" }
        XCTAssertEqual(s.b.list.statusBar.jobView.text, "Empfange 2 Dateien …")
        XCTAssertFalse(s.a.list.statusBar.jobView.isPauseShown, "a reception cannot be paused")
        s.a.list.statusBar.jobView.press(.cancel) {}
        done(s)
        waitUntil { s.b.list.statusBar.jobView.text == nil && s.a.list.statusBar.jobView.text == nil }
        XCTAssertEqual(s.names("b"), ["y.txt"])
        XCTAssertEqual(s.b.list.statusBar.messageText, "2 Dateien wurden nicht geliefert.")
        XCTAssertEqual(s.services.receptions.count, 0)
    }

    func testAReceptionWithoutAnyCallbackCanBeFinished() throws {
        let s = try setup()
        XCTAssertTrue(drop(s.drag([FakePromise([], names: [], types: 2)], on: s.b), on: s.b))
        waitUntil { s.b.list.statusBar.jobView.text == "Empfange 2 Dateien …" }
        let entry = try XCTUnwrap(s.services.receptions.entries.first)
        XCTAssertEqual(entry.expected, 2)
        entry.finish()
        done(s)
        XCTAssertEqual(s.names("b"), ["y.txt"])
        XCTAssertEqual(s.b.list.statusBar.messageText, "2 Dateien wurden nicht geliefert.")
        XCTAssertNil(s.center.undoAction)
    }

    func testNamesFromAnotherAppAreShownAsGiven() {
        XCTAssertEqual(Strings.notDelivered(["a/b:c.jpg"]), "„a/b:c.jpg“ ist nicht angekommen.")
        XCTAssertEqual(Strings.notDelivered(["x/y", "..", "z"]), "Nicht angekommen: „x/y“, „..“ und „z“.")
    }

    // MARK: - What the mouse shows

    func testTheOperationShownLiesInsideTheMaskOfTheSource() throws {
        let s = try setup()
        let cases: [(NSDragOperation, NSDragOperation)] = [
            (FakeDrag.none, .copy), (FakeDrag.option, .copy), (FakeDrag.command, .generic), (.move, []), (.link, []),
        ]
        for (mask, expected) in cases {
            let drag = s.drag([FakePromise([.file("a.jpg")])], on: s.b, mask: mask)
            XCTAssertEqual(settled(s.b, drag), expected, "\(mask)")
        }
        let command = s.drag([FakePromise([.file("a.jpg")])], on: s.b, mask: FakeDrag.command)
        XCTAssertEqual(settled(s.b, command), .generic)
        XCTAssertTrue(s.b.list.tableView(s.b.list.table, acceptDrop: command, row: -1, dropOperation: .on))
        waitUntil { s.exists("b/a.jpg") }
        done(s)
    }

    /// The answer of the list once the lookup for its folder is in.
    private func settled(_ window: BrowserWindowController, _ drag: FakeDrag) -> NSDragOperation {
        let list = window.list
        var result: NSDragOperation = []
        let update = { result = list.tableView(list.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on) }
        update()
        waitUntil { update(); return !window.drops.isAskingAny(drag) }
        update()
        return result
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
