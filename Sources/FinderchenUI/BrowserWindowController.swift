import AppKit
import FinderchenKit

extension URL {
    /// Same folder by path; no file access.
    func isSamePlace(as other: URL) -> Bool {
        standardizedFileURL.path == other.standardizedFileURL.path
    }

    /// True for the folder itself and everything below it; no file access.
    func contains(_ other: URL) -> Bool {
        let base = standardizedFileURL.path
        let path = other.standardizedFileURL.path
        if base == "/" { return true }
        return path == base || path.hasPrefix(base + "/")
    }
}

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
    private(set) var history: NavigationHistory

    /// The folder, selection or frame changed: worth saving.
    var onStateChange: ((BrowserWindowController) -> Void)?
    var onOpenInNewWindow: ((URL) -> Void)?
    /// The order of a folder was changed here; other windows showing it follow.
    var onSortChange: ((BrowserWindowController, URL) -> Void)?
    var onViewSettingsChange: (() -> Void)?
    var onClose: ((BrowserWindowController) -> Void)?

    private(set) var reloadsRequested = 0

    private let services: Services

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
    }

    private var pending: Pending?
    private var stepToken = 0
    private var pathToken = 0
    private var freeSpaceToken = 0
    private var pathBarFolder: URL?
    private var titleFolder: URL?

    init(folder: URL, select: Set<String>, services: Services) {
        self.services = services
        let model = FolderModel()
        self.model = model
        model.showHidden = services.view.value.showHidden
        list = FileListController(model: model, icons: services.icons)
        history = NavigationHistory(start: folder)

        let split = NSSplitViewController()
        let sidebar = NSSplitViewItem(sidebarWithViewController: SidebarContainerController())
        sidebar.minimumThickness = 150
        sidebar.maximumThickness = 320
        sidebar.canCollapse = true
        let content = BrowserContentController(pathBar: pathBar, list: list)
        let main = NSSplitViewItem(viewController: content)
        main.minimumThickness = 320
        split.addSplitViewItem(sidebar)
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
        split.splitView.setPosition(190, ofDividerAt: 0)

        list.onOpen = { [weak self] items, newWindow in self?.open(items, newWindow: newWindow) }
        list.onSort = { [weak self] key in self?.headerClicked(key) }
        list.onModelChange = { [weak self] change in self?.modelChanged(change) }
        pathBar.onSelect = { [weak self] url in self?.go(to: url) }
        pathBar.onBack = { [weak self] in self?.goBack(nil) }
        pathBar.onForward = { [weak self] in self?.goForward(nil) }
        pathBar.onSubmit = { [weak self] text in self?.submitPath(text) }
        pathBar.onEndEditing = { [weak self] in self?.pathEditingEnded() }

        window.title = services.names.names(for: [folder], resolved: { [weak self] names in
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
        if target.isSamePlace(as: model.folder), target.isSamePlace(as: model.requestedFolder), pending == nil {
            // Already there and nothing is going on: only the selection changes.
            model.filter = ""
            list.showSelection(select)
            return
        }
        begin(target, kind: .visit, select: select, scrollY: nil)
    }

    private func begin(_ folder: URL, kind: Pending.Kind, select: Set<String>, scrollY: Double?) {
        stepToken += 1
        closePathField()
        pending = Pending(kind: kind, folder: folder, select: select, scrollY: scrollY, leaving: leavingEntry())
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
        if change == .replaced {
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

    private func step(_ direction: Direction) {
        let candidates = direction == .back ? history.backFolders : history.forwardFolders
        guard !candidates.isEmpty else { return }
        stepToken += 1
        let token = stepToken
        let current = history.current
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Steps whose folder is gone (or is where we are) are skipped.
            var skipped = 0
            var found = false
            for candidate in candidates {
                if !candidate.isSamePlace(as: current), Self.isFolder(candidate) {
                    found = true
                    break
                }
                skipped += 1
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, token == self.stepToken, found else { return }
                    self.takeStep(direction, skipping: skipped)
                }
            }
        }
    }

    private func takeStep(_ direction: Direction, skipping skipped: Int) {
        let leaving = leavingEntry()
        let entry = direction == .back
            ? history.back(leaving: leaving, discarding: skipped)
            : history.forward(leaving: leaving, discarding: skipped)
        guard let entry else { return }
        begin(entry.folder, kind: .step, select: entry.selection, scrollY: entry.scrollY)
    }

    private nonisolated static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    // MARK: - Chrome

    private func refreshNavigationControls() {
        pathBar.canGoBack = history.canGoBack
        pathBar.canGoForward = history.canGoForward
    }

    private func refreshPathBar() {
        let target = model.requestedFolder
        guard pathBarFolder.map({ !$0.isSamePlace(as: target) }) ?? true else { return }
        pathBarFolder = target
        let urls = PathSegments.folders(for: target)
        let known = services.names.names(for: urls) { [weak self] names in
            guard let self, let shown = self.pathBarFolder, shown.isSamePlace(as: target) else { return }
            self.pathBar.setSegments(Array(zip(urls, names)))
        }
        pathBar.setSegments(Array(zip(urls, known)))
    }

    private func updateTitle() {
        let shown = model.folder
        titleFolder = shown
        window?.representedURL = shown
        let known = services.names.names(for: [shown]) { [weak self] names in
            guard let self, let current = self.titleFolder, current.isSamePlace(as: shown) else { return }
            self.window?.title = names[0]
        }
        window?.title = known[0]
    }

    private func refreshFreeSpace() {
        freeSpaceToken += 1
        let token = freeSpaceToken
        let folder = model.folder
        let read = services.freeSpace
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let bytes = read(folder)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, token == self.freeSpaceToken else { return }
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
    }

    // MARK: - Opening

    /// One folder opens here (or in a new window), several in new windows; files go to the opener.
    func open(_ items: [FileItem], newWindow: Bool) {
        let base = model.folder
        func url(_ item: FileItem) -> URL { base.appendingPathComponent(item.name, isDirectory: item.kind == .folder) }
        let folders = items.filter { $0.kind == .folder }
        if folders.count == 1, items.count == 1, !newWindow {
            go(to: url(folders[0]))
            return
        }
        for folder in folders.prefix(Self.openLimit) { onOpenInNewWindow?(url(folder)) }
        for item in items where item.kind != .folder { services.opener(url(item)) }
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
        onOpenInNewWindow?(model.folder)
    }

    @objc func openSelection(_ sender: Any?) {
        let items = list.selectedItems
        if !items.isEmpty { open(items, newWindow: false) }
    }

    @objc func copyPath(_ sender: Any?) {
        let base = model.folder
        let selected = list.selectedItems
        let paths = selected.isEmpty ? [base.path] : selected.map { base.appendingPathComponent($0.name).path }
        services.pasteboard.clearContents()
        services.pasteboard.setString(paths.joined(separator: "\n"), forType: .string)
    }

    @objc func toggleHiddenFiles(_ sender: Any?) {
        services.view.value.showHidden.toggle()
        applyViewSettings()
        onViewSettingsChange?()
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
        case #selector(BrowserActions.goToEnclosingFolder(_:)): return model.folder.standardizedFileURL.path != "/"
        case #selector(BrowserActions.openSelection(_:)): return !list.selectedItems.isEmpty
        case #selector(BrowserActions.toggleHiddenFiles(_:)):
            item.state = services.view.value.showHidden ? .on : .off
            return true
        default: return true
        }
    }

    // MARK: - Window

    func windowWillClose(_ notification: Notification) {
        pathToken += 1
        stepToken += 1
        onClose?(self)
    }

    func windowDidMove(_ notification: Notification) { onStateChange?(self) }
    func windowDidEndLiveResize(_ notification: Notification) { onStateChange?(self) }

    /// Folders on network volumes only learn about changes from this Mac, so they are read
    /// again when the window comes to the front.
    func windowDidBecomeKey(_ notification: Notification) {
        let folder = model.folder
        let isNetwork = services.isNetwork
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard isNetwork(folder) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.model.folder.isSamePlace(as: folder) else { return }
                    self.reload()
                }
            }
        }
    }

    /// Sends the window to the home folder and returns once the rows of `volume` are gone.
    func leave(_ volume: URL, home: URL) async {
        guard volume.contains(model.folder) || volume.contains(model.requestedFolder) else { return }
        go(to: home)
        let deadline = Date().addingTimeInterval(5)
        while volume.contains(model.folder), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// Path bar on top of the list; the bar sits in the transparent title bar.
private final class BrowserContentController: NSViewController {
    private let pathBar: PathBar
    private let list: FileListController

    init(pathBar: PathBar, list: FileListController) {
        self.pathBar = pathBar
        self.list = list
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let container = ContentView()
        container.pathBar = pathBar
        addChild(list)
        container.list = list.view
        container.addSubview(list.view)
        container.addSubview(container.separator)
        container.addSubview(pathBar)
        view = container
    }
}

private final class ContentView: NSView {
    var pathBar: PathBar!
    var list: NSView!
    let separator = NSBox()

    override init(frame: NSRect) {
        super.init(frame: frame)
        separator.boxType = .separator
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        var barHeight = PathBar.height
        var inset: CGFloat = 12
        if let zoom = window?.standardWindowButton(.zoomButton), zoom.superview != nil {
            let frame = convert(zoom.bounds, from: zoom)
            // The bar is as tall as it takes to centre it on the window buttons.
            barHeight = max(barHeight - 4, ((bounds.height - frame.midY) * 2).rounded())
            // Without a sidebar the buttons are above the bar: leave them room.
            if frame.maxX > 0 { inset = frame.maxX + 12 }
        }
        pathBar.leadingInset = inset
        pathBar.frame = NSRect(x: 0, y: bounds.height - barHeight, width: bounds.width, height: barHeight)
        separator.frame = NSRect(x: 0, y: bounds.height - barHeight - 1, width: bounds.width, height: 1)
        list.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height - barHeight - 1, 0))
    }
}
