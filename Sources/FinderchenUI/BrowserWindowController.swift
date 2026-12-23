import AppKit
import FinderchenKit

/// One browser window: path bar, file list and the navigation between folders.
///
/// `model.folder` belongs to the rows the user sees, `model.requestedFolder` is the folder being
/// opened. The path bar shows the second; actions, history and "up" refer to the first.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    static let minimumSize = NSSize(width: 560, height: 320)
    static let defaultSize = NSSize(width: 960, height: 600)
    /// At most this many folders open in new windows at once.
    static let openLimit = 10

    let model: FolderModel
    let list: FileListController
    let pathBar = PathBar()
    /// Tests put a prepared history in place (folders that cannot be visited for real).
    func replaceHistoryForTests(_ prepared: NavigationHistory) { history = prepared }

    var history: NavigationHistory {
        didSet { historyVersion += 1 }
    }

    /// The folder, selection or frame changed: worth saving.
    var onStateChange: ((BrowserWindowController) -> Void)?
    var onOpenInNewWindow: ((URL) -> Void)?
    /// The order of a folder was changed here; other windows showing it follow.
    var onSortChange: ((BrowserWindowController, URL) -> Void)?
    var onViewSettingsChange: (() -> Void)?
    var onClose: ((BrowserWindowController) -> Void)?
    var onBecomeKey: ((BrowserWindowController) -> Void)?
    /// Shows a text on a window that is still there; for what happens after this window is gone.
    /// Shows a text on another window once this one is closed; the flag says it waits to be seen.
    var showElsewhere: ((String, Bool) -> Void)?
    /// Shows a text on another window or keeps it for the next one, never as an alert: a staying message of this window
    /// as it closes, and what a choice in "Öffnen mit" ends with after that. The flag as above.
    var handOnMessage: ((String, Bool) -> Void)?
    /// The field in which a row is renamed, if one is open.
    var renameSession: RenameSession?
    /// Every rename that is not finished, also those whose field is gone.
    var allRenames: [RenameSession] = []
    /// Renames that were answered while the list may still show the old name; see `AnsweredRename`.
    var answeredRenames: [AnsweredRename] = []
    /// The window manager keeps every session until its answer is final.
    var renameTracker: ((RenameSession) -> Void)?
    /// What a session reported while leaving; the next change of folder leaves it on the status bar.
    var keptMessage: String?
    /// Counts the changes of folder, so a kept message knows whether its change has come.
    var folderChanges = 0
    /// True while a change of folder lets go of the field.
    var changingFolder = false
    /// The rows Tab goes through, as they were when the first field opened.
    var renameChain: [RenameStop]?

    var reloadsRequested = 0
    /// A folder has arrived and its leftovers of crashed copies were not yet looked for.
    var cleaningWanted = false
    /// Called on the main thread after each check of a network folder (tests wait for it).
    var onNetworkCheck: (() -> Void)?

    /// The changes of default applications started here that wait for the system, the oldest first.
    var defaultAppHints: [(id: UUID, text: String)] = []

    let services: Services
    let sidebarSource: SidebarSource
    let sidebar: SidebarController
    let split = BrowserSplitController()
    private var splitObserver: NSObjectProtocol?
    var lastSidebarWidth: Double?
    var isClosed = false
    /// What waits for the closing of this window (a question about opening archives): run once, when it closes.
    var closeWaiters: [UUID: () -> Void] = [:]
    /// Shows the sheet for a failed eject; tests replace it.
    var presentSheet: ((NSAlert) -> Void)?
    /// Asks before many items open at once and calls `proceed` on "Öffnen"; tests replace it.
    var confirmOpening: ((_ count: Int, _ proceed: @escaping () -> Void) -> Void)?
    /// Asks before something opens that starts code its row does not show, and calls `proceed` on "Trotzdem öffnen";
    /// tests replace it.
    var confirmDisguised: ((_ found: [DisguisedItem], _ proceed: @escaping () -> Void) -> Void)?
    /// The same question for archives that go to the default program; it must be answered, with no as well.
    var confirmOpeningArchives: ((_ count: Int, _ answer: @escaping (Bool) -> Void) -> Void)?
    /// Brings the window to the front before the preview opens from its menu; tests replace it.
    var bringToFront: (() -> Void)?
    let preview = PreviewController()
    /// A command that cannot act here; tests count it.
    var beep: () -> Void = { Sound.beep() }
    /// The dialogs of the job started last here, for tests.
    weak var lastDialogs: OperationDialogs?
    /// A new folder whose field opens as soon as the list shows its row.
    /// A new folder waiting for its row: the field opens on it while `opensField`, else it is only selected.
    var pendingNewFolder: (folder: URL, name: String, opensField: Bool)?
    /// Files another app wants to see here, until the rows hold them; see `show(_:missing:)`.
    var pendingReveal: PendingReveal?
    /// Grows with every act of the user in this window that a late reveal would undo (`userActed()`), and with every
    /// reveal: one that waits is over once it has grown.
    var revealTurn = 0
    /// Paths of rows whose trash has not ended: ⌘⌫ again never selects them, so it never trashes them twice.
    var trashing: [String: Int] = [:]
    /// The drops on the list, the path bar and the sidebar of this window.
    lazy var drops = DropCoordinator(services: services, sidebar: sidebarSource)

    /// A navigation that has not finished: from the request until the rows are shown and the
    /// selection and scroll position are applied.
    struct Pending {
        enum Kind {
            /// The first folder of the window.
            case initial
            /// `go(to:)`: the history takes the step when the folder is shown.
            case visit
            /// Back or forward: the history has taken the step already.
            case step
        }

        var kind: Kind
        var folder: URL
        var select: Set<String>
        var scrollY: Double?
        var leaving: NavigationHistory.Entry
        var arrived = false
        /// The window opens at "/" which the model shows already: nothing reports a new folder,
        /// the first change of the model stands for it.
        var awaitsFirstChange = false
    }

    var pending: Pending?
    var stepQueue: [Direction] = []
    var isStepping = false
    /// For tests: how many answers of the path lookup have come back to the main thread, used or not.
    var pathAnswersForTests = 0
    var stepGeneration = 0
    var historyVersion = 0
    var cancelFreeSpace: (() -> Void)?
    private var cancelNetworkCheck: (() -> Void)?
    var freeSpaceVolume: String?
    var nameSlots: (bar: String, title: String) = (UUID().uuidString, UUID().uuidString)
    var pathToken = 0
    var freeSpaceToken = 0
    var pathBarFolder: URL?
    var titleFolder: URL?
    /// The search text the window title names now.
    var titledSearch: String?
    /// Whether the last change of the model showed a search, and the folder it showed.
    var wasSearching = false
    var shownFolder: URL?
    /// The user emptied the search text: the search ends, the field stays open for the next one.
    var keepsSearchField = false

    static let standardSidebarWidth: Double = 200
    static let sidebarWidths: ClosedRange<Double> = 140...320

    /// `sidebar` is the source all windows share; a window made on its own gets a private one. `fallback` is opened
    /// when `folder` is gone at the first opening, instead of the nearest folder above it.
    init(folder: URL, select: Set<String>, services: Services, sidebar shared: SidebarSource? = nil, orElse fallback: URL? = nil) {
        self.services = services
        let source = shared ?? SidebarSource(services: services)
        sidebarSource = source
        sidebar = SidebarController(source: source)
        let model = FolderModel(reader: services.folderReader)
        model.deviceOf = services.folderDevice
        self.model = model
        model.showHidden = services.view.value.showHidden
        model.sortFor = { [sorts = services.sorts] folder in sorts.value.order(for: folder) }
        list = FileListController(model: model, icons: services.icons)
        history = NavigationHistory(start: folder)

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = Self.sidebarWidths.lowerBound
        sidebarItem.maximumThickness = Self.sidebarWidths.upperBound
        sidebarItem.canCollapse = true
        let content = BrowserContentController(pathBar: pathBar, list: list)
        let main = NSSplitViewItem(viewController: content)
        main.minimumThickness = 320
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(main)

        let window = BrowserWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true)
        window.contentViewController = split
        window.setContentSize(Self.defaultSize)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = Self.minimumSize
        window.tabbingMode = .disallowed
        // Else the system takes the first view that accepts keys, which is the sidebar.
        window.initialFirstResponder = list.table
        super.init(window: window)
        window.delegate = self
        window.onUserAction = { [weak self] in self?.list.statusBar.userActed() }
        window.onMouseStep = { [weak self] direction in self?.navigate(direction) }
        window.onSwipe = { [weak self] deltaX in self?.swiped(deltaX: deltaX) }
        sidebarWidth = Self.standardSidebarWidth
        splitObserver = NotificationCenter.default.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification, object: split.splitView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sidebarMayHaveChanged() }
        }
        sidebar.onOpen = { [weak self] url, newWindow in self?.openFromSidebar(url, newWindow: newWindow) }
        sidebar.onRefusedDrop = { [weak self] timedOut in
            self?.list.statusBar.showMessage(timedOut ? Strings.driveNotResponding : Strings.onlyFolders)
        }
        sidebar.onEject = { [weak self] volume in self?.eject(volume) }
        sidebar.returnFocus = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.list.table)
        }

        list.onOpen = { [weak self] items, newWindow in self?.open(items, newWindow: newWindow) }
        split.preview = preview
        list.onPreview = { [weak self] _ in
            self?.userActed()
            self?.preview.toggle()
        }
        list.onSelectionChange = { [weak self] in self?.preview.selectionChanged() }
        // A new folder that is only to be selected later gives way to what the user selects meanwhile.
        list.onUserSelection = { [weak self] in
            if self?.pendingNewFolder?.opensField == false { self?.pendingNewFolder = nil }
            self?.userActed()
        }
        list.onUserFilter = { [weak self] in self?.userActed() }
        list.contextActions = contextActions()
        preview.selection = { [weak self] in (self?.model.folder ?? URL(fileURLWithPath: "/"), self?.list.selectedItems ?? []) }
        preview.moveSelection = { [weak self] delta in self?.list.moveSelection(by: delta) }
        preview.iconFrame = { [weak self] item in self?.list.iconFrameOnScreen(of: item.key) }
        preview.iconImage = { [weak self] item in self?.list.iconImage(of: item) }
        list.onSort = { [weak self] key in self?.headerClicked(key) }
        list.onModelChange = { [weak self] change in self?.modelChanged(change) }
        model.onSettled = { [weak self] in
            self?.settlePending()
            self?.finishReveal()
        }
        pathBar.onSelect = { [weak self] url in self?.go(to: url) }
        pathBar.onCopyPath = { [weak self] url in self?.copyPathText(of: url) }
        pathBar.onBack = { [weak self] in self?.goBack(nil) }
        pathBar.onForward = { [weak self] in self?.goForward(nil) }
        pathBar.onSubmit = { [weak self] text in self?.submitPath(text) }
        pathBar.onEndEditing = { [weak self] in self?.pathEditingEnded() }
        wireDragging()
        wireSearch()

        window.title = services.names.names(for: [folder], slot: nameSlots.title, resolved: { [weak self] names in
            if let self, self.titleFolder == nil { self.window?.title = names[0] }
        })[0]
        begin(folder, kind: .initial, select: select, scrollY: nil, orElse: fallback)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Window

    /// The end of the window's responder chain: a key that nothing took beeps through the app's one place.
    override func noResponder(for eventSelector: Selector) {
        if eventSelector == #selector(NSResponder.keyDown(with:)) { Sound.beep() } else { super.noResponder(for: eventSelector) }
    }

    func windowWillClose(_ notification: Notification) {
        isClosed = true
        let waiters = closeWaiters
        closeWaiters = [:]
        for waiter in waiters.values { waiter() }
        // The scan and the watcher of a search stop with the window.
        model.abandonSearch()
        // What was typed is renamed all the same; a failure is shown on another window.
        renameSession?.commitAndDetach()
        preview.windowWillClose()
        if let splitObserver { NotificationCenter.default.removeObserver(splitObserver) }
        splitObserver = nil
        // A message that waits to be seen is not lost with the window: another one shows it.
        if list.statusBar.holdsStayingMessage, let text = list.statusBar.messageText { handOnMessage?(text, true) }
        list.statusBar.clearMessage()
        pathToken += 1
        stepGeneration += 1
        stepQueue.removeAll()
        // Nothing may keep waiting for this window behind a hung volume.
        cancelFreeSpace?()
        cancelNetworkCheck?()
        services.names.cancel(slot: nameSlots.bar)
        services.names.cancel(slot: nameSlots.title)
        onClose?(self)
    }

    func windowDidMove(_ notification: Notification) { onStateChange?(self) }
    func windowDidEndLiveResize(_ notification: Notification) { onStateChange?(self) }

    /// Folders on network volumes only learn about changes from this Mac, so they are read
    /// again when the window comes to the front.
    func windowDidBecomeKey(_ notification: Notification) {
        onBecomeKey?(self)
        list.statusBar.windowBecameKey()
        // Something else may have been copied while the app was in the background.
        services.clipboard.refresh()
        let folder = model.folder
        let isNetwork = services.isNetwork
        cancelNetworkCheck?()
        cancelNetworkCheck = services.networkChecks.request("network:" + folder.standardizedFileURL.path, work: { isNetwork(folder) }) {
            [weak self] outcome in
            guard case let .value(network) = outcome else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    defer { self.onNetworkCheck?() }
                    guard network, self.model.folder.isSamePlace(as: folder) else { return }
                    self.reload()
                }
            }
        }
    }

    /// Whether the window shows or opens a folder on `volume`: by path, and by the device of the folder on screen
    /// (`device` is the volume's), so that a volume reached through a link counts. No file access.
    func isOn(_ volume: URL, device: Int32?) -> Bool {
        if volume.contains(model.folder) || volume.contains(model.requestedFolder) { return true }
        guard let device, let shown = model.folderDevice else { return false }
        return shown == device
    }

    /// Sends the window to the home folder. Returns true once the rows of `volume` are gone, false
    /// when that did not happen within `limit`.
    func leave(_ volume: URL, device: Int32? = nil, home: URL, limit: TimeInterval = 5) async -> Bool {
        guard isOn(volume, device: device) else { return true }
        go(to: home)
        let deadline = Date().addingTimeInterval(limit)
        while isOn(volume, device: device) {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }
}
