import AppKit
import FinderchenKit

/// What the settings show of the standard file manager: worked out from what is known, apart from the window.
struct SwitchDisplay: Equatable {
    enum Change: Equatable {
        /// `on`: what the user wants.
        case running(on: Bool)
        case ended(on: Bool, FileManagerSwitch.Outcome)
    }

    /// False while nothing is known: a switch in either position would claim something. One that is off limits (not
    /// installed) always shows, "off", with the reason beside it.
    var isShown = true
    var isOn = false
    var isEnabled = false
    /// Only one of the two entries is finderchen's: the switch then shows "off" and turns the rest on, and a button
    /// gives back the one there is.
    var offersFinder = false
    var text: String

    /// `state` is `nil` until it is read; `isSilent`: the system has not answered in time. `change` is the one under
    /// way or the last one.
    init(state: FileManagerSwitch.State?, isSilent: Bool = false, change: Change?, isInstalled: Bool) {
        guard isInstalled else {
            text = Strings.fileManagerNotInstalled(state) + (isSilent ? " " + Strings.fileManagerSilent : "")
            return
        }
        if let state { offersFinder = !state.isOn && (state.folders || state.reveals) }
        if case let .running(on) = change {
            isOn = on
            text = Strings.changingFileManager(on: on)
            return
        }
        var end: String?
        if case let .ended(on, outcome) = change { end = Strings.fileManagerEnd(outcome, on: on) }
        isShown = state != nil
        isOn = state?.isOn ?? false
        isEnabled = state != nil
        let now = state.map(Strings.fileManager) ?? (isSilent ? Strings.fileManagerSilent : Strings.readingFileManager)
        text = [end, now].compactMap { $0 }.joined(separator: " ")
    }
}

/// The settings: the standard file manager, hidden files and the folder for new windows. Everything applies at once.
/// A window of its own kind, not one of the browser windows. It is an ordinary window, no panel: while it is in front
/// it is the main window too, so no command on files reaches a browser window behind it.
@MainActor
final class SettingsWindow: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private static let width: CGFloat = 480
    private static let margin: CGFloat = 20
    private static let textWidth = width - 2 * margin

    let fileManagerToggle = NSSwitch()
    let fileManagerText = SettingsWindow.note()
    let backToFinder = NSButton(title: Strings.backToFinder, target: nil, action: nil)
    let hiddenFilesBox = NSButton(checkboxWithTitle: Strings.showHiddenFiles, target: nil, action: nil)
    let folderPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let folderText = SettingsWindow.note()
    private let rows = NSStackView()

    private let services: Services
    private let switcher: FileManagerSwitch
    private let onViewSettingsChange: () -> Void

    /// From `refresh` until it closes. Not whether it is visible: tests never put it on screen.
    private var isOpen = false
    /// The state read last, and what the user changed; both stay as they are while a change is under way.
    private var state: FileManagerSwitch.State?
    private var change: SwitchDisplay.Change?
    /// The system has not answered in time; the state is not known then.
    private var isSilent = false
    /// Counts the reads and changes: only the answer to the last one is used.
    private var reading = 0
    /// Counts the changes alone: reads from before and after one are never joined.
    private var changes = 0
    /// A read was asked for since the last change, and none has answered the open window since. Also true when the
    /// answer came while the window was closed: the next read is then taken for a joined one and asked once more.
    private var awaitsState = false
    private var cancelRead: (() -> Void)?
    /// A change ended in the open window and is not announced yet.
    private var isEndUnsaid = false
    /// A change did not work, or only half, while this window was closed: the text for another place.
    var onUnseenEnd: ((String) -> Void)?
    /// For tests: how many changes have ended.
    private(set) var endedChangesForTests = 0

    /// The folder last chosen besides the fixed ones; offered until the app quits.
    private var chosenFolder: URL?
    /// The folder shown now, to tell a change of it from other changes.
    private var shownFolder: URL?
    private var folderCheck = 0
    private var cancelFolderCheck: (() -> Void)?
    private var activeObserver: NSObjectProtocol?

    /// `onViewSettingsChange` is called after every change of `services.view` here and must call `viewSettingsChanged`,
    /// as after a change by the menu: this window follows the settings only there.
    init(services: Services, switcher: FileManagerSwitch, onViewSettingsChange: @escaping () -> Void) {
        self.services = services
        self.switcher = switcher
        self.onViewSettingsChange = onViewSettingsChange
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300), styleMask: [.titled, .closable],
            backing: .buffered, defer: true)
        window.title = Strings.settingsTitle
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        build()
        viewSettingsChanged()
        showSwitch()
        window.center()
        // Another program may have changed the standard file manager, or the folder may be gone.
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isOpen else { return }
                self.refresh()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    // MARK: - Window

    /// Called when the window opens or is asked for again, and when the app comes to the front.
    func refresh() {
        isOpen = true
        readState()
        checkFolder()
    }

    /// A change under way goes on and shows when the window opens again; everything else is read anew then.
    func windowWillClose(_ notification: Notification) {
        isOpen = false
        cancelFolderCheck?()
        cancelRead?()
        isEndUnsaid = false
        guard !isChanging else { return }
        state = nil
        isSilent = false
        change = nil
        showSwitch()
    }

    /// The end of the window's responder chain: a key that nothing took beeps through the app's one place.
    override func noResponder(for eventSelector: Selector) {
        if eventSelector == #selector(NSResponder.keyDown(with:)) { Sound.beep() } else { super.noResponder(for: eventSelector) }
    }

    // MARK: - Standard file manager

    private var isChanging: Bool {
        if case .running = change { return true }
        return false
    }

    /// Off the main thread: the system is asked. Not while a change runs, which reports its own end. A read that hangs
    /// is joined (`Lookups` starts one more at most), so that the threads behind it do not pile up.
    private func readState() {
        guard !isChanging else { return }
        cancelRead?()
        // The answer of a joined read may be from before whatever led to this one: it only shows that the system
        // answers again.
        let isJoined = awaitsState
        awaitsState = true
        reading += 1
        let token = reading
        let switcher = switcher
        cancelRead = services.fileManagerReads.request("state:\(changes)", work: { switcher.state() }) { [weak self] outcome in
            guard case let .value(state) = outcome else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.wasRead(state, token: token, isJoined: isJoined) }
            }
        }
        // Not the time limit of the lookup: that gives up the answer, and a late one is still wanted.
        DispatchQueue.main.asyncAfter(deadline: .now() + services.checkTimeout) { [weak self] in
            MainActor.assumeIsolated { self?.readTakesLong(token: token) }
        }
    }

    private func wasRead(_ new: FileManagerSwitch.State, token: Int, isJoined: Bool) {
        guard token == reading, isOpen else { return }
        awaitsState = false
        guard !isJoined else { return readState() }
        // Something else changed it since: how the last change here ended no longer matters.
        if let state, state != new { change = nil }
        state = new
        isSilent = false
        showSwitch()
        announceEnd()
    }

    private func readTakesLong(token: Int) {
        guard token == reading, awaitsState, isOpen else { return }
        // The end of a change was shown next to the state that is given up here.
        if state != nil { change = nil }
        state = nil
        isSilent = true
        showSwitch()
        announceEnd()
    }

    @objc private func fileManagerToggled(_ sender: Any?) { changeFileManager(on: fileManagerToggle.state == .on) }
    @objc private func finderWanted(_ sender: Any?) { changeFileManager(on: false) }

    /// May take as long as the user likes: the system asks, or still has another question open. Nothing here keeps the
    /// window.
    private func changeFileManager(on: Bool) {
        guard !isChanging else { return }
        // A read still under way is from before the change: its answer is dropped, and no later read joins it.
        reading += 1
        changes += 1
        cancelRead?()
        awaitsState = false
        change = .running(on: on)
        showSwitch()
        Task { [weak self, switcher] in
            // Off the main thread: both are not bound to it.
            let outcome = on ? await switcher.turnOn() : await switcher.turnOff()
            self?.changeEnded(outcome, on: on)
        }
    }

    private func changeEnded(_ outcome: FileManagerSwitch.Outcome, on: Bool) {
        endedChangesForTests += 1
        change = .ended(on: on, outcome)
        isEndUnsaid = isOpen
        // A closed window says how it ended when it opens again, next to the state of then.
        state = nil
        guard isOpen else {
            showSwitch()
            if let text = Strings.fileManagerUnseenEnd(outcome, on: on) { onUnseenEnd?(text) }
            return
        }
        switch outcome {
        case .done: state = FileManagerSwitch.State(folders: on, reveals: on)
        case let .partly(now), let .failed(now): state = now
        // They carry no state. Until it is read, or for as long as the time limit, the window stays as it is.
        case .declined, .notInstalled: return readState()
        }
        showSwitch()
        announceEnd()
    }

    /// Says the end of a change once, together with the state shown then.
    private func announceEnd() {
        guard isEndUnsaid, let window else { return }
        isEndUnsaid = false
        services.announce(fileManagerText.stringValue, window)
    }

    private func showSwitch() {
        show(SwitchDisplay(state: state, isSilent: isSilent, change: change, isInstalled: switcher.isInstalled))
    }

    func show(_ display: SwitchDisplay) {
        fileManagerToggle.isHidden = !display.isShown
        fileManagerToggle.state = display.isOn ? .on : .off
        fileManagerToggle.isEnabled = display.isEnabled
        fileManagerToggle.setAccessibilityHelp(display.text)
        fileManagerText.stringValue = display.text
        backToFinder.isHidden = !display.offersFinder
        backToFinder.isEnabled = display.isEnabled
        rows.setCustomSpacing(display.offersFinder ? 8 : 16, after: fileManagerText)
        fitHeight()
    }

    // MARK: - Hidden files

    /// The box here, and ⇧⌘. while this window is in front.
    @objc func toggleHiddenFiles(_ sender: Any?) {
        services.view.value.showHidden.toggle()
        onViewSettingsChange()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(BrowserActions.toggleHiddenFiles(_:)) {
            item.state = services.view.value.showHidden ? .on : .off
        }
        return true
    }

    // MARK: - Folder for new windows

    /// `services.view` changed, here or by the menu.
    func viewSettingsChanged() {
        hiddenFilesBox.state = services.view.value.showHidden ? .on : .off
        let folder = services.startFolder
        guard shownFolder?.isSamePlace(as: folder) != true else { return }
        shownFolder = folder
        listFolders()
        folderText.stringValue = Strings.newWindowsNote
        fitHeight()
        if isOpen { checkFolder() }
    }

    private func listFolders() {
        let current = services.startFolder
        let fixed = [(Strings.downloads, services.downloads), (Strings.homeFolder, services.home)]
        if !fixed.contains(where: { $0.1.isSamePlace(as: current) }) { chosenFolder = current }
        // Made by hand: the button's own way to add an entry removes another one with the same title.
        let menu = NSMenu()
        for (title, folder) in fixed + (chosenFolder.map { [(Strings.chosenFolder($0), $0)] } ?? []) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = folder
            item.toolTip = FileNames.shown((folder.path as NSString).abbreviatingWithTildeInPath)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: Strings.otherFolder, action: nil, keyEquivalent: ""))
        folderPopup.menu = menu
        selectFolder()
    }

    private func selectFolder() {
        let current = services.startFolder
        let index = folderPopup.itemArray.firstIndex { ($0.representedObject as? URL)?.isSamePlace(as: current) == true }
        folderPopup.selectItem(at: index ?? 0)
    }

    @objc private func folderPicked(_ sender: Any?) {
        if let folder = folderPopup.selectedItem?.representedObject as? URL {
            openNewWindows(in: folder)
            return
        }
        // "Anderer Ordner…" is no folder: until one is chosen the old one holds.
        selectFolder()
        services.chooseFolder(window) { [weak self] folder in
            if let folder { self?.openNewWindows(in: folder) }
        }
    }

    private func openNewWindows(in folder: URL) {
        services.view.value.newWindowFolder = folder.isSamePlace(as: services.downloads) ? nil : folder
        onViewSettingsChange()
    }

    /// Whether the folder is still there, looked up in the background with the time limit. New windows open the home
    /// folder instead of a missing one, so that one is not checked.
    private func checkFolder() {
        cancelFolderCheck?()
        folderCheck += 1
        let token = folderCheck
        let folder = services.startFolder
        guard !folder.isSamePlace(as: services.home) else { return }
        let exists = services.folderExists
        cancelFolderCheck = services.folderChecks.request(
            "folder:" + folder.standardizedFileURL.path, timeout: services.checkTimeout, work: { exists(folder) }
        ) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.folderCheck == token else { return }
                    switch outcome {
                    case .value(true): self.folderText.stringValue = Strings.newWindowsNote
                    case .value(false): self.folderText.stringValue = Strings.newWindowFolderMissing
                    case .timedOut: self.folderText.stringValue = Strings.newWindowFolderSilent
                    }
                    self.fitHeight()
                }
            }
        }
    }

    // MARK: - Layout

    private static func note() -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        // Not a stop for the Tab key.
        field.isSelectable = false
        field.preferredMaxLayoutWidth = textWidth
        field.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        return field
    }

    /// A name on the left and its control on the right.
    private static func row(_ name: String, _ control: NSControl) -> NSStackView {
        let label = NSTextField(labelWithString: name)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        control.setAccessibilityLabel(name)
        let row = NSStackView()
        row.setViews([label], in: .leading)
        row.setViews([control], in: .trailing)
        // A hidden switch keeps its room.
        row.detachesHiddenViews = false
        row.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        return row
    }

    private func build() {
        fileManagerToggle.target = self
        fileManagerToggle.action = #selector(fileManagerToggled(_:))
        backToFinder.target = self
        backToFinder.action = #selector(finderWanted(_:))
        hiddenFilesBox.target = self
        hiddenFilesBox.action = #selector(toggleHiddenFiles(_:))
        folderPopup.target = self
        folderPopup.action = #selector(folderPicked(_:))
        // A long folder name gives way.
        folderPopup.cell?.lineBreakMode = .byTruncatingMiddle
        folderPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let line = NSBox()
        line.boxType = .separator
        line.widthAnchor.constraint(equalToConstant: Self.textWidth).isActive = true
        let folderRow = Self.row(Strings.newWindowsOpenIn, folderPopup)
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 8
        rows.setViews(
            [Self.row(Strings.standardFileManager, fileManagerToggle), fileManagerText, backToFinder, line, hiddenFilesBox, folderRow,
             folderText], in: .top)
        for view in [line, hiddenFilesBox] { rows.setCustomSpacing(16, after: view) }
        rows.setCustomSpacing(16, after: backToFinder)
        rows.translatesAutoresizingMaskIntoConstraints = false

        // Room for the longer of the two usual texts from the start, so that the window does not grow as soon as the
        // state is read.
        let usual = [true, false].map { on -> CGFloat in
            fileManagerText.stringValue = Strings.fileManager(FileManagerSwitch.State(folders: on, reveals: on))
            return fileManagerText.intrinsicContentSize.height
        }
        fileManagerText.heightAnchor.constraint(greaterThanOrEqualToConstant: usual.max() ?? 0).isActive = true

        guard let content = window?.contentView else { return }
        content.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.margin),
            rows.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),
        ])
    }

    /// The window is as high as its content; the title bar stays where it is.
    private func fitHeight() {
        guard let window else { return }
        rows.layoutSubtreeIfNeeded()
        let height = rows.fittingSize.height + 2 * Self.margin
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: Self.width, height: height))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }
}
