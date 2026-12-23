import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// A throwaway folder that removes itself on `deinit`, and at the latest when the test ends (`TestFolders`).
final class Scratch {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("finderchen-ui-test-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        TestFolders.register(url)
    }

    /// Pasteboards made for the test, released with it.
    private var pasteboards: [NSPasteboard] = []

    deinit {
        TestFolders.remove(url)
        pasteboards.forEach { $0.releaseGlobally() }
    }

    /// A pasteboard of its own: no test touches the general one.
    func pasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboards.append(pasteboard)
        return pasteboard
    }

    @discardableResult
    func folder(_ path: String) throws -> URL {
        let folder = url.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @discardableResult
    func file(_ path: String, size: Int = 0) throws -> URL {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: size).write(to: file)
        return file
    }
}

@MainActor
func waitUntil(_ timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    XCTAssertTrue(condition(), "timed out", file: file, line: line)
}

/// Returns once everything that was queued on the main queue before the call has run. Proves nothing about work on
/// other threads, which hands its result to the main queue later.
@MainActor
func drainMainQueue(file: StaticString = #filePath, line: UInt = #line) {
    var drained = false
    DispatchQueue.main.async { drained = true }
    waitUntil(file: file, line: line) { drained }
}

final class OpenerLog {
    var urls: [URL] = []
    /// What was opened with a chosen application.
    var with: [(urls: [URL], app: URL)] = []
}

/// A Trash inside the scratch folder: moves an item there under a free name. The user's own Trash is out of
/// reach of every test.
struct FakeTrasher: Trasher {
    let folder: URL

    func trash(_ url: URL) throws -> URL {
        var target = folder.appendingPathComponent(url.lastPathComponent)
        var number = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(number) \(url.lastPathComponent)")
            number += 1
        }
        try FileMover.move(url, to: target)
        return target
    }
}

/// Stands in for the Finder: records every request and answers with `reply`. With `trash`, it moves the items into
/// it first, with the rights the user lacks (as the Finder does after the system's release). Never the real Finder.
final class FakeFinder: FinderTrasher, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [[URL]] = []
    private let reply: FinderReply
    private let trash: URL?

    init(reply: FinderReply = .failed(code: 0, text: nil), into trash: URL? = nil) {
        self.reply = reply
        self.trash = trash
    }

    var requests: [[URL]] {
        lock.lock()
        defer { lock.unlock() }
        return made
    }

    func trash(_ urls: [URL]) -> FinderReply {
        lock.lock()
        made.append(urls)
        lock.unlock()
        guard let trash else { return reply }
        for url in urls {
            // A folder the user may not change cannot leave its parent: the Finder gets the rights for the move.
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            let target = trash.appendingPathComponent(url.lastPathComponent)
            chmod(url.path, 0o755)
            rename(url.path, target.path)
            chmod(FileManager.default.fileExists(atPath: target.path) ? target.path : url.path, info.st_mode & 0o7777)
        }
        return reply
    }
}

/// Stands in for Launch Services: knows the applications a test puts in (none by default) and records every change
/// of a default. A change is accepted at once, or waits for `answer` when made with `asks`. Never the user's.
final class FakeApps: AppRegistry, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [(app: URL, type: UTType)] = []
    private let known: [UTType: [AppInfo]]
    private var defaults: [UTType: AppInfo]
    private let asks: Bool
    private var question: CheckedContinuation<Bool, Never>?
    /// Holds every look at an application until it is signalled, like an application on a drive that hangs.
    var infoGate: DispatchSemaphore?

    init(_ known: [UTType: [AppInfo]] = [:], defaults: [UTType: AppInfo] = [:], asks: Bool = false) {
        self.known = known
        self.defaults = defaults
        self.asks = asks
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    var changes: [(app: URL, type: UTType)] { locked { made } }
    /// The system's question is open.
    var isAsking: Bool { locked { question != nil } }

    /// Answers the open question as the user would: "Verwenden" or "Behalten".
    func answer(accept: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let open = locked {
            defer { question = nil }
            return question
        }
        guard let open else { return XCTFail("no question is open", file: file, line: line) }
        open.resume(returning: accept)
    }

    /// Launch Services is never asked on the main thread.
    private func offMainThread(_ call: StaticString = #function) {
        if Thread.isMainThread { XCTFail("\(call) was called on the main thread") }
    }

    func apps(for type: UTType) -> [AppInfo] {
        offMainThread()
        return known[type] ?? []
    }

    func defaultApp(for type: UTType) -> AppInfo? {
        offMainThread()
        return locked { defaults[type] }
    }

    func info(of app: URL) -> AppInfo {
        offMainThread()
        if let infoGate {
            infoGate.wait()
            infoGate.signal()
        }
        return known.values.joined().first { $0.url == app }
            ?? AppInfo(url: app, bundleID: nil, name: app.deletingPathExtension().lastPathComponent, version: nil)
    }

    func setDefault(_ app: URL, for type: UTType) async throws {
        let new = info(of: app)
        locked { made.append((app, type)) }
        if asks {
            let accepted = await withCheckedContinuation { continuation in locked { question = continuation } }
            guard accepted else {
                // What the system reports for "Behalten".
                let cause = NSError(domain: NSOSStatusErrorDomain, code: -128)
                throw CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: cause])
            }
        }
        locked { defaults[type] = new }
    }
}

/// Stands in for the user's standard file manager: holds the entry a test puts in. Never the user's.
final class FakeViewer: FileManagerRegistry, @unchecked Sendable {
    private let lock = NSLock()
    private var entry: String?

    init(_ entry: String? = nil) { self.entry = entry }

    func fileViewer() -> FileViewerEntry {
        if Thread.isMainThread { XCTFail("fileViewer was called on the main thread") }
        lock.lock()
        defer { lock.unlock() }
        return entry.map(FileViewerEntry.app) ?? .absent
    }

    func setFileViewer(_ bundleID: String?) -> Bool {
        if Thread.isMainThread { XCTFail("setFileViewer was called on the main thread") }
        lock.lock()
        defer { lock.unlock() }
        entry = bundleID
        return true
    }
}

/// Services that touch nothing outside the scratch folder: own settings folder, own pasteboard,
/// an opener that only records, a Trash, a Finder and registries of applications and the file manager of their own.
@MainActor
func testServices(
    _ scratch: Scratch, opened: OpenerLog = OpenerLog(), finder: FakeFinder = FakeFinder(), apps: FakeApps = FakeApps(),
    viewer: FakeViewer = FakeViewer(), app: URL = Bundle.main.bundleURL, bundleID: String? = Bundle.main.bundleIdentifier
) throws -> Services {
    let support = try scratch.folder("support")
    var services = Services.make(
        supportDirectory: support, trasher: FakeTrasher(folder: try scratch.folder("trash")), finder: finder,
        apps: apps, viewer: viewer, pasteboard: scratch.pasteboard(), app: app, bundleID: bundleID)
    services.home = try scratch.folder("home")
    services.opener = { opened.urls.append($0) }
    services.launchCheck = { items, answer in answer(items.map { _ in nil }) }
    services.openWith = { opened.with.append(($0, $1)) }
    services.chooseApp = { _, answer in answer(nil) }
    services.chooseFolder = { _, answer in answer(nil) }
    services.announce = { _, _ in }
    services.appIcon = { _ in
        if Thread.isMainThread { XCTFail("appIcon was called on the main thread") }
        return NSImage(size: NSSize(width: 16, height: 16))
    }
    services.freeSpace = { _ in 4_321_000 }
    services.isNetwork = { _ in false }
    // The sidebar neither lists the real drives nor checks real favorites, and can never eject
    // anything: tests that look at those replace these.
    services.favorites.value = Favorites(folders: [])
    services.volumes = { [] }
    services.eject = { volume in throw EjectError(volumeName: volume.name, reason: .notEjectable) }
    // Every folder of the scratch folder lies on one device: the volumes of a test are told apart by path only.
    services.folderDevice = { _ in nil }
    // No dialog ever reaches the screen: tests read and answer them here.
    services.dialogs = DialogQueue(presenter: RecordingPresenter())
    services.renameBubble = { RecordingBubble() }
    return services
}

/// Stands in for the bubble at a rename field: records what it says, never shows a popover.
@MainActor
final class RecordingBubble: RenameBubble {
    /// The text shown now; nil when closed.
    private(set) var text: String?
    private(set) var shown: [String] = []
    private(set) weak var anchor: NSView?

    /// False: shows nothing, as the popover in a window that is not on screen.
    var canShow = true

    var isShown: Bool { text != nil }

    func show(_ text: String, at field: NSView) -> Bool {
        guard canShow else { return false }
        self.text = text
        shown.append(text)
        anchor = field
        return true
    }

    func close() { text = nil }
}

extension RenameSession {
    /// What the bubble of this field says now, in tests.
    var bubbleText: String? { (bubble as? RecordingBubble)?.text }
}

/// Stands in for the sheets: records every dialog with the window it was meant for, and answers it on request.
@MainActor
final class RecordingPresenter: DialogPresenter {
    final class Shown: DialogHandle {
        let content: DialogContent
        weak var window: NSWindow?
        /// Whether it was meant for a window at all (else a free panel).
        let onWindow: Bool
        private(set) var isClosed = false
        private let answer: (DialogAnswer) -> Void

        init(content: DialogContent, window: NSWindow?, answer: @escaping (DialogAnswer) -> Void) {
            self.content = content
            self.window = window
            onWindow = window != nil
            self.answer = answer
        }

        func close() { isClosed = true }

        private(set) var broughtToFront = 0
        func bringToFront() { broughtToFront += 1 }

        /// Like a click on the button with this answer.
        func press(_ choice: DialogChoice, forAll: Bool = false) { answer(DialogAnswer(choice: choice, forAll: forAll)) }
    }

    private(set) var shown: [Shown] = []
    var open: [Shown] { shown.filter { !$0.isClosed } }

    func present(_ content: DialogContent, on window: NSWindow?, answer: @escaping (DialogAnswer) -> Void) -> DialogHandle {
        let entry = Shown(content: content, window: window, answer: answer)
        shown.append(entry)
        return entry
    }
}

extension Services {
    /// The dialogs of `testServices`.
    var recorded: RecordingPresenter { dialogs.presenter as! RecordingPresenter }
    /// No job runs and every window has shown the end of its jobs (message, sheet, selection). The center alone
    /// is idle a turn before that.
    var isSettled: Bool { operations.jobs.isEmpty && dialogs.unshownEnds == 0 }
}

extension BrowserWindowController {
    /// Waits until the rows of `folder` are on screen.
    func waitForRows(of folder: URL, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil(file: file, line: line) {
            model.folder.isSamePlace(as: folder) && model.requestedFolder.isSamePlace(as: folder) && model.state == .loaded
        }
    }
}

extension NSMenu {
    /// Runs the action of an item at once. `performActionForItem(at:)` does nothing before NSApplication exists (a test run alone), which made results depend on the order of tests
    @MainActor
    func fire(at index: Int) {
        let item = items[index]
        guard let action = item.action else { return }
        NSApplication.shared.sendAction(action, to: item.target, from: item)
    }
}
