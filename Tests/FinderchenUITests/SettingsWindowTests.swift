import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Stands in for the entry the switch reads and changes. Never the system.
private final class FakeEntry: FileManagerRegistry, @unchecked Sendable {
    static let id = "test.own"
    static let own = URL(fileURLWithPath: "/Applications/Own.app", isDirectory: true)

    private let lock = NSLock()
    private var entry: FileViewerEntry
    private let stores: Bool
    private let holds: Bool
    /// The change that waits for `letChange`.
    private var held: DispatchSemaphore?
    /// For the next reads, in order.
    private var gates: [DispatchSemaphore] = []
    private var readCount = 0

    /// `holds`: every change waits for `letChange`. `stores`: false refuses every change.
    init(_ entry: FileViewerEntry = .absent, holds: Bool = false, stores: Bool = true) {
        self.entry = entry
        self.holds = holds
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

    var reads: Int { locked { readCount } }
    var isChanging: Bool { locked { held != nil } }

    func set(_ entry: FileViewerEntry) { locked { self.entry = entry } }

    func letChange() {
        locked {
            defer { held = nil }
            return held
        }?.signal()
    }

    /// The next read that is not held yet takes its answer at once and gives it only after a signal.
    func holdNextRead() -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        locked { gates.append(gate) }
        return gate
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
        if holds {
            let gate = DispatchSemaphore(value: 0)
            locked { held = gate }
            gate.wait()
        }
        return locked {
            if stores { entry = bundleID.map(FileViewerEntry.app) ?? .absent }
            return stores
        }
    }
}

/// The settings window, never on screen. `ReachGuard` fails any test that reaches the user's own entry.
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
        let entry: FakeEntry
        var services: Services
        private(set) var said: [String] = []
        private(set) lazy var manager = WindowManager(services: services, showsWindows: false)

        init(_ entry: FakeEntry = FakeEntry(), app: URL = FakeEntry.own, bundleID: String = FakeEntry.id) throws {
            scratch = try Scratch()
            self.entry = entry
            services = try testServices(scratch)
            services.fileManagerSwitch = FileManagerSwitch(app: app, bundleID: bundleID, viewer: entry)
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

    private func text(on: Bool) -> String { Strings.fileManager(on ? .on : .off) }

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
        let s = try Setup()
        let settings = s.open()
        XCTAssertEqual(settings.fileManagerToggle.accessibilityLabel(), Strings.standardFileManager)
        XCTAssertEqual(settings.folderPopup.accessibilityLabel(), Strings.newWindowsOpenIn)
        XCTAssertEqual(settings.hiddenFilesBox.title, Strings.showHiddenFiles)
        for control in [settings.fileManagerToggle, settings.hiddenFilesBox, settings.folderPopup] {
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
        let s = try Setup(FakeEntry(.app(FakeEntry.id)))
        let gate = s.entry.holdNextRead()
        let settings = s.manager.showSettings()
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.readingFileManager)
        gate.signal()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        XCTAssertTrue(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
        // Closed and opened again it may be another state.
        settings.close()
        let second = s.entry.holdNextRead()
        s.manager.showSettings()
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        second.signal()
        waitUntil { !settings.fileManagerToggle.isHidden }
    }

    func testAChangeFromOutsideShowsWhenTheAppComesToTheFront() throws {
        let s = try Setup()
        let settings = s.open()
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        s.entry.set(.app(FakeEntry.id))
        becomeActive()
        waitUntil { settings.fileManagerToggle.state == .on }
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
        settings.close()
        let reads = s.entry.reads
        becomeActive()
        s.manager.showSettings()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(s.entry.reads, reads + 1, "a closed window reads nothing")
    }

    /// The second read waits for the first, whose answer is from before the change outside: it is read once more.
    func testALateAnswerDoesNotStandForANewerRead() throws {
        let s = try Setup()
        let late = s.entry.holdNextRead()
        let settings = s.manager.showSettings()
        waitUntil { s.entry.reads == 1 }
        s.entry.set(.app(FakeEntry.id))
        for _ in 0..<5 { becomeActive() }
        s.finish(2) { late.signal() }
        XCTAssertEqual(s.entry.reads, 2, "reads that hang do not pile up")
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
    }

    func testWithoutAnAnswerInTimeItSaysSoAndShowsALateOne() throws {
        let s = try Setup()
        s.services.checkTimeout = 0.05
        let late = s.entry.holdNextRead()
        let settings = s.manager.showSettings()
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.readingFileManager)
        waitUntil { settings.fileManagerText.stringValue == Strings.fileManagerSilent }
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        late.signal()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: false))
        // A state shown earlier is no longer certain either.
        let second = s.entry.holdNextRead()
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
        let late = s.entry.holdNextRead()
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
        let s = try Setup()
        let settings = s.open()
        let reads = s.entry.reads
        let late = s.entry.holdNextRead()
        becomeActive()
        waitUntil { s.entry.reads == reads + 1 }
        settings.fileManagerToggle.performClick(nil)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        s.finish { becomeActive() }
        XCTAssertEqual(s.entry.reads, reads + 4, "two by the change and a new one")
        s.finish { late.signal() }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
    }

    func testTurningOnShowsThatItRuns() throws {
        let s = try Setup(FakeEntry(holds: true))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerToggle.state, .on, "where the user put it")
        XCTAssertEqual(settings.fileManagerText.stringValue, "Wird eingeschaltet …")
        waitUntil { s.entry.isChanging }
        let reads = s.entry.reads
        becomeActive()
        s.entry.letChange()
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(s.entry.reads, reads + 1, "only the change itself reads, once afterwards")
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
    }

    /// An answer that was on its way when the change began is older than the change.
    func testAReadFromBeforeTheChangeIsDropped() throws {
        let s = try Setup(FakeEntry(holds: true))
        let settings = s.open()
        let late = s.entry.holdNextRead()
        let reads = s.entry.reads
        becomeActive()
        waitUntil { s.entry.reads == reads + 1 }
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entry.isChanging }
        s.finish { late.signal() }
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.changingFileManager(on: true))
        s.entry.letChange()
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .on)
    }

    func testTheEndOfAChangeIsAnnouncedAndTheSwitchExplainsItself() throws {
        let s = try Setup(FakeEntry(holds: true))
        let settings = s.open()
        XCTAssertEqual(settings.fileManagerToggle.accessibilityHelp(), text(on: false))
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entry.isChanging }
        XCTAssertEqual(s.said, [])
        s.entry.letChange()
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(s.said, [text(on: true)])
        XCTAssertEqual(settings.fileManagerToggle.accessibilityHelp(), text(on: true))
    }

    func testTurningOffSaysItStays() throws {
        let s = try Setup(FakeEntry(.app(FakeEntry.id)))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertEqual(
            settings.fileManagerText.stringValue,
            try XCTUnwrap(Strings.fileManagerEnd(.done, on: false)) + " " + text(on: false))
        // What the end said is over once something else changes the state.
        s.entry.set(.app(FakeEntry.id))
        becomeActive()
        waitUntil { settings.fileManagerToggle.state == .on }
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
    }

    func testAFailureShowsWhatIsTrue() throws {
        for isOn in [true, false] {
            let s = try Setup(FakeEntry(isOn ? .app(FakeEntry.id) : .absent, stores: false))
            let settings = s.open()
            settings.fileManagerToggle.performClick(nil)
            waitUntil { settings.fileManagerToggle.isEnabled }
            XCTAssertEqual(settings.fileManagerToggle.state, isOn ? .on : .off)
            XCTAssertEqual(
                settings.fileManagerText.stringValue,
                "Das \(isOn ? "Aus" : "Ein")schalten hat nicht geklappt. " + text(on: isOn))
            XCTAssertEqual(s.said, [settings.fileManagerText.stringValue])
        }
    }

    func testAnEntryThatCannotBeReadSaysSoAndCanBeTurnedOn() throws {
        let s = try Setup(FakeEntry(.unknown))
        let settings = s.open()
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.fileManager(.unknown))
        settings.fileManagerToggle.performClick(nil)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true))
    }

    /// In "Programme", but without an identifier.
    func testACopyThatCannotSwitchSaysThatNothingChanged() throws {
        let s = try Setup(bundleID: "")
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { settings.fileManagerToggle.isEnabled }
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertEqual(
            settings.fileManagerText.stringValue,
            try XCTUnwrap(Strings.fileManagerEnd(.notInstalled, on: true)) + " " + text(on: false))
        XCTAssertEqual(s.said, [settings.fileManagerText.stringValue])
    }

    func testNotInstalledItIsOffLimitsWithTheReason() throws {
        let trial = URL(fileURLWithPath: "/demo/Own.app", isDirectory: true)
        let s = try Setup(app: trial)
        let settings = s.manager.showSettings()
        XCTAssertFalse(settings.fileManagerToggle.isHidden)
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.fileManagerNotInstalled(nil))
        s.entry.set(.app(FakeEntry.id))
        becomeActive()
        waitUntil { settings.fileManagerText.stringValue.contains("trotzdem schon") }
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerToggle.state, .off)
    }

    // MARK: - Closing during a change

    /// AppKit tells of the closing of a window only once while it was not on screen again, which it never is here.
    private func close(_ settings: SettingsWindow) {
        settings.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: settings.window))
    }

    func testClosingLeavesTheChangeRunning() throws {
        let s = try Setup(FakeEntry(holds: true, stores: false))
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entry.isChanging }
        close(settings)
        let reads = s.entry.reads
        s.manager.showSettings()
        XCTAssertFalse(settings.fileManagerToggle.isHidden)
        XCTAssertFalse(settings.fileManagerToggle.isEnabled)
        XCTAssertEqual(settings.fileManagerText.stringValue, Strings.changingFileManager(on: true))
        XCTAssertEqual(s.entry.reads, reads)
        close(settings)
        s.entry.letChange()
        waitUntil { settings.endedChangesForTests == 1 }
        XCTAssertEqual(s.said, [], "a closed window says nothing")
        // The end is still said when the window opens again, with a state read anew.
        s.entry.set(.app(FakeEntry.id))
        s.manager.showSettings()
        XCTAssertTrue(settings.fileManagerToggle.isHidden)
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(settings.fileManagerText.stringValue, "Das Einschalten hat nicht geklappt. " + text(on: true))
        close(settings)
        s.manager.showSettings()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(settings.fileManagerText.stringValue, text(on: true), "said once")
    }

    /// Turns on or off and closes the settings before the end.
    private func endClosed(_ s: Setup) -> SettingsWindow {
        let settings = s.open()
        settings.fileManagerToggle.performClick(nil)
        waitUntil { s.entry.isChanging }
        close(settings)
        s.entry.letChange()
        waitUntil { settings.endedChangesForTests == 1 }
        return settings
    }

    private static let failedOn =
        "Das Einschalten hat nicht geklappt. „Im Finder zeigen“ in anderen Programmen führt nicht zu finderchen."

    func testAnEndThatWentWrongWithClosedSettingsIsSaidOnABrowserWindow() throws {
        let s = try Setup(FakeEntry(holds: true, stores: false))
        let window = s.manager.newWindow(at: try s.scratch.folder("a"))
        let settings = endClosed(s)
        XCTAssertEqual(window.list.statusBar.messageText, Self.failedOn)
        XCTAssertTrue(window.list.statusBar.holdsStayingMessage)
        s.manager.showSettings()
        waitUntil { !settings.fileManagerToggle.isHidden }
        XCTAssertEqual(settings.fileManagerText.stringValue, "Das Einschalten hat nicht geklappt. " + text(on: false))

        let off = try Setup(FakeEntry(.app(FakeEntry.id), holds: true, stores: false))
        let other = off.manager.newWindow(at: try off.scratch.folder("a"))
        _ = endClosed(off)
        XCTAssertEqual(
            other.list.statusBar.messageText,
            "Das Ausschalten hat nicht geklappt. „Im Finder zeigen“ in anderen Programmen führt zu finderchen.")
    }

    func testWithoutABrowserWindowSuchAnEndWaitsForTheNextUnlessTheSettingsShowItFirst() throws {
        let s = try Setup(FakeEntry(holds: true, stores: false))
        _ = endClosed(s)
        XCTAssertEqual(s.manager.pendingNotices, 1)
        let window = s.manager.newWindow(at: try s.scratch.folder("a"))
        XCTAssertEqual(window.list.statusBar.messageText, Self.failedOn)

        let seen = try Setup(FakeEntry(holds: true, stores: false))
        _ = endClosed(seen)
        XCTAssertEqual(seen.manager.pendingNotices, 1)
        let settings = seen.manager.showSettings()
        XCTAssertTrue(settings.fileManagerText.stringValue.hasPrefix("Das Einschalten hat nicht geklappt."))
        let later = seen.manager.newWindow(at: try seen.scratch.folder("a"))
        XCTAssertNil(later.list.statusBar.messageText, "not twice")
    }

    func testWithClosedSettingsAnEndAsWantedIsNotSaid() throws {
        for entry in [.absent, .app(FakeEntry.id)] as [FileViewerEntry] {
            let s = try Setup(FakeEntry(entry, holds: true))
            let window = s.manager.newWindow(at: try s.scratch.folder("a"))
            _ = endClosed(s)
            XCTAssertNil(window.list.statusBar.messageText)
            XCTAssertEqual(s.manager.pendingNotices, 0)
        }
    }

    func testARunningChangeKeepsNothing() throws {
        let s = try Setup(FakeEntry(holds: true))
        weak var weakSettings: SettingsWindow?
        weak var weakWindow: NSWindow?
        autoreleasepool {
            let settings = SettingsWindow(services: s.services, switcher: s.services.fileManagerSwitch) {}
            settings.refresh()
            waitUntil { settings.fileManagerToggle.isEnabled && !settings.fileManagerToggle.isHidden }
            settings.fileManagerToggle.performClick(nil)
            waitUntil { s.entry.isChanging }
            weakSettings = settings
            weakWindow = settings.window
            settings.close()
        }
        waitUntil { weakSettings == nil && weakWindow == nil }
        let reads = s.entry.reads
        s.entry.letChange()
        waitUntil { s.entry.reads == reads + 1 }
    }

    // MARK: - Texts and layout

    private static let states: [State] = [.on, .off, .unknown]

    /// Everything the switch can say: every state, after every end of a change that can lead to it.
    private var displays: [(name: String, display: SwitchDisplay)] {
        var all: [(String, SwitchDisplay)] = [("reading", SwitchDisplay(state: nil, change: nil, isInstalled: true))]
        for change in [nil, .ended(on: true, .failed(.off)), .ended(on: false, .done)] as [SwitchDisplay.Change?] {
            all.append(("silent", SwitchDisplay(state: nil, isSilent: true, change: change, isInstalled: true)))
        }
        all.append(("silent, not installed", SwitchDisplay(state: nil, isSilent: true, change: nil, isInstalled: false)))
        for state in Self.states {
            var changes: [SwitchDisplay.Change?] = [nil]
            for on in [true, false] {
                changes.append(.running(on: on))
                for outcome in [.done, .failed(state), .notInstalled] as [FileManagerSwitch.Outcome] {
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

    func testTheTexts() {
        let folders = "Ordner, die ein Programm oder das Dock direkt öffnet, bleiben beim Finder; macOS lässt nichts anderes zu."
        XCTAssertEqual(Strings.standardFileManager, "„Im Finder zeigen“ mit finderchen")
        XCTAssertEqual(
            Strings.fileManager(.on),
            "„Im Finder zeigen“ in anderen Programmen führt zu finderchen, bei laufenden vielleicht erst nach ihrem Neustart. "
                + "\(folders) Ausschalten stellt den Finder ein.")
        XCTAssertEqual(
            Strings.fileManager(.off), "„Im Finder zeigen“ in anderen Programmen führt nicht zu finderchen. \(folders)")
        XCTAssertEqual(
            Strings.fileManager(.unknown),
            "Ob „Im Finder zeigen“ in anderen Programmen zu finderchen führt, kann finderchen gerade nicht feststellen. "
                + "Öffne dieses Fenster später noch einmal; einschalten kannst du es trotzdem.")
        XCTAssertEqual(Strings.changingFileManager(on: false), "Wird ausgeschaltet …")
        XCTAssertNil(Strings.fileManagerEnd(.done, on: true))
        XCTAssertEqual(
            Strings.fileManagerEnd(.done, on: false),
            "Ausgeschaltet. Laufende Programme merken das vielleicht erst nach ihrem Neustart.")
        for on in [true, false] {
            XCTAssertEqual(
                Strings.fileManagerEnd(.failed(.unknown), on: on), "Das \(on ? "Ein" : "Aus")schalten hat nicht geklappt.")
            XCTAssertEqual(
                Strings.fileManagerEnd(.notInstalled, on: on),
                "Mit diesem finderchen geht das nicht, es wurde nichts geändert. Installier es neu.")
            XCTAssertNil(Strings.fileManagerUnseenEnd(.done, on: on))
            XCTAssertNil(Strings.fileManagerUnseenEnd(.notInstalled, on: on))
        }
        XCTAssertEqual(
            Strings.fileManagerUnseenEnd(.failed(.unknown), on: false),
            "Das Ausschalten hat nicht geklappt. "
                + "Ob „Im Finder zeigen“ in anderen Programmen zu finderchen führt, kann finderchen gerade nicht feststellen.")
        let reason = "Umschalten geht nur, wenn finderchen im Ordner „Programme“ liegt. Leg es dort hinein und öffne es von dort."
        for state in [nil, .off, .unknown] as [State?] { XCTAssertEqual(Strings.fileManagerNotInstalled(state), reason) }
        XCTAssertEqual(
            Strings.fileManagerNotInstalled(.on),
            reason + " Eingetragen ist ein finderchen für „Im Finder zeigen“ trotzdem schon.")
    }

    func testTheSwitchShowsTheState() {
        for state in Self.states {
            let display = SwitchDisplay(state: state, change: nil, isInstalled: true)
            XCTAssertEqual(display.isOn, state == .on)
            XCTAssertTrue(display.isEnabled && display.isShown)
            let trial = SwitchDisplay(state: state, change: nil, isInstalled: false)
            XCTAssertFalse(trial.isOn || trial.isEnabled)
        }
        for (name, display) in displays {
            XCTAssertFalse(display.text.isEmpty, name)
            XCTAssertFalse(display.text.contains("NSFileViewer"), name)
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
