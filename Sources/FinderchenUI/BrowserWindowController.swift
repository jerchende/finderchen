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

    private(set) var history: NavigationHistory {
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

    private(set) var reloadsRequested = 0
    /// Called on the main thread after each check of a network folder (tests wait for it).
    var onNetworkCheck: (() -> Void)?

    private let services: Services
    private let sidebarSource: SidebarSource
    let sidebar: SidebarController
    private let split = BrowserSplitController()
    private var splitObserver: NSObjectProtocol?
    private var lastSidebarWidth: Double?
    private var isClosed = false
    /// Shows the sheet for a failed eject; tests replace it.
    var presentSheet: ((NSAlert) -> Void)?
    /// Asks before many items open at once and calls `proceed` on "Öffnen"; tests replace it.
    var confirmOpening: ((_ count: Int, _ proceed: @escaping () -> Void) -> Void)?
    /// Brings the window to the front before the preview opens from its menu; tests replace it.
    var bringToFront: (() -> Void)?
    let preview = PreviewController()

    /// A navigation that has not finished: from the request until the rows are shown and the
    /// selection and scroll position are applied.
    private struct Pending {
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

    private var pending: Pending?
    private var stepQueue: [Direction] = []
    private var isStepping = false
    private var stepGeneration = 0
    private var historyVersion = 0
    private var cancelFreeSpace: (() -> Void)?
    private var cancelNetworkCheck: (() -> Void)?
    private var freeSpaceVolume: String?
    private var nameSlots: (bar: String, title: String) = (UUID().uuidString, UUID().uuidString)
    private var pathToken = 0
    private var freeSpaceToken = 0
    private var pathBarFolder: URL?
    private var titleFolder: URL?

    static let standardSidebarWidth: Double = 200
    static let sidebarWidths: ClosedRange<Double> = 140...320

    /// `sidebar` is the source all windows share; a window made on its own gets a private one.
    init(folder: URL, select: Set<String>, services: Services, sidebar shared: SidebarSource? = nil) {
        self.services = services
        let source = shared ?? SidebarSource(services: services)
        sidebarSource = source
        sidebar = SidebarController(source: source)
        let model = FolderModel()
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

        let window = NSWindow(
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
        super.init(window: window)
        window.delegate = self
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
        list.onPreview = { [weak self] _ in self?.preview.toggle() }
        list.onSelectionChange = { [weak self] in self?.preview.selectionChanged() }
        list.contextActions = contextActions()
        preview.selection = { [weak self] in (self?.model.folder ?? URL(fileURLWithPath: "/"), self?.list.selectedItems ?? []) }
        preview.moveSelection = { [weak self] delta in self?.list.moveSelection(by: delta) }
        preview.iconFrame = { [weak self] item in self?.list.iconFrameOnScreen(of: item.name) }
        preview.iconImage = { [weak self] item in self?.list.iconImage(of: item) }
        list.onSort = { [weak self] key in self?.headerClicked(key) }
        list.onModelChange = { [weak self] change in self?.modelChanged(change) }
        pathBar.onSelect = { [weak self] url in self?.go(to: url) }
        pathBar.onBack = { [weak self] in self?.goBack(nil) }
        pathBar.onForward = { [weak self] in self?.goForward(nil) }
        pathBar.onSubmit = { [weak self] text in self?.submitPath(text) }
        pathBar.onEndEditing = { [weak self] in self?.pathEditingEnded() }

        window.title = services.names.names(for: [folder], slot: nameSlots.title, resolved: { [weak self] names in
            if let self, self.titleFolder == nil { self.window?.title = names[0] }
        })[0]
        begin(folder, kind: .initial, select: select, scrollY: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Navigation

    /// The only way to change folders. The history takes its step when the folder is shown.
    func go(to folder: URL, select: Set<String> = []) {
        let target = folder.standardizedFileURL
        guard !refusesBecauseEjecting(target) else { return }
        closePathField()
        if target.isSamePlace(as: model.folder), target.isSamePlace(as: model.requestedFolder), pending == nil {
            // Already there and nothing is going on: only the selection changes.
            model.filter = ""
            list.showSelection(select)
            return
        }
        begin(target, kind: .visit, select: select, scrollY: nil)
    }

    private func begin(_ folder: URL, kind: Pending.Kind, select: Set<String>, scrollY: Double?) {
        if kind != .step {
            // A new destination of the user replaces Back and Forward presses that wait.
            stepQueue.removeAll()
            stepGeneration += 1
            isStepping = false
        }
        closePathField()
        list.statusBar.clearMessage()
        var next = Pending(kind: kind, folder: folder, select: select, scrollY: scrollY, leaving: leavingEntry())
        next.awaitsFirstChange = kind == .initial && folder.isSamePlace(as: model.folder)
        pending = next
        model.open(folder, sort: services.sorts.value.order(for: folder))
        if kind != .initial, folder.isSamePlace(as: model.folder) {
            // The rows of this folder are on screen already: nothing will be reported.
            arrive()
            applyPending()
        }
        refreshPathBar()
        refreshNavigationControls()
        onStateChange?(self)
    }

    /// The state of the folder that is left, for the history.
    private func leavingEntry() -> NavigationHistory.Entry {
        if let pending, !pending.arrived, pending.kind == .step {
            return NavigationHistory.Entry(folder: pending.folder, selection: pending.select, scrollY: pending.scrollY ?? 0)
        }
        if model.folder.isSamePlace(as: history.current) {
            return NavigationHistory.Entry(folder: history.current, selection: model.selection, scrollY: list.scrollY)
        }
        return NavigationHistory.Entry(folder: history.current, selection: [], scrollY: 0)
    }

    private func modelChanged(_ change: FolderModel.Change) {
        preview.selectionChanged()
        let first = pending?.awaitsFirstChange == true
        if first { pending?.awaitsFirstChange = false }
        if change == .replaced || first {
            arrive()
            updateTitle()
            refreshFreeSpace()
            onStateChange?(self)
        }
        applyPending()
        refreshPathBar()
        refreshNavigationControls()
    }

    /// The rows shown now belong to another folder: update the history.
    private func arrive() {
        let shown = model.folder
        if var current = pending, !current.arrived {
            switch current.kind {
            case .visit: history.visit(shown, leaving: current.leaving)
            case .initial, .step: history.replaceCurrent(with: shown)
            }
            current.arrived = true
            current.folder = shown
            pending = current
        } else {
            // The folder vanished and the model moved up by itself.
            history.replaceCurrent(with: shown)
        }
    }

    /// Selection and scroll position, once the rows are there. A filter typed meanwhile wins.
    private func applyPending() {
        guard let current = pending, current.arrived, model.state != .loading else { return }
        pending = nil
        guard model.state == .loaded, model.filter.isEmpty else { return }
        list.showSelection(current.select)
        if let scrollY = current.scrollY { list.scrollY = scrollY }
    }

    private enum Direction { case back, forward }

    /// Presses are counted: each one goes one step, one after the other, every time from the
    /// history as it is then.
    private func step(_ direction: Direction) {
        stepQueue.append(direction)
        if !isStepping { runNextStep() }
    }

    /// A visit that has not arrived yet counts as made when Back or Forward is pressed: Back then
    /// returns to the folder that is shown, with its selection and scroll position, and the
    /// folder that was loading is available through Forward.
    private func commitPendingVisit() {
        guard var current = pending, !current.arrived, current.kind == .visit else { return }
        history.visit(current.folder.standardizedFileURL, leaving: current.leaving)
        current.kind = .step
        pending = current
    }

    private func runNextStep() {
        guard let direction = stepQueue.first else {
            isStepping = false
            return
        }
        isStepping = true
        commitPendingVisit()
        let candidates = direction == .back ? history.backFolders : history.forwardFolders
        guard !candidates.isEmpty else {
            stepQueue.removeFirst()
            runNextStep()
            return
        }
        let generation = stepGeneration
        let version = historyVersion
        let current = history.current
        let exists = services.folderExists
        let timeout = services.checkTimeout
        let checks = services.folderChecks
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Entries known to be gone are dropped; entries that could not be checked in time are
            // passed but stay in the history. After a timeout the rest of that volume is skipped.
            var keeping: [Bool] = []
            var found = false
            var slowVolumes: Set<String> = []
            var slowFolders: [URL] = []
            for candidate in candidates {
                if candidate.isSamePlace(as: current) {
                    keeping.append(false)
                    continue
                }
                // Only the same /Volumes/X, or the folder that hung and what is below it, is skipped.
                let volume = candidate.mountedVolume
                if volume.map(slowVolumes.contains) == true || slowFolders.contains(where: { $0.contains(candidate) }) {
                    keeping.append(true)
                    continue
                }
                switch Self.check(candidate, exists, timeout, checks) {
                case .exists: found = true
                case .gone: keeping.append(false)
                case .timedOut:
                    if let volume { slowVolumes.insert(volume) } else { slowFolders.append(candidate) }
                    keeping.append(true)
                }
                if found { break }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, generation == self.stepGeneration else { return }
                    if version != self.historyVersion {
                        // The history changed while we looked: look again, never apply an old answer.
                        self.runNextStep()
                        return
                    }
                    self.stepQueue.removeFirst()
                    if found { self.takeStep(direction, keeping: keeping) }
                    self.runNextStep()
                }
            }
        }
    }

    private func takeStep(_ direction: Direction, keeping: [Bool]) {
        let ahead = direction == .back ? history.backFolders : history.forwardFolders
        // The entries before the target were dropped or skipped; the target is the next one.
        if ahead.indices.contains(keeping.count), refusesBecauseEjecting(ahead[keeping.count]) { return }
        let leaving = leavingEntry()
        let entry = direction == .back
            ? history.back(leaving: leaving, keeping: keeping)
            : history.forward(leaving: leaving, keeping: keeping)
        guard let entry else { return }
        begin(entry.folder, kind: .step, select: entry.selection, scrollY: entry.scrollY)
    }

    private enum Existence { case exists, gone, timedOut }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = Existence.timedOut
        var value: Existence {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    /// Joins a check another window may be running already; only this caller's own timeout makes
    /// the folder "slow".
    private nonisolated static func check(
        _ url: URL, _ exists: @escaping @Sendable (URL) -> Bool, _ timeout: TimeInterval, _ checks: Lookups<Bool>
    ) -> Existence {
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        checks.request("folder:" + url.standardizedFileURL.path, timeout: timeout, work: { exists(url) }) { outcome in
            if case let .value(found) = outcome { box.value = found ? .exists : .gone }
            done.signal()
        }
        done.wait()
        return box.value
    }

    // MARK: - Chrome

    private func refreshNavigationControls() {
        pathBar.canGoBack = history.canGoBack
        pathBar.canGoForward = history.canGoForward
    }

    private func refreshPathBar(force: Bool = false) {
        sidebar.show(current: model.requestedFolder)
        let target = model.requestedFolder
        guard force || (pathBarFolder.map({ !$0.isSamePlace(as: target) }) ?? true) else { return }
        pathBarFolder = target
        let urls = PathSegments.folders(for: target)
        let known = services.names.names(for: urls, slot: nameSlots.bar) { [weak self] names in
            guard let self, let shown = self.pathBarFolder, shown.isSamePlace(as: target) else { return }
            self.pathBar.setSegments(Array(zip(urls, names)))
        }
        pathBar.setSegments(Array(zip(urls, known)))
    }

    private func updateTitle() {
        let shown = model.folder
        titleFolder = shown
        let known = services.names.names(for: [shown], slot: nameSlots.title) { [weak self] names in
            guard let self, let current = self.titleFolder, current.isSamePlace(as: shown) else { return }
            self.window?.title = names[0]
        }
        window?.title = known[0]
    }

    private func refreshFreeSpace() {
        freeSpaceToken += 1
        let token = freeSpaceToken
        let folder = model.folder
        let volume = folder.volumeKey
        cancelFreeSpace?()
        // The old value stays until the new one arrives, unless it belongs to another volume.
        if freeSpaceVolume != volume { list.freeBytes = nil }
        let read = services.freeSpace
        cancelFreeSpace = services.freeSpaceLookups.request("free:" + folder.standardizedFileURL.path, work: { read(folder) }) {
            [weak self] outcome in
            guard case let .value(bytes) = outcome else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, token == self.freeSpaceToken else { return }
                    self.freeSpaceVolume = volume
                    self.list.freeBytes = bytes
                }
            }
        }
    }

    /// Looks at the folder again, as ⌘R does.
    private func reload() {
        reloadsRequested += 1
        model.reload()
        refreshFreeSpace()
        refreshPathBar(force: true)
        updateTitle()
    }

    // MARK: - Opening

    /// One folder opens here (or in a new window), several in new windows; files go to the opener.
    /// More than `openLimit` items ask first. `folder` is the folder the items belong to, when
    /// that is not the one shown any more (a menu that was built earlier).
    func open(_ items: [FileItem], newWindow: Bool, in folder: URL? = nil) {
        let base = folder ?? model.folder
        guard items.count > Self.openLimit else {
            perform(items, newWindow: newWindow, in: base)
            return
        }
        let proceed = { [weak self] in self?.perform(items, newWindow: newWindow, in: base) }
        if let confirmOpening {
            confirmOpening(items.count) { proceed() }
        } else {
            OpenConfirmation.ask(count: items.count, on: window) { proceed() }
        }
    }

    private func perform(_ items: [FileItem], newWindow: Bool, in base: URL) {
        func url(_ item: FileItem) -> URL { base.appendingPathComponent(item.name, isDirectory: item.kind == .folder) }
        let folders = items.filter { $0.kind == .folder }
        if folders.count == 1, items.count == 1, !newWindow {
            go(to: url(folders[0]))
            return
        }
        for folder in folders { requestNewWindow(url(folder)) }
        for item in items where item.kind != .folder { services.opener(url(item)) }
    }

    /// The entries of the context menu of the list.
    private func contextActions() -> ContextMenu.Actions {
        var actions = ContextMenu.Actions()
        actions.open = { [weak self] folder, items in self?.open(items, newWindow: false, in: folder) }
        actions.openInNewWindow = { [weak self] folder, items in self?.open(items, newWindow: true, in: folder) }
        actions.showPackage = { [weak self] folder, items in
            guard let item = items.first else { return }
            self?.go(to: folder.appendingPathComponent(item.name, isDirectory: true))
        }
        actions.preview = { [weak self] folder, items in
            // The window has to be key and main, or the system hands the panel to another window.
            if let self { (self.bringToFront ?? { self.window?.makeKeyAndOrderFront(nil) })() }
            self?.preview.show(items, in: folder)
        }
        actions.copyPath = { [weak self] folder, items in self?.copy(ContextMenu.pathText(for: items, in: folder)) }
        return actions
    }

    private func copy(_ text: String) {
        services.pasteboard.clearContents()
        services.pasteboard.setString(text, forType: .string)
    }

    // MARK: - Sidebar

    /// The width of the sidebar in points, remembered with the window.
    var sidebarWidth: Double {
        get {
            guard let item = split.splitViewItems.first, !item.isCollapsed else { return lastSidebarWidth ?? Self.standardSidebarWidth }
            return Double(item.viewController.view.frame.width.rounded())
        }
        set {
            let width = min(max(newValue, Self.sidebarWidths.lowerBound), Self.sidebarWidths.upperBound)
            split.splitView.setPosition(CGFloat(width), ofDividerAt: 0)
            // macOS 26 insets the sidebar from the divider. The width of the sidebar itself is what
            // is saved, so it is also what is set; otherwise it would shrink with every start.
            if let shown = split.splitViewItems.first?.viewController.view.frame.width, shown != CGFloat(width) {
                split.splitView.setPosition(2 * CGFloat(width) - shown, ofDividerAt: 0)
            }
            lastSidebarWidth = sidebarWidth
        }
    }

    private func sidebarMayHaveChanged() {
        guard split.splitViewItems.first?.isCollapsed == false else { return }
        let width = sidebarWidth
        guard width != lastSidebarWidth else { return }
        lastSidebarWidth = width
        onStateChange?(self)
    }

    /// A new window, unless the folder lies on a volume that is being ejected.
    private func requestNewWindow(_ url: URL) {
        guard !refusesBecauseEjecting(url) else { return }
        onOpenInNewWindow?(url)
    }

    /// Nothing opens on a volume while it is being ejected; the user is told in the status bar.
    private func refusesBecauseEjecting(_ url: URL) -> Bool {
        guard let text = sidebarSource.ejectionRefusal(for: url) else { return false }
        list.statusBar.showMessage(text)
        return true
    }

    private func openFromSidebar(_ url: URL, newWindow: Bool) {
        list.statusBar.clearMessage()
        if newWindow {
            requestNewWindow(url)
        } else if url.isSamePlace(as: model.requestedFolder), url.isSamePlace(as: model.folder), pending == nil {
            // Already shown: nothing to do, the filter and the selection stay.
            return
        } else {
            go(to: url)
        }
    }

    // MARK: - Eject

    /// The ejectable volume the shown folder lies on.
    private var ejectableVolume: Volume? {
        sidebarSource.volume(containing: model.folder).flatMap { $0.isEjectable && !sidebarSource.isEjecting($0) ? $0 : nil }
    }

    func eject(_ volume: Volume) {
        guard !sidebarSource.isEjecting(volume) else { return }
        list.statusBar.clearMessage()
        let source = sidebarSource
        Task { @MainActor [weak self] in
            guard let outcome = await source.eject(volume), let self, !self.isClosed else { return }
            self.finishEject(outcome, volume: volume)
        }
    }

    private func finishEject(_ outcome: SidebarSource.EjectOutcome, volume: Volume) {
        switch outcome {
        case let .ejected(names, isNetwork, isDiskImage):
            list.statusBar.showMessage(Strings.ejected(names, isNetwork: isNetwork, isDiskImage: isDiskImage))
        case let .failed(error):
            let text = Strings.ejectFailure(error)
            presentFailure(title: text.title, detail: text.detail)
        case .stillInUse:
            presentFailure(title: Strings.ejectBlockedByWindow(volume.name), detail: nil)
        }
    }

    private func presentFailure(title: String, detail: String?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        if let detail { alert.informativeText = detail }
        alert.addButton(withTitle: Strings.ok)
        if let presentSheet {
            presentSheet(alert)
        } else if let window {
            alert.beginSheetModal(for: window)
        }
    }

    // MARK: - Sorting and view settings

    private func headerClicked(_ key: FinderchenKit.SortOrder.Key) {
        // While another folder is opening, the header belongs to rows that are about to go.
        guard model.requestedFolder.isSamePlace(as: model.folder) else { return }
        let order = model.sort.toggled(key)
        let folder = model.folder
        services.sorts.value.set(order, for: folder)
        model.sort = order
        list.refreshSortIndicator()
        onSortChange?(self, folder)
    }

    /// Another window changed the order of the folder shown here.
    func syncSort(of folder: URL) {
        guard model.requestedFolder.isSamePlace(as: folder), model.folder.isSamePlace(as: folder) else { return }
        let order = services.sorts.value.order(for: folder)
        guard order != model.sort else { return }
        model.sort = order
        list.refreshSortIndicator()
    }

    func applyViewSettings() {
        model.showHidden = services.view.value.showHidden
    }

    // MARK: - Path text field

    private func submitPath(_ text: String) {
        pathToken += 1
        let token = pathToken
        let relative = model.folder
        let home = services.home
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let target = PathInput.resolve(text, relativeTo: relative, home: home)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finishPath(target, token: token) }
            }
        }
    }

    private func finishPath(_ target: PathInput.Target, token: Int) {
        // A late answer after Esc finds a closed field and a newer token.
        guard token == pathToken, pathBar.isEditing else { return }
        switch target {
        case let .folder(url):
            go(to: url)
        case let .file(url):
            go(to: url.deletingLastPathComponent(), select: [url.lastPathComponent])
        case .notFound:
            pathBar.showError()
        }
    }

    private func closePathField() {
        pathToken += 1
        guard pathBar.isEditing else { return }
        pathBar.endEditing()
        window?.makeFirstResponder(list.table)
    }

    private func pathEditingEnded() {
        pathToken += 1
        window?.makeFirstResponder(list.table)
    }

    // MARK: - Menu actions

    @objc func newBrowserWindow(_ sender: Any?) {
        requestNewWindow(model.folder)
    }

    @objc func openSelection(_ sender: Any?) {
        let items = list.selectedItems
        if !items.isEmpty { open(items, newWindow: false) }
    }

    @objc func copyPath(_ sender: Any?) {
        copy(ContextMenu.pathText(for: list.selectedItems, in: model.folder))
    }

    @objc func togglePreview(_ sender: Any?) {
        preview.toggle()
    }

    @objc func toggleHiddenFiles(_ sender: Any?) {
        services.view.value.showHidden.toggle()
        applyViewSettings()
        onViewSettingsChange?()
    }

    @objc func ejectVolume(_ sender: Any?) {
        if let volume = ejectableVolume { eject(volume) }
    }

    @objc func reloadFolder(_ sender: Any?) {
        reload()
    }

    @objc func goBack(_ sender: Any?) { step(.back) }
    @objc func goForward(_ sender: Any?) { step(.forward) }

    @objc func goToEnclosingFolder(_ sender: Any?) {
        let folder = model.folder
        guard folder.standardizedFileURL.path != "/" else { return }
        go(to: folder.deletingLastPathComponent(), select: [folder.lastPathComponent])
    }

    @objc func enterPath(_ sender: Any?) {
        pathBar.beginEditing(text: model.requestedFolder.standardizedFileURL.path)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(BrowserActions.goBack(_:)): return history.canGoBack
        case #selector(BrowserActions.goForward(_:)): return history.canGoForward
        // In the path field Command+Up and Command+Down move the cursor.
        case #selector(BrowserActions.goToEnclosingFolder(_:)): return !pathBar.isEditing && model.folder.standardizedFileURL.path != "/"
        case #selector(BrowserActions.openSelection(_:)): return !pathBar.isEditing && !list.selectedItems.isEmpty
        case #selector(BrowserActions.togglePreview(_:)): return preview.isOpen || !list.selectedItems.isEmpty
        case #selector(BrowserActions.ejectVolume(_:)):
            // Only the volumes the sidebar already knows are looked at: no file access here.
            let volume = ejectableVolume
            item.title = volume.map { Strings.ejectNamed($0.name) } ?? Strings.eject
            return volume != nil
        case #selector(BrowserActions.toggleHiddenFiles(_:)):
            item.state = services.view.value.showHidden ? .on : .off
            return true
        default: return true
        }
    }

    // MARK: - Window

    func windowWillClose(_ notification: Notification) {
        isClosed = true
        preview.windowWillClose()
        if let splitObserver { NotificationCenter.default.removeObserver(splitObserver) }
        splitObserver = nil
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

    /// Sends the window to the home folder. Returns true once the rows of `volume` are gone, false
    /// when that did not happen within `limit`.
    func leave(_ volume: URL, home: URL, limit: TimeInterval = 5) async -> Bool {
        guard volume.contains(model.folder) || volume.contains(model.requestedFolder) else { return true }
        go(to: home)
        let deadline = Date().addingTimeInterval(limit)
        while volume.contains(model.folder) || volume.contains(model.requestedFolder) {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }
}
