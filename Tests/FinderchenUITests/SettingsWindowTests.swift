import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Stands in for both places the switch reads and changes. Never the system.
private final class FakeEntries: AppRegistry, FileManagerRegistry, @unchecked Sendable {
    static let id = "test.own"
    static let own = URL(fileURLWithPath: "/Applications/Own.app", isDirectory: true)

    private let lock = NSLock()
    private var folders: Bool
    private var entry: FileViewerEntry
    private var stores: Bool
    private let asks: Bool
    private var question: CheckedContinuation<Bool, Never>?
    /// For the next reads, in order; `nil` lets one pass.
    private var gates: [DispatchSemaphore?] = []
    private var readCount = 0

    /// `asks`: a change for folders waits for `answer`. `stores`: false refuses every change of the file viewer.
    init(folders: Bool = false, _ entry: FileViewerEntry = .absent, asks: Bool = false, stores: Bool = true) {
        self.folders = folders
        self.entry = entry
        self.asks = asks
        self.stores = stores
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    private func offMainThread(_ call: StaticString = #function) {
        if Thread.isMainThread { XCTFail("\(call) was called on the main thread") }
    }

    /// How often the file viewer was read: once for each state.
    var reads: Int { locked { readCount } }
    var isAsking: Bool { locked { question != nil } }

    func set(folders: Bool, _ entry: FileViewerEntry) {
        locked {
            self.folders = folders
            self.entry = entry
        }
    }

    func answer(accept: Bool) {
        locked {
            defer { question = nil }
            return question
        }?.resume(returning: accept)
    }

    /// The next read that is not held yet takes its answer at once and gives it only after a signal.
    func holdNextRead() -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        locked { gates.append(gate) }
        return gate
    }

    /// Lets `count` reads pass and holds the one after them.
    func holdRead(afterNext count: Int) -> DispatchSemaphore {
        locked { gates += Array(repeating: nil, count: count) }
        return holdNextRead()
    }

    func fileViewer() -> FileViewerEntry {
        offMainThread()
        let (answer, gate) = locked {
            readCount += 1
            return (entry, gates.isEmpty ? nil : gates.removeFirst())
        }
        gate?.wait()
        return answer
    }

    func setFileViewer(_ bundleID: String?) -> Bool {
        offMainThread()
        return locked {
            if stores { entry = bundleID.map(FileViewerEntry.app) ?? .absent }
            return stores
        }
    }

    func apps(for type: UTType) -> [AppInfo] { [] }

    func defaultApp(for type: UTType) -> AppInfo? {
        offMainThread()
        return info(of: locked { folders } ? Self.own : FileManagerSwitch.finder)
    }

    func info(of app: URL) -> AppInfo {
        AppInfo(url: app, bundleID: app == Self.own ? Self.id : "test.finder", name: "", version: nil)
    }

    func setDefault(_ app: URL, for type: UTType) async throws {
        if asks {
            let accepted = await withCheckedContinuation { continuation in locked { question = continuation } }
            guard accepted else {
                let cause = NSError(domain: NSOSStatusErrorDomain, code: -128)
                throw CocoaError(.fileReadUnknown, userInfo: [NSUnderlyingErrorKey: cause])
            }
        }
        locked { folders = app == Self.own }
    }
}

/// The settings window, never on screen. `ReachGuard` fails any test that reaches the user's own entries.
@MainActor
final class SettingsWindowTests: XCTestCase {
    private typealias State = FileManagerSwitch.State

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        SoundGuard.install()
    }

    @MainActor
    private final class Setup {
        let scratch: Scratch
        let entries: FakeEntries
        var services: Services
        private(set) var said: [String] = []
        private(set) lazy var manager = WindowManager(services: services, showsWindows: false)

        init(_ entries: FakeEntries = FakeEntries(), app: URL = FakeEntries.own) throws {
            scratch = try Scratch()
            self.entries = entries
            services = try testServices(scratch)
            let change = DefaultAppChange(registry: entries)
            services.defaultAppChange = change
            services.fileManagerSwitch = FileManagerSwitch(
                app: app, bundleID: FakeEntries.id, apps: entries, viewer: entries, change: change)
            try FileManager.default.createDirectory(at: services.downloads, withIntermediateDirectories: true)
            services.announce = { [weak self] text, _ in self?.said.append(text) }
        }

        /// Waits until `count` more reads of the state have ended and whatever they answered has arrived.
        func finish(_ count: Int = 1, after signal: () -> Void) {
            let finished = services.fileManagerReads.finishedForTests
            signal()
            waitUntil { services.fileManagerReads.finishedForTests >= finished + count }
            drainMainQueue()
        }

        /// The window with the state it reads when it opens.
        func open(line: UInt = #line) -> SettingsWindow {
            let settings = manager.showSettings()
            waitUntil(line: line) { !settings.fileManagerToggle.isHidden && settings.fileManagerToggle.isEnabled }
            return settings
        }
    }

    private func becomeActive() {
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApplication.shared)
    }

    private func text(on: Bool) -> String { Strings.fileManager(State(folders: on, reveals: on)) }

    // MARK: - The window

    func testASecondCallBringsTheSameWindow() throws {
        let s = try Setup()
        let delegate = AppDelegate()
        delegate.begin(with: s.manager)
        delegate.showSettings(nil)
        let first = try XCTUnwrap(s.manager.settingsWindow)
        delegate.showSettings(nil)
        XCTAssertTrue(s.manager.settingsWindow === first)
        first.close()
        delegate.showSettings(nil)
        XCTAssertTrue(s.manager.settingsWindow === first)
        XCTAssertEqual(first.window?.title, "Einstellungen")
        XCTAssertEqual(first.window?.isVisible, false, "no test shows a window")
    }

    func testItCountsAsNoWindow() throws {
        let s = try Setup()
        let settings = s.open()
        XCTAssertTrue(s.manager.controllers.isEmpty)
        XCTAssertNil(s.manager.frontWindow)
        XCTAssertNil(s.manager.dialogWindow)
        XCTAssertNil(s.manager.frontController)
        XCTAssertFalse(s.manager.hasWindowOnScreen)
        s.manager.saveState()
        XCTAssertTrue(s.services.windows.value.isEmpty)
        XCTAssertEqual(settings.window?.isRestorable, false)
        XCTAssertTrue(s.manager.handleReopen(), "a click on the Dock icon opens a browser window")
        XCTAssertEqual(s.manager.controllers.count, 1)
        XCTAssertEqual(s.manager.quitter.shouldTerminate(), .terminateNow)
    }

    /// While it is key it is the main window too, and the menu reaches only what it takes itself.
    func testFileCommandsDoNotReachAnyWindowThroughIt() throws {
        let s = try Setup()
        let settings = s.open()
        let window = try XCTUnwrap(settings.window)
        XCTAssertFalse(window is NSPanel, "a panel would leave the browser window behind it main")
        XCTAssertTrue(window.styleMask.contains(.closable), "⌘W")
        var taken: [String] = []
        func look(_ menu: NSMenu) {
            for item in menu.items {
                if let submenu = item.submenu { look(submenu) }
                guard let action = item.action else { continue }
                var responder: NSResponder? = window
                while let current = responder {
                    if current.responds(to: action), action != #selector(NSResponder.selectAll(_:)) {
                        taken.append(item.title)
                        break
                    }
                    responder = current.nextResponder
                }
            }
        }
        look(MainMenu.build())
        XCTAssertEqual(
            Set(taken), [Strings.showHiddenFiles, Strings.closeWindow, Strings.minimize, Strings.zoom])
    }

    func testAKeyNothingTakesBeepsThroughTheOnePlace() throws {
        let beeps = ExpectedBeeps(self)
        let window = try XCTUnwrap(try Setup().open().window)
        window.makeFirstResponder(nil)
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12)))
        XCTAssertEqual(beeps.count, 1)
    }

    func testEveryElementHasALabel() throws {
        let s = try Setup(FakeEntries(folders: true))
        let settings = s.open()
        XCTAssertEqual(settings.fileManagerToggle.accessibilityLabel(), Strings.standardFileManager)
        XCTAssertEqual(settings.folderPopup.accessibilityLabel(), Strings.newWindowsOpenIn)
        XCTAssertEqual(settings.hiddenFilesBox.title, Strings.showHiddenFiles)
        XCTAssertEqual(settings.backToFinder.title, Strings.backToFinder)
        XCTAssertFalse(settings.backToFinder.isHidden)
        for control in [settings.fileManagerToggle, settings.backToFinder, settings.hiddenFilesBox, settings.folderPopup] {
            XCTAssertFalse(control.refusesFirstResponder)
        }
    }

    // MARK: - Hidden files

    func testHiddenFilesAreOneSettingWithTheMenu() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        try s.scratch.file("a/.secret")
        let windows = [s.manager.newWindow(at: folder), s.manager.newWindow(at: folder)]
        windows.forEach { $0.waitForRows(of: folder) }
        let settings = s.open()
        XCTAssertEqual(settings.hiddenFilesBox.state, .off)
        settings.hiddenFilesBox.performClick(nil)
        XCTAssertTrue(s.services.view.value.showHidden)
        for window in windows { waitUntil { window.model.rows.map(\.name) == [".secret"] } }
        windows[0].toggleHiddenFiles(nil)
        XCTAssertEqual(settings.hiddenFilesBox.state, .off, "the open window follows the menu")
        // ⇧⌘. while the settings are in front.
        let item = NSMenuItem(title: "", action: #selector(BrowserActions.toggleHiddenFiles(_:)), keyEquivalent: "")
        let validator = try XCTUnwrap(settings as Any as? NSMenuItemValidation)
        XCTAssertTrue(validator.validateMenuItem(item))
        XCTAssertEqual(item.state, .off)
        _ = (settings as NSObject).perform(try XCTUnwrap(item.action), with: nil)
        XCTAssertEqual(settings.hiddenFilesBox.state, .on)
        XCTAssertTrue(validator.validateMenuItem(item))
        XCTAssertEqual(item.state, .on)
        for window in windows { waitUntil { window.model.rows.map(\.name) == [".secret"] } }
    }

    // MARK: - The folder for new windows

    private func pick(_ title: String, in settings: SettingsWindow, line: UInt = #line) {
        guard let index = settings.folderPopup.itemArray.firstIndex(where: { $0.title == title }) else {
            return XCTFail("no entry \(title)", line: line)
        }
        settings.folderPopup.selectItem(at: index)
        settings.folderPopup.sendAction(settings.folderPopup.action, to: settings.folderPopup.target)
    }

    private func titles(_ settings: SettingsWindow) -> [String] {
        settings.folderPopup.itemArray.filter { !$0.isSeparatorItem }.map(\.title)
    }

    func testChoosingAFolderForNewWindows() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("Projekte")
        var asked: [(window: NSWindow?, answer: (URL?) -> Void)] = []
        s.services.chooseFolder = { asked.append(($0, $1)) }
        let settings = s.open()
        XCTAssertEqual(titles(settings), ["Downloads", "Benutzerordner", "Anderer Ordner…"])
        XCTAssertEqual(settings.folderPopup.titleOfSelectedItem, "Downloads")

        pick("Anderer Ordner…", in: settings)
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(asked[0].window === settings.window)
        XCTAssertEqual(settings.folderPopup.titleOfSelectedItem, "Downloads", "nothing is chosen yet")
        asked[0].answer(nil)
        XCTAssertNil(s.services.view.value.newWindowFolder, "cancelled")
        XCTAssertEqual(settings.folderPopup.titleOfSelectedItem, "Downloads")

        pick("Anderer Ordner…", in: settings)
        asked[1].answer(folder)
        XCTAssertEqual(s.services.view.value.newWindowFolder, folder)
        XCTAssertEqual(settings.folderPopup.titleOfSelectedItem, "Projekte")

        pick("Benutzerordner", in: settings)
        XCTAssertEqual(s.services.view.value.newWindowFolder, s.services.home)
        XCTAssertEqual(titles(settings), ["Downloads", "Benutzerordner", "Projekte", "Anderer Ordner…"], "still offered")
        pick("Projekte", in: settings)
        XCTAssertEqual(s.services.view.value.newWindowFolder, folder)
        pick("Downloads", in: settings)
        XCTAssertNil(s.services.view.value.newWindowFolder)

        pick("Anderer Ordner…", in: settings)
        asked[2].answer(s.services.downloads)
        XCTAssertNil(s.services.view.value.newWindowFolder, "Downloads by the panel is Downloads")
        XCTAssertEqual(settings.folderPopup.titleOfSelectedItem, "Downloads")
    }

    func testAChosenFolderNamedLikeAFixedEntrySaysWhereItIs() throws {
        let s = try Setup()
        s.services.view.value.newWindowFolder = URL(fileURLWithPath: "/demo/Downloads", isDirectory: true)
        let settings = s.open()
        XCTAssertEqual(settings.folderPopup.titleOfSelectedItem, "Downloads (/demo)")
        XCTAssertEqual(settings.folderPopup.numberOfItems, 5)
        XCTAssertEqual(
            Strings.chosenFolder(URL(fileURLWithPath: "/demo/a:b/Downloads", isDirectory: true)), "Downloads (/demo/a/b)",
            "a colon on disk is a slash to the user")
    }

    func testAMissingFolderStaysWithAHint() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("Projekte")
        s.services.folderExists = { url in
            if Thread.isMainThread { XCTFail("a folder was checked on the main thread") }
            return Services.isFolder(url)
        }
        s.services.view.value.newWindowFolder = folder
        let settings = s.open()
        XCTAssertEqual(settings.folderText.stringValue, Strings.newWindowsNote)
        try FileManager.default.removeItem(at: folder)
        becomeActive()
        waitUntil { settings.folderText.stringValue == Strings.newWindowFolderMissing }
        XCTAssertEqual(s.services.view.value.newWindowFolder, folder)
        XCTAssertEqual(settings.folderPopup.titleOfSelectedItem, "Projekte")
        try s.scratch.folder("Projekte")
        becomeActive()
        waitUntil { settings.folderText.stringValue == Strings.newWindowsNote }
        try FileManager.default.removeItem(at: folder)
        becomeActive()
        waitUntil { settings.folderText.stringValue == Strings.newWindowFolderMissing }
        pick("Benutzerordner", in: settings)
        XCTAssertEqual(settings.folderText.stringValue, Strings.newWindowsNote, "the hint was about the other folder")
    }

    func testAFolderThatDoesNotAnswerSaysSo() throws {
        let s = try Setup()
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        s.services.checkTimeout = 0.05
        s.services.folderExists = { url in
            if url.path == "/Volumes/Stick" { held.wait() }
            return true
        }
        s.services.view.value.newWindowFolder = URL(fileURLWithPath: "/Volumes/Stick", isDirectory: true)
        let settings = s.open()
        waitUntil { settings.folderText.stringValue == Strings.newWindowFolderSilent }
        XCTAssertEqual(settings.folderPopup.titleOfSelectedItem, "Stick")
    }

    // MARK: - The switch

    func testTheSwitchClaimsNothingUntilTheStateIsRead() throws {
        let s = try Setup(FakeEntries(folders: true, .app(FakeEntries.id)))
        let gate = s.entries.holdNextRead()
        let settings = s.manager.showSettings()
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.readingFileManager)
        gate.signal()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        XCTAssertTrue(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
        XCTAssertTrue(settings.backToFinder.isHidden)
        // Closed and opened again it may be another state.
        settings.close()
        let second = s.entries.holdNextRead()
        s.manager.showSettings()
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        second.signal()
        waitUntil { !settings.fileManagerToggle.isHidden }
    }

    func testAChangeFromOutsideShowsWhenTheAppComesToTheFront() throws {
        let s = try Setup()
        let settings = s.open()
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        s.entries.set(folders: true, .app(FakeEntries.id))
        becomeActive()
        waitUntil { settings.fileManagerToggle.state == .on }
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
        settings.close()
        let reads = s.entries.reads
        becomeActive()
        s.manager.showSettings()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(s.entries.reads, reads + 1, "a closed window reads nothing")
    }

    /// The second read waits for the first, whose answer is from before the change outside: it is read once more.
    func testALateAnswerDoesNotStandForANewerRead() throws {
        let s = try Setup()
        let late = s.entries.holdNextRead()
        let settings = s.manager.showSettings()
        waitUntil { s.entries.reads == 1 }
        s.entries.set(folders: true, .app(FakeEntries.id))
        for _ in 0..<5 { becomeActive() }
        s.finish(2) { late.signal() }
        XCTAssertEqual(s.entries.reads, 2, "reads that hang do not pile up")
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
    }

    func testWithoutAnAnswerInTimeItSaysSoAndShowsALateOne() throws {
        let s = try Setup()
        s.services.checkTimeout = 0.05
        let late = s.entries.holdNextRead()
        let settings = s.manager.showSettings()
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.readingFileManager)
        waitUntil { settings.fileManagerText.stringValue == Strings.fileManagerSilent }
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        late.signal()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: false))
        // A state shown earlier is no longer certain either.
        let second = s.entries.holdNextRead()
        becomeActive()
        waitUntil { settings.fileManagerText.stringValue == Strings.fileManagerSilent }
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        second.signal()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(s.said, [], "only the end of a change is said")
    }

    func testNotInstalledWithoutAnAnswerItSaysBoth() throws {
        let s = try Setup(app: URL(fileURLWithPath: "/demo/Own.app", isDirectory: true))
        s.services.checkTimeout = 0.05
        let late = s.entries.holdNextRead()
        defer { late.signal() }
        let settings = s.manager.showSettings()
        waitUntil {
            settings.fileManagerText.stringValue == Strings.fileManagerNotInstalled(nil) + " " + Strings.fileManagerSilent
        }
        XCTAssertFalse(settings.fileManagerToggle.isHidden, "off limits, whatever the answer will be")
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
    }

    /// Also not when the read after the change would join it.
    func testAReadThatHangsSinceBeforeAChangeIsNotUsedAfterIt() throws {
        let s = try Setup(FakeEntries(asks: true))
        let settings = s.open()
        let reads = s.entries.reads
        s.entries.set(folders: false, .app(FakeEntries.id))
        let late = s.entries.holdNextRead()
        becomeActive()
        waitUntil { s.entries.reads == reads + 1 }
        s.entries.set(folders: false, .absent)
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        s.entries.answer(accept: false)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertTrue(settings.fileManagerText.stringValue.hasSuffix(text(on: false)))
        s.finish { late.signal() }
        XCTAssertTrue(settings.fileManagerText.stringValue.hasSuffix(text(on: false)))
        XCTAssertTrue(settings.backToFinder.isHidden)
    }

    func testAfterDecliningTheReadHasATimeLimitToo() throws {
        let s = try Setup(FakeEntries(asks: true))
        s.services.checkTimeout = 0.05
        let settings = s.manager.showSettings()
        waitUntil { settings.fileManagerToggle.isEnabled && !settings.fileManagerToggle.isHidden }
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        let entry = s.entries.holdRead(afterNext: 1)
        defer { entry.signal() }
        s.entries.answer(accept: false)
        waitUntil { settings.fileManagerText.stringValue.hasSuffix(Strings.fileManagerSilent) }
        XCTAssertTrue(settings.fileManagerText.stringValue.hasPrefix("Du hast für Ordner das bisherige Programm behalten"))
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        XCTAssertEqual(s.said, [settings.fileManagerText.stringValue])
    }

    func testTurningOnWaitsForTheAnswer() throws {
        let s = try Setup(FakeEntries(asks: true))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerToggle.state, .on, "where the user put it")
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.changingFileManager(on: true))
        waitUntil { s.entries.isAsking }
        let reads = s.entries.reads
        becomeActive()
        s.entries.answer(accept: true)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(s.entries.reads, reads + 2, "only the change itself reads, twice after the answer")
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
    }

    /// An answer that was on its way when the change began is older than the change.
    func testAReadFromBeforeTheChangeIsDropped() throws {
        let s = try Setup(FakeEntries(asks: true))
        let settings = s.open()
        let late = s.entries.holdNextRead()
        let reads = s.entries.reads
        s.entries.set(folders: false, .app(FakeEntries.id))
        becomeActive()
        waitUntil { s.entries.reads == reads + 1 }
        s.entries.set(folders: false, .absent)
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        s.finish { late.signal() }
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.changingFileManager(on: true))
        s.entries.answer(accept: true)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
    }

    func testItWaitsBehindAnotherChange() throws {
        let s = try Setup(FakeEntries(asks: true))
        let settings = s.open()
        let change = s.services.defaultAppChange
        let app = AppInfo(url: URL(fileURLWithPath: "/demo/Other.app"), bundleID: "test.other", name: "Other", version: nil)
        Task { _ = await change.run(app, types: [.pdf], files: [], timeLimit: 1) }
        waitUntil { s.entries.isAsking }
        settings.fileManagerToggle.performClick(nil)
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.changingFileManager(on: true))
        s.entries.answer(accept: false)
        waitUntil { s.entries.isAsking }
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        s.entries.answer(accept: true)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
    }

    func testDecliningGoesBack() throws {
        let s = try Setup(FakeEntries(asks: true))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        s.entries.answer(accept: false)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertEqual(
            settings.fileManagerText.stringValue,
            "Du hast für Ordner das bisherige Programm behalten, deshalb wurde nichts geändert. " + text(on: false))
    }

    func testTheEndOfAChangeIsAnnouncedAndTheSwitchExplainsItself() throws {
        let s = try Setup(FakeEntries(asks: true))
        let settings = s.open()
        XCTAssertEqual(settings.fileManagerToggle.accessibilityHelp(), text(on: false))
        XCTAssertEqual(s.said, [])
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        XCTAssertEqual(s.said, [])
        s.entries.answer(accept: false)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(s.said, [settings.fileManagerText.stringValue])
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        s.entries.answer(accept: true)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(s.said.count, 2)
        XCTAssertEqual(s.said.last, text(on: true))
        XCTAssertEqual(settings.fileManagerToggle.accessibilityHelp(), text(on: true))
    }

    func testTurningOffSaysItStays() throws {
        let s = try Setup(FakeEntries(folders: true, .app(FakeEntries.id)))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertEqual(
            settings.fileManagerText.stringValue,
            try XCTUnwrap(Strings.fileManagerEnd(.done, on: false)) + " " + text(on: false))
        // What the end said is over once something else changes the state.
        s.entries.set(folders: true, .app(FakeEntries.id))
        becomeActive()
        waitUntil { settings.fileManagerToggle.state == .on }
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
    }

    /// Half on: the switch shows "off" and turns the rest on, the button gives the half back.
    func testBothWaysLeadOutOfTheHalfState() throws {
        let s = try Setup(FakeEntries(stores: false))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { settings.fileManagerToggle.isEnabled }
        let half = State(folders: true, reveals: false)
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertFalse(settings.backToFinder.isHidden)
        XCTAssertTrue(settings.backToFinder.isEnabled)
        XCTAssertEqual(
            settings.fileManagerText.stringValue, "Das Einschalten hat nicht ganz geklappt. " + Strings.fileManager(half))
        settings.backToFinder.performClick(nil)
        XCTAssertFalse(settings.backToFinder.isEnabled)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertTrue(settings.backToFinder.isHidden)
        XCTAssertEqual(settings.fileManagerToggle.state, .off)

        s.entries.set(folders: false, .app(FakeEntries.id))
        becomeActive()
        waitUntil { !settings.backToFinder.isHidden }
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        settings.fileManagerToggle.performClick(nil)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
    }

    func testAFailureShowsWhatIsTrue() throws {
        let s = try Setup(FakeEntries(folders: true, .app(FakeEntries.id), asks: true, stores: false))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        s.entries.answer(accept: false)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        XCTAssertEqual(settings.fileManagerText.stringValue, "Das Ausschalten hat nicht geklappt. " + text(on: true))
    }

    func testNotInstalledItIsOffLimitsWithTheReason() throws {
        let trial = URL(fileURLWithPath: "/demo/Own.app", isDirectory: true)
        let s = try Setup(app: trial)
        let settings = s.manager.showSettings()
        XCTAssertFalse(settings.fileManagerToggle.isHidden)
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.fileManagerNotInstalled(nil))
        s.entries.set(folders: true, .app(FakeEntries.id))
        becomeActive()
        waitUntil { settings.fileManagerText.stringValue.contains("trotzdem schon") }
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertTrue(settings.backToFinder.isHidden)
    }

    // MARK: - Closing during a change

    /// AppKit tells of the closing of a window only once while it was not on screen again, which it never is here.
    private func close(_ settings: SettingsWindow) {
        settings.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: settings.window))
    }

    func testClosingLeavesTheChangeRunning() throws {
        let s = try Setup(FakeEntries(asks: true))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        close(settings)
        let reads = s.entries.reads
        s.manager.showSettings()
        XCTAssertFalse(settings.fileManagerToggle.isHidden)
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.changingFileManager(on: true))
        XCTAssertEqual(s.entries.reads, reads)
        close(settings)
        s.entries.answer(accept: false)
        waitUntil { settings.endedChangesForTests == 1 }
        XCTAssertEqual(s.said, [], "a closed window says nothing")
        // The end is still said when the window opens again, with a state read anew.
        s.entries.set(folders: false, .app(FakeEntries.id))
        s.manager.showSettings()
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(
            settings.fileManagerText.stringValue,
            "Du hast für Ordner das bisherige Programm behalten, deshalb wurde nichts geändert. "
                + Strings.fileManager(State(folders: false, reveals: true)))
        close(settings)
        s.manager.showSettings()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(
            settings.fileManagerText.stringValue, Strings.fileManager(State(folders: false, reveals: true)), "said once")
    }

    /// Turns on or off and closes the settings before the answer.
    private func endClosed(_ s: Setup, accept: Bool) -> SettingsWindow {
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entries.isAsking }
        close(settings)
        s.entries.answer(accept: accept)
        waitUntil { settings.endedChangesForTests == 1 }
        return settings
    }

    private static let halfOn = "Das Einschalten hat nicht ganz geklappt. "
        + "Ordner aus anderen Programmen führen zu finderchen, „Im Finder zeigen“ nicht."

    func testAnEndThatWentWrongWithClosedSettingsIsSaidOnABrowserWindow() throws {
        let s = try Setup(FakeEntries(asks: true, stores: false))
        let window = s.manager.newWindow(at: try s.scratch.folder("a"))
        let settings = endClosed(s, accept: true)
        XCTAssertEqual(window.list.statusBar.messageText, Self.halfOn)
        XCTAssertTrue(window.list.statusBar.holdsStayingMessage)
        s.manager.showSettings()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(
            settings.fileManagerText.stringValue,
            "Das Einschalten hat nicht ganz geklappt. " + Strings.fileManager(State(folders: true, reveals: false)))

        let failed = try Setup(FakeEntries(folders: true, .app(FakeEntries.id), asks: true, stores: false))
        let other = failed.manager.newWindow(at: try failed.scratch.folder("a"))
        _ = endClosed(failed, accept: false)
        XCTAssertEqual(
            other.list.statusBar.messageText,
            "Das Ausschalten hat nicht geklappt. Ordner aus anderen Programmen und „Im Finder zeigen“ führen zu finderchen.")
    }

    func testWithoutABrowserWindowSuchAnEndWaitsForTheNextUnlessTheSettingsShowItFirst() throws {
        let s = try Setup(FakeEntries(asks: true, stores: false))
        _ = endClosed(s, accept: true)
        XCTAssertEqual(s.manager.pendingNotices, 1)
        let window = s.manager.newWindow(at: try s.scratch.folder("a"))
        XCTAssertEqual(window.list.statusBar.messageText, Self.halfOn)

        let seen = try Setup(FakeEntries(asks: true, stores: false))
        _ = endClosed(seen, accept: true)
        XCTAssertEqual(seen.manager.pendingNotices, 1)
        let settings = seen.manager.showSettings()
        XCTAssertTrue(settings.fileManagerText.stringValue.hasPrefix("Das Einschalten hat nicht ganz geklappt."))
        let later = seen.manager.newWindow(at: try seen.scratch.folder("a"))
        XCTAssertNil(later.list.statusBar.messageText, "not twice")
    }

    func testWithClosedSettingsAnEndAsTheUserChoseIsNotSaid() throws {
        for accept in [true, false] {
            let s = try Setup(FakeEntries(asks: true))
            let window = s.manager.newWindow(at: try s.scratch.folder("a"))
            _ = endClosed(s, accept: accept)
            XCTAssertNil(window.list.statusBar.messageText)
            XCTAssertEqual(s.manager.pendingNotices, 0)
        }
    }

    func testARunningChangeKeepsNothing() throws {
        let s = try Setup(FakeEntries(asks: true))
        weak var weakSettings: SettingsWindow?
        weak var weakWindow: NSWindow?
        autoreleasepool {
            let settings = SettingsWindow(services: s.services, switcher: s.services.fileManagerSwitch) {}
            settings.refresh()
            waitUntil { settings.fileManagerToggle.isEnabled && !settings.fileManagerToggle.isHidden }
            settings.fileManagerToggle.performClick(nil)
            waitUntil { s.entries.isAsking }
            weakSettings = settings
            weakWindow = settings.window
            settings.close()
        }
        waitUntil { weakSettings == nil && weakWindow == nil }
        s.entries.answer(accept: true)
        let switcher = s.services.fileManagerSwitch
        var isOn = false
        Task { @MainActor in
            while !isOn { isOn = await Task.detached { switcher.state().isOn }.value }
        }
        waitUntil { isOn }
    }

    // MARK: - Texts and layout

    private static let states = [true, false].flatMap { folders in
        [State(folders: folders, reveals: true), State(folders: folders, reveals: false),
         State(folders: folders, reveals: false, isRevealsKnown: false)]
    }

    /// Everything the switch can say: every state, after every end of a change that can lead to it.
    private var displays: [(name: String, display: SwitchDisplay)] {
        var all: [(String, SwitchDisplay)] = [("reading", SwitchDisplay(state: nil, change: nil, isInstalled: true))]
        for change in [nil, .ended(on: true, .declined), .ended(on: false, .declined)] as [SwitchDisplay.Change?] {
            all.append(("silent", SwitchDisplay(state: nil, isSilent: true, change: change, isInstalled: true)))
        }
        all.append(("silent, not installed", SwitchDisplay(state: nil, isSilent: true, change: nil, isInstalled: false)))
        for state in Self.states {
            var changes: [SwitchDisplay.Change?] = [nil]
            for on in [true, false] {
                changes.append(.running(on: on))
                for outcome in [.done, .declined, .partly(state), .failed(state), .notInstalled] as [FileManagerSwitch.Outcome] {
                    changes.append(.ended(on: on, outcome))
                }
            }
            for change in changes {
                all.append(("\(state) \(String(describing: change))", SwitchDisplay(state: state, change: change, isInstalled: true)))
            }
            all.append(("\(state) not installed", SwitchDisplay(state: state, change: nil, isInstalled: false)))
        }
        return all
    }

    func testEveryStateSaysWhatIsTrueAndWhatToDo() {
        for state in Self.states {
            let display = SwitchDisplay(state: state, change: nil, isInstalled: true)
            XCTAssertEqual(display.isOn, state.isOn)
            XCTAssertTrue(display.isEnabled && display.isShown)
            XCTAssertEqual(display.offersFinder, !state.isOn && (state.folders || state.reveals), "\(state)")
            XCTAssertEqual(
                display.text.contains("den Finder"), state.folders || state.reveals || state.isRevealsKnown,
                "what going back sets, unless there is nothing to turn off: \(display.text)")
            if !state.folders, !state.isRevealsKnown { XCTAssertFalse(display.text.contains("usschalten"), display.text) }
            XCTAssertEqual(display.text.contains("nicht feststellen"), !state.isRevealsKnown, display.text)
            XCTAssertEqual(display.text.contains("„Zurück zum Finder“"), display.offersFinder, display.text)
            let trial = SwitchDisplay(state: state, change: nil, isInstalled: false)
            XCTAssertFalse(trial.isOn || trial.isEnabled || trial.offersFinder)
            XCTAssertTrue(trial.text.contains("„Programme“"))
            XCTAssertEqual(trial.text.contains("trotzdem schon"), state.folders || state.reveals, trial.text)
        }
        XCTAssertEqual(Set(Self.states.map(Strings.fileManager)).count, Self.states.count, "each state its own words")
        for (name, display) in displays {
            XCTAssertFalse(display.text.isEmpty, name)
            XCTAssertFalse(display.text.contains("NSFileViewer"), name)
        }
    }

    func testTheEndForTheStatusBarSaysWhatIsTrueInTheWordsOfTheSettings() throws {
        for state in Self.states {
            for on in [true, false] {
                for (outcome, end) in [
                    (.partly(state), "hat nicht ganz geklappt."), (.failed(state), "hat nicht geklappt."),
                ] as [(FileManagerSwitch.Outcome, String)] {
                    let text = try XCTUnwrap(Strings.fileManagerUnseenEnd(outcome, on: on))
                    let start = "Das \(on ? "Ein" : "Aus")schalten \(end) "
                    XCTAssertTrue(text.hasPrefix(start), text)
                    let places = String(text.dropFirst(start.count))
                    XCTAssertTrue(Strings.fileManager(state).contains(places), "\(state): \(places)")
                    XCTAssertEqual(places.contains("nicht feststellen"), !state.isRevealsKnown, places)
                }
            }
        }
        for outcome in [.done, .declined, .notInstalled] as [FileManagerSwitch.Outcome] {
            XCTAssertNil(Strings.fileManagerUnseenEnd(outcome, on: true))
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    func testNothingIsCut() throws {
        let s = try Setup()
        let settings = s.open()
        let window = try XCTUnwrap(settings.window)
        let content = try XCTUnwrap(window.contentView)
        s.services.view.value.newWindowFolder = URL(
            fileURLWithPath: "/demo/" + String(repeating: "Ein sehr langer Ordnername ", count: 8), isDirectory: true)
        s.manager.viewSettingsChanged()
        waitUntil { settings.folderText.stringValue == Strings.newWindowFolderMissing }
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for (name, display) in displays {
                let top = window.frame.maxY
                settings.show(display)
                XCTAssertEqual(window.frame.maxY, top, accuracy: 0.5, "\(name): the title bar stays where it is")
                XCTAssertEqual(settings.fileManagerText.stringValue, display.text)
                content.layoutSubtreeIfNeeded()
                XCTAssertFalse(content.hasAmbiguousLayout, name)
                let inner = content.bounds.insetBy(dx: 16, dy: 16)
                for view in descendants(of: content) where !view.isHiddenOrHasHiddenAncestor {
                    guard view is NSControl || view is NSBox else { continue }
                    if view.superview is NSControl { continue }
                    let frame = view.convert(view.bounds, to: content)
                    XCTAssertTrue(inner.contains(frame), "\(name): \(type(of: view)) \(frame) beyond \(inner)")
                    if let field = view as? NSTextField, let cell = field.cell {
                        let needed = cell.cellSize(
                            forBounds: NSRect(x: 0, y: 0, width: field.frame.width, height: 100_000)).height
                        XCTAssertGreaterThanOrEqual(field.frame.height + 0.5, needed, "\(name): \(field.stringValue)")
                        XCTAssertEqual(field.textColor?.type, .catalog, "a system colour: \(field.stringValue)")
                    } else if let button = view as? NSButton, !(button is NSPopUpButton) {
                        XCTAssertGreaterThanOrEqual(button.frame.width + 0.5, button.intrinsicContentSize.width, name)
                    }
                }
                let frames = descendants(of: content)
                    .filter { $0 is NSControl && !($0.superview is NSControl) && !$0.isHiddenOrHasHiddenAncestor }
                    .map { $0.convert($0.bounds, to: content).insetBy(dx: 1, dy: 1) }
                for (index, frame) in frames.enumerated() {
                    XCTAssertFalse(frames[(index + 1)...].contains { $0.intersects(frame) }, "\(name): one covers another")
                }
            }
        }
    }
}
