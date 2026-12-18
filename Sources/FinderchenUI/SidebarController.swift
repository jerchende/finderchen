import AppKit
import FinderchenKit

/// What a row stands for, by its content and not by its place: a press is bound to this, so a list
/// that changes under the mouse cannot send the click to another entry.
enum SidebarEntry: Hashable {
    case favorite(URL)
    case device(url: URL, deviceID: String?, identity: String?)

    init(_ volume: Volume) {
        self = .device(url: volume.url.standardizedFileURL, deviceID: volume.deviceID, identity: volume.identity)
    }

    init(favorite url: URL) {
        self = .favorite(url.standardizedFileURL)
    }
}

/// The left column of a window: favorites and devices as a source list. It shows what the shared
/// `SidebarSource` holds and reports clicks, drops and eject requests to its owner; it never
/// changes folders or moves anything on disk itself.
final class SidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    /// A row was clicked (or chosen with the keyboard); `newWindow` for Command or the menu.
    var onOpen: ((URL, _ newWindow: Bool) -> Void)?
    var onEject: ((Volume) -> Void)?
    /// A drop contained something that cannot be a favorite.
    /// `timedOut`: an item could not be checked in time.
    var onRefusedDrop: ((_ timedOut: Bool) -> Void)?
    /// What a drop on a favourite or a device would do now; the owner asks its `DropCoordinator`.
    var onDropUpdate: ((NSDraggingInfo, URL) -> NSDragOperation)?
    /// The mouse is where nothing is moved or copied.
    var onDropWithdraw: ((NSDraggingInfo) -> Void)?
    /// The drop on a favourite or a device; returns whether it was taken.
    var onDrop: ((NSDraggingInfo, URL) -> Bool)?
    /// Called after a mouse click that moved the keyboard focus here: the owner takes it back.
    var returnFocus: (() -> Void)? {
        get { table.returnFocus }
        set { table.returnFocus = newValue }
    }

    /// Runs right after a press was recorded and before it is tracked. Tests change the lists here.
    var pressHook: (() -> Void)?

    static let favoriteType = NSPasteboard.PasteboardType("net.erchen.finderchen.favorite")

    let table = SidebarTableView()

    /// What the pasteboard of a drag holds.
    enum DropPayload: Equatable {
        /// Items from outside; only the places are looked at when the mouse is over the list.
        case urls([URL])
        /// A favorite of this list, by its folder.
        case favorite(URL)
    }

    struct RowInfo: Equatable {
        let title: String
        let isHeader: Bool
        let isDimmed: Bool
        let tooltip: String?
    }

    private enum Row {
        case header(String)
        /// What was shown when the table was loaded: a row keeps meaning the same entry even if the
        /// source has changed since.
        case favorite(SidebarSource.Favorite)
        case device(Volume)
    }

    private let source: SidebarSource
    private var rows: [Row] = []
    private var current: URL?
    private var isProgrammatic = false
    private var pressed: SidebarEntry?
    private var pressDepth = 0
    private var needsReload = false

    init(source: SidebarSource) {
        self.source = source
        super.init(nibName: nil, bundle: nil)
        source.observe(self) { [weak self] in self?.reload() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - View

    override func loadView() {
        let effect = NSVisualEffectView()
        effect.material = .sidebar
        effect.blendingMode = .behindWindow
        effect.state = .followsWindowActiveState

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sidebar"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = .default
        table.floatsGroupRows = false
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.registerForDraggedTypes(DropCoordinator.draggedTypes + [Self.favoriteType])
        // Reordering stays inside the app; nothing a user drags out of here can move a folder.
        table.setDraggingSourceOperationMask(.generic, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.setAccessibilityLabel(Strings.sidebarList)
        table.menuProvider = { [weak self] row in self?.menu(forRow: row) }
        table.onPress = { [weak self] row in
            guard let self else { return }
            beginPress()
            pressed = entry(at: row)
            pressHook?()
        }
        table.onClick = { [weak self] row, flags in self?.released(on: row, flags: flags) }
        table.onTrackingEnd = { [weak self] in
            self?.pressed = nil
            self?.endPress()
        }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.frame = effect.bounds
        scroll.autoresizingMask = [.width, .height]
        effect.addSubview(scroll)
        view = effect
        reload()
    }

    /// The column is sized here and not left to the table: it sizes the column while the window is
    /// still being built, and a column that does not fill the table then is never resized again.
    override func viewDidLayout() {
        super.viewDidLayout()
        table.sizeLastColumnToFit()
    }

    // MARK: - Content

    /// While a mouse button is down in the list nothing is reloaded, so the rows stay where the
    /// user aimed; the list catches up when the button is up.
    private func beginPress() { pressDepth += 1 }

    private func endPress() {
        pressDepth = max(pressDepth - 1, 0)
        guard pressDepth == 0 else { return }
        // Whatever the press did (or did not do), the highlight belongs to the current folder.
        if needsReload { reload() } else { applyHighlight() }
    }

    private func reload() {
        guard pressDepth == 0 else {
            needsReload = true
            return
        }
        needsReload = false
        var built: [Row] = [.header(Strings.favorites)]
        built += source.favorites.map { Row.favorite($0) }
        built.append(.header(Strings.devices))
        built += source.volumes.map { Row.device($0) }
        rows = built
        guard isViewLoaded else { return }
        table.reloadData()
        applyHighlight()
    }

    /// Titles and states of all rows, for tests and accessibility checks.
    var rowInfos: [RowInfo] { rows.indices.map { info(at: $0) } }

    private func info(at index: Int) -> RowInfo {
        switch rows[index] {
        case let .header(title):
            return RowInfo(title: title, isHeader: true, isDimmed: false, tooltip: nil)
        case let .favorite(favorite):
            return RowInfo(
                title: favorite.name, isHeader: false, isDimmed: !favorite.exists,
                tooltip: favorite.exists ? nil : Strings.favoriteMissing)
        case let .device(volume):
            return RowInfo(
                title: volume.name, isHeader: false, isDimmed: false,
                tooltip: volume.freeBytes.map { Strings.freeSpace(Formatters.size($0)) })
        }
    }

    /// The folders a drop on a row would go into: usable favourites and devices, for the facts a drag asks ahead.
    var dropTargets: [URL] {
        rows.indices.compactMap { dropFolder(row: $0) }
    }

    private func entry(at row: Int) -> SidebarEntry? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .header: return nil
        case let .favorite(favorite): return SidebarEntry(favorite: favorite.url)
        case let .device(volume): return SidebarEntry(volume)
        }
    }

    private func url(of entry: SidebarEntry) -> URL {
        switch entry {
        case let .favorite(url): return url
        case let .device(url, _, _): return url
        }
    }

    /// The volume the entry stands for, if it is still in the source.
    private func volume(of entry: SidebarEntry) -> Volume? {
        guard case .device = entry else { return nil }
        return source.volumes.first { SidebarEntry($0) == entry }
    }

    /// Whether the entry can still be used: its favorite exists, or its volume is still there.
    private func isUsable(_ entry: SidebarEntry) -> Bool {
        switch entry {
        case let .favorite(url):
            return source.favorites.contains { $0.exists && SidebarEntry(favorite: $0.url) == .favorite(url) }
        case .device:
            return volume(of: entry) != nil
        }
    }

    private func isOpenable(row: Int) -> Bool {
        entry(at: row).map(isUsable) ?? false
    }

    // MARK: - Highlight

    /// Highlights the entry whose folder is exactly `folder`, favorites first, or nothing. Never
    /// opens anything.
    func show(current folder: URL) {
        current = folder
        applyHighlight()
    }

    /// The title of the highlighted row.
    var highlightedTitle: String? {
        let row = table.selectedRow
        return rows.indices.contains(row) ? info(at: row).title : nil
    }

    private func applyHighlight() {
        guard isViewLoaded, pressDepth == 0 else { return }
        var match: Int?
        if let current {
            match = rows.indices.first { index in
                guard case let .favorite(favorite) = rows[index] else { return false }
                return favorite.exists && favorite.url.isSamePlace(as: current)
            }
            if match == nil {
                match = rows.indices.first { index in
                    guard case let .device(volume) = rows[index] else { return false }
                    return volume.url.isSamePlace(as: current)
                }
            }
        }
        isProgrammatic = true
        defer { isProgrammatic = false }
        if let match {
            if table.selectedRow != match { table.selectRowIndexes([match], byExtendingSelection: false) }
        } else if table.selectedRow >= 0 {
            table.deselectAll(nil)
        }
    }

    // MARK: - Clicks

    /// The mouse went up. It only counts for the entry that was pressed, and only if that entry is
    /// still in the list and still under the pointer.
    private func released(on row: Int, flags: NSEvent.ModifierFlags) {
        guard let pressed, entry(at: row) == pressed else { return }
        perform(pressed, newWindow: flags.contains(.command))
    }

    private func perform(_ entry: SidebarEntry, newWindow: Bool) {
        guard isUsable(entry) else { return }
        onOpen?(url(of: entry), newWindow)
    }

    private func requestEject(_ entry: SidebarEntry) {
        guard let volume = volume(of: entry), volume.isEjectable else { return }
        onEject?(volume)
    }

    /// What a click on `row` does.
    func activate(row: Int, newWindow: Bool) {
        guard let entry = entry(at: row) else { return }
        perform(entry, newWindow: newWindow)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { isOpenable(row: row) }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // Arrow keys open what they land on; clicks are handled by the table and highlighting
        // from outside is silent.
        guard !isProgrammatic, !table.isTracking else { return }
        let row = table.selectedRow
        if row >= 0 { activate(row: row, newWindow: false) }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("sidebar-cell")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? SidebarCellView) ?? SidebarCellView()
        cell.identifier = identifier
        cell.onPressBegan = { [weak self] in
            guard let self else { return }
            beginPress()
            pressHook?()
        }
        cell.onPressEnded = { [weak self] in self?.endPress() }
        let info = info(at: row)
        switch rows[row] {
        case .header:
            cell.configureHeader(info.title)
        case let .favorite(favorite):
            cell.configure(title: info.title, symbol: SidebarIcons.symbol(forFavorite: favorite.url), dimmed: info.isDimmed)
            cell.toolTip = info.tooltip
            cell.setEject(nil)
            cell.setAccessibilityLabel(info.isDimmed ? "\(info.title), \(Strings.favoriteMissing)" : info.title)
        case let .device(volume):
            let entry = SidebarEntry(volume)
            cell.configure(title: info.title, symbol: SidebarIcons.symbol(for: volume), dimmed: false)
            cell.toolTip = info.tooltip
            cell.setAccessibilityLabel(info.title)
            if volume.isEjectable {
                cell.setEject(.init(
                    label: Strings.ejectVolume(volume.name), volumeName: volume.name, isBusy: source.isEjecting(volume),
                    token: entry, action: { [weak self] in self?.requestEject(entry) }))
            } else {
                cell.setEject(nil)
            }
        }
        return cell
    }

    /// The eject control of a device row, for tests.
    func ejectControl(row: Int) -> (isVisible: Bool, label: String?, isBusy: Bool)? {
        guard let cell = cell(row: row) else { return nil }
        return (cell.isEjectVisible, cell.ejectLabel, cell.isEjectBusy)
    }

    /// Presses the eject control of a device row (no mouse).
    func pressEject(row: Int) {
        cell(row: row)?.pressEject()
    }

    /// The eject symbol itself, for tests that press it with the mouse.
    func ejectButton(row: Int) -> NSButton? {
        cell(row: row)?.ejectControlForTests
    }

    private func cell(row: Int) -> SidebarCellView? {
        guard isViewLoaded, rows.indices.contains(row) else { return nil }
        return table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView
    }

    // MARK: - Context menu

    func menu(forRow row: Int) -> NSMenu? {
        guard let entry = entry(at: row) else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let usable = isUsable(entry)
        let open = ActionItem(Strings.open) { [weak self] in self?.perform(entry, newWindow: false) }
        let openNew = ActionItem(Strings.openInNewWindow) { [weak self] in self?.perform(entry, newWindow: true) }
        open.isEnabled = usable
        openNew.isEnabled = usable
        menu.addItem(open)
        menu.addItem(openNew)
        switch entry {
        case let .favorite(url):
            menu.addItem(.separator())
            menu.addItem(ActionItem(Strings.removeFromFavorites) { [weak self] in self?.source.removeFavorite(url) })
        case .device:
            if let volume = volume(of: entry), volume.isEjectable {
                menu.addItem(.separator())
                let eject = ActionItem(Strings.eject) { [weak self] in self?.requestEject(entry) }
                eject.isEnabled = !source.isEjecting(volume)
                menu.addItem(eject)
            }
        }
        return menu
    }

    // MARK: - Drag and drop

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard rows.indices.contains(row), case let .favorite(favorite) = rows[row] else { return nil }
        let item = NSPasteboardItem()
        item.setString(favorite.url.absoluteString, forType: Self.favoriteType)
        return item
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        table.didDrag = true
    }

    /// While the mouse is over the list only the kind of the items is looked at: reading the
    /// places themselves can resolve file references, which may touch the file system.
    private func hoverPayload(of info: NSDraggingInfo) -> DropPayload? {
        let board = info.draggingPasteboard
        if let text = board.string(forType: Self.favoriteType), let url = URL(string: text) { return .favorite(url) }
        return board.types?.contains(.fileURL) == true ? .urls([]) : nil
    }

    private func dropPayload(of info: NSDraggingInfo) -> DropPayload? {
        let board = info.draggingPasteboard
        if let text = board.string(forType: Self.favoriteType), let url = URL(string: text) { return .favorite(url) }
        let urls = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.isEmpty ? nil : .urls(urls)
    }

    /// The favorites position (counted before the drop) for a drop above `row`, or nil when the
    /// place is not between favorites.
    private func position(row: Int, operation: NSTableView.DropOperation) -> Int? {
        guard operation == .above, row >= 1, row <= 1 + source.favorites.count else { return nil }
        return row - 1
    }

    /// What a drop above `row` would do: link for items from outside, generic for reordering,
    /// nothing otherwise. Moving and copying are never offered.
    func dropOperation(
        for payload: DropPayload, row: Int, operation: NSTableView.DropOperation, sourceMask: NSDragOperation
    ) -> NSDragOperation {
        guard position(row: row, operation: operation) != nil else { return [] }
        switch payload {
        case let .favorite(url):
            let known = source.favorites.contains { SidebarEntry(favorite: $0.url) == SidebarEntry(favorite: url) }
            return known && sourceMask.contains(.generic) ? .generic : []
        case .urls:
            if sourceMask.contains(.link) { return .link }
            return sourceMask.contains(.generic) ? .generic : []
        }
    }

    /// Files or promised files, and no favourite of this list: what a favourite or a device takes. Types only.
    private func isFileDrop(_ info: NSDraggingInfo) -> Bool {
        let board = info.draggingPasteboard
        guard board.string(forType: Self.favoriteType) == nil else { return false }
        return !Set(board.types ?? []).isDisjoint(with: DropCoordinator.draggedTypes)
    }

    /// The folder a drop onto `row` goes into: a favourite that exists or a device that is still there.
    private func dropFolder(row: Int) -> URL? {
        guard let entry = entry(at: row), isUsable(entry) else { return nil }
        return url(of: entry)
    }

    /// Onto a favourite or a device, items are moved or copied as the `DropCoordinator` decides; a dragged favourite
    /// has no such target. Between favourites, items are linked as before.
    func tableView(
        _ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation
    ) -> NSDragOperation {
        let payload = hoverPayload(of: info)
        if operation == .on, isFileDrop(info), let folder = dropFolder(row: row) {
            return onDropUpdate?(info, folder) ?? []
        }
        onDropWithdraw?(info)
        guard let payload else { return [] }
        return dropOperation(for: payload, row: row, operation: operation, sourceMask: info.draggingSourceOperationMask)
    }

    /// Applies a drop above `row`. Items from outside are resolved and checked in the background
    /// before they are added; what is no folder is refused.
    @discardableResult
    func acceptDrop(_ payload: DropPayload, row: Int, completion: (() -> Void)? = nil) -> Bool {
        guard let position = position(row: row, operation: .above) else { return false }
        let neighbour = source.favorites.indices.contains(position) ? source.favorites[position].url : nil
        switch payload {
        case let .favorite(url):
            source.moveFavorite(url, before: neighbour)
            completion?()
        case let .urls(urls):
            source.addFavorites(urls, at: position) { [weak self] refused, timedOut in
                if refused > 0 { self?.onRefusedDrop?(timedOut > 0) }
                completion?()
            }
        }
        return true
    }

    func tableView(
        _ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation
    ) -> Bool {
        if dropOperation == .on {
            guard isFileDrop(info), let folder = dropFolder(row: row) else { return false }
            return onDrop?(info, folder) ?? false
        }
        guard dropOperation == .above, let payload = dropPayload(of: info) else { return false }
        return acceptDrop(payload, row: row)
    }
}

/// A context menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}

