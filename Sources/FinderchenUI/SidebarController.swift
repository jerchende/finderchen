import AppKit
import FinderchenKit

/// The left column of a window: favorites and devices as a source list. It shows what the shared
/// `SidebarSource` holds and reports clicks, drops and eject requests to its owner; it never
/// changes folders or moves anything on disk itself.
final class SidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    /// A row was clicked (or chosen with the keyboard); `newWindow` for Command or the menu.
    var onOpen: ((URL, _ newWindow: Bool) -> Void)?
    var onEject: ((Volume) -> Void)?
    /// Called after a mouse click that moved the keyboard focus here: the owner takes it back.
    var returnFocus: (() -> Void)? {
        get { table.returnFocus }
        set { table.returnFocus = newValue }
    }

    static let favoriteType = NSPasteboard.PasteboardType("net.erchen.finderchen.favorite")

    let table = SidebarTableView()

    /// What the pasteboard of a drag holds.
    enum DropPayload: Equatable {
        case urls([URL])
        case favorite(Int)
    }

    struct RowInfo: Equatable {
        let title: String
        let isHeader: Bool
        let isDimmed: Bool
        let tooltip: String?
    }

    private enum Row {
        case header(String)
        case favorite(Int)
        case device(Int)
    }

    private let source: SidebarSource
    private var rows: [Row] = []
    private var current: URL?
    private var isProgrammatic = false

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
        table.registerForDraggedTypes([.fileURL, Self.favoriteType])
        // Reordering stays inside the app; nothing a user drags out of here can move a folder.
        table.setDraggingSourceOperationMask(.generic, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.setAccessibilityLabel(Strings.sidebarList)
        table.menuProvider = { [weak self] row in self?.menu(forRow: row) }
        table.onClick = { [weak self] row, flags in self?.clicked(row: row, flags: flags) }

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

    // MARK: - Content

    private func reload() {
        var built: [Row] = [.header(Strings.favorites)]
        built += source.favorites.indices.map { Row.favorite($0) }
        built.append(.header(Strings.devices))
        built += source.volumes.indices.map { Row.device($0) }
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
        case let .favorite(i):
            let favorite = source.favorites[i]
            return RowInfo(
                title: favorite.name, isHeader: false, isDimmed: !favorite.exists,
                tooltip: favorite.exists ? nil : Strings.favoriteMissing)
        case let .device(i):
            let volume = source.volumes[i]
            return RowInfo(
                title: volume.name, isHeader: false, isDimmed: false,
                tooltip: volume.freeBytes.map { Strings.freeSpace(Formatters.size($0)) })
        }
    }

    private func url(at row: Int) -> URL? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .header: return nil
        case let .favorite(i): return source.favorites[i].url
        case let .device(i): return source.volumes[i].url
        }
    }

    private func isOpenable(row: Int) -> Bool {
        guard rows.indices.contains(row) else { return false }
        switch rows[row] {
        case .header: return false
        case let .favorite(i): return source.favorites[i].exists
        case .device: return true
        }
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
        guard isViewLoaded else { return }
        var match: Int?
        if let current {
            match = rows.indices.first { index in
                guard case let .favorite(i) = rows[index] else { return false }
                return source.favorites[i].exists && source.favorites[i].url.isSamePlace(as: current)
            }
            if match == nil {
                match = rows.indices.first { index in
                    guard case let .device(i) = rows[index] else { return false }
                    return source.volumes[i].url.isSamePlace(as: current)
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

    private func clicked(row: Int, flags: NSEvent.ModifierFlags) {
        activate(row: row, newWindow: flags.contains(.command))
        // A click with Command or on a closed entry must not move the highlight.
        applyHighlight()
    }

    /// What a click on `row` does.
    func activate(row: Int, newWindow: Bool) {
        guard isOpenable(row: row), let url = url(at: row) else { return }
        onOpen?(url, newWindow)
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
        let info = info(at: row)
        switch rows[row] {
        case .header:
            cell.configureHeader(info.title)
        case let .favorite(i):
            let favorite = source.favorites[i]
            cell.configure(title: info.title, symbol: SidebarIcons.symbol(forFavorite: favorite.url), dimmed: info.isDimmed)
            cell.toolTip = info.tooltip
            cell.setEject(nil)
            cell.setAccessibilityLabel(info.isDimmed ? "\(info.title), \(Strings.favoriteMissing)" : info.title)
        case let .device(i):
            let volume = source.volumes[i]
            cell.configure(title: info.title, symbol: SidebarIcons.symbol(for: volume), dimmed: false)
            cell.toolTip = info.tooltip
            cell.setAccessibilityLabel(info.title)
            if volume.isEjectable {
                cell.setEject(.init(
                    label: Strings.ejectVolume(volume.name), isBusy: source.isEjecting(volume),
                    action: { [weak self] in self?.onEject?(volume) }))
            } else {
                cell.setEject(nil)
            }
        }
        return cell
    }

    /// The eject control of a device row, for tests.
    func ejectControl(row: Int) -> (isVisible: Bool, label: String?, isBusy: Bool)? {
        guard isViewLoaded, rows.indices.contains(row),
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView
        else { return nil }
        return (cell.isEjectVisible, cell.ejectLabel, cell.isEjectBusy)
    }

    /// Presses the eject control of a device row.
    func pressEject(row: Int) {
        (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView)?.pressEject()
    }

    // MARK: - Context menu

    func menu(forRow row: Int) -> NSMenu? {
        guard rows.indices.contains(row), let url = url(at: row) else { return nil }
        let menu = NSMenu()
        let openable = isOpenable(row: row)
        let open = ActionItem(Strings.open) { [weak self] in self?.onOpen?(url, false) }
        let openNew = ActionItem(Strings.openInNewWindow) { [weak self] in self?.onOpen?(url, true) }
        open.isEnabled = openable
        openNew.isEnabled = openable
        menu.autoenablesItems = false
        menu.addItem(open)
        menu.addItem(openNew)
        switch rows[row] {
        case .header:
            return nil
        case .favorite:
            menu.addItem(.separator())
            menu.addItem(ActionItem(Strings.removeFromFavorites) { [weak self] in self?.source.removeFavorite(url) })
        case let .device(i):
            let volume = source.volumes[i]
            if volume.isEjectable {
                menu.addItem(.separator())
                let eject = ActionItem(Strings.eject) { [weak self] in self?.onEject?(volume) }
                eject.isEnabled = !source.isEjecting(volume)
                menu.addItem(eject)
            }
        }
        return menu
    }

    // MARK: - Drag and drop

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard rows.indices.contains(row), case let .favorite(i) = rows[row] else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(i), forType: Self.favoriteType)
        return item
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        table.didDrag = true
    }

    private func payload(of info: NSDraggingInfo) -> DropPayload? {
        let board = info.draggingPasteboard
        if let text = board.string(forType: Self.favoriteType), let index = Int(text) { return .favorite(index) }
        let urls = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.isEmpty ? nil : .urls(urls.map { (($0 as NSURL).filePathURL ?? $0).standardizedFileURL })
    }

    /// The favorites position (counted before the drop) for a drop above `row`, or nil when the
    /// place is not between favorites.
    private func position(row: Int, operation: NSTableView.DropOperation) -> Int? {
        guard operation == .above, row >= 1, row <= 1 + source.favorites.count else { return nil }
        return row - 1
    }

    /// What a drop above `row` would do: link for folders from outside, generic for reordering,
    /// nothing otherwise. Moving and copying are never offered.
    func dropOperation(
        for payload: DropPayload, row: Int, operation: NSTableView.DropOperation, sourceMask: NSDragOperation
    ) -> NSDragOperation {
        guard position(row: row, operation: operation) != nil else { return [] }
        switch payload {
        case let .favorite(index):
            return source.favorites.indices.contains(index) && sourceMask.contains(.generic) ? .generic : []
        case .urls:
            if sourceMask.contains(.link) { return .link }
            return sourceMask.contains(.generic) ? .generic : []
        }
    }

    func tableView(
        _ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard let payload = payload(of: info) else { return [] }
        return dropOperation(for: payload, row: row, operation: operation, sourceMask: info.draggingSourceOperationMask)
    }

    /// Applies a drop above `row`. Folders are checked in the background before they are added.
    @discardableResult
    func acceptDrop(_ payload: DropPayload, row: Int, completion: (() -> Void)? = nil) -> Bool {
        guard let position = position(row: row, operation: .above) else { return false }
        switch payload {
        case let .favorite(index):
            guard source.favorites.indices.contains(index) else { return false }
            let target = position > index ? position - 1 : position
            source.moveFavorite(from: index, to: target)
            completion?()
        case let .urls(urls):
            source.addFavorites(urls, at: position, completion: completion)
        }
        return true
    }

    func tableView(
        _ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard dropOperation == .above, let payload = payload(of: info) else { return false }
        return acceptDrop(payload, row: row)
    }
}

/// The names of the symbols in the sidebar.
enum SidebarIcons {
    private static let places: [(String, String)] = {
        let manager = FileManager.default
        func path(_ directory: FileManager.SearchPathDirectory, _ domain: FileManager.SearchPathDomainMask = .userDomainMask) -> String? {
            manager.urls(for: directory, in: domain).first?.standardizedFileURL.path
        }
        var list: [(String?, String)] = [
            (path(.downloadsDirectory), "arrow.down.circle"),
            (path(.documentDirectory), "doc"),
            (path(.desktopDirectory), "menubar.dock.rectangle"),
            (path(.applicationDirectory, .localDomainMask), "square.grid.2x2"),
            (manager.homeDirectoryForCurrentUser.standardizedFileURL.path, "house"),
        ]
        list.append(("/Applications", "square.grid.2x2"))
        return list.compactMap { path, symbol in path.map { ($0, symbol) } }
    }()

    static func symbol(forFavorite url: URL) -> String {
        let path = url.standardizedFileURL.path
        return places.first { $0.0 == path }?.1 ?? "folder"
    }

    static func symbol(for volume: Volume) -> String {
        if volume.isNetwork { return "network" }
        return volume.isEjectable ? "externaldrive" : "internaldrive"
    }
}

/// A context menu item that runs a closure.
private final class ActionItem: NSMenuItem {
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

/// Source list table: clicks act on mouse down and give the keyboard focus back to the owner.
final class SidebarTableView: NSTableView {
    /// A click on a row, after the table has done its own work (selection, drag).
    var onClick: ((Int, NSEvent.ModifierFlags) -> Void)?
    var menuProvider: ((Int) -> NSMenu?)?
    var returnFocus: (() -> Void)?
    private(set) var isTracking = false
    var didDrag = false

    override func mouseDown(with event: NSEvent) {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        let hadFocus = window?.firstResponder === self
        isTracking = true
        didDrag = false
        super.mouseDown(with: event)
        isTracking = false
        if !hadFocus { returnFocus?() }
        if row >= 0, !didDrag { onClick?(row, event.modifierFlags) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        return row >= 0 ? menuProvider?(row) : nil
    }
}

/// One row: symbol, name and, for ejectable devices, the eject control at the right edge.
final class SidebarCellView: NSTableCellView {
    struct Eject {
        let label: String
        let isBusy: Bool
        let action: () -> Void
    }

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let ejectButton = NSButton()
    private let spinner = NSProgressIndicator()
    private var ejectAction: (() -> Void)?
    private var isHeader = false
    private var hasEject = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        icon.imageScaling = .scaleNone
        label.lineBreakMode = .byTruncatingTail
        ejectButton.isBordered = false
        ejectButton.bezelStyle = .regularSquare
        ejectButton.imagePosition = .imageOnly
        ejectButton.image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .regular))
        ejectButton.focusRingType = .none
        ejectButton.target = self
        ejectButton.action = #selector(ejectPressed)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        for view in [icon, label, ejectButton, spinner] { addSubview(view) }
        imageView = icon
        textField = label
        updateTint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configureHeader(_ title: String) {
        isHeader = true
        label.stringValue = title
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        alphaValue = 1
        icon.isHidden = true
        setEject(nil)
        toolTip = nil
        setAccessibilityLabel(title)
        needsLayout = true
    }

    func configure(title: String, symbol: String, dimmed: Bool) {
        isHeader = false
        label.stringValue = title
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.isHidden = false
        alphaValue = dimmed ? 0.4 : 1
        needsLayout = true
    }

    /// Symbols follow the accent colour, and turn white on a highlighted row.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateTint() }
    }

    private func updateTint() {
        icon.contentTintColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .controlAccentColor
        ejectButton.contentTintColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
    }

    func setEject(_ eject: Eject?) {
        ejectAction = eject?.action
        hasEject = eject != nil
        ejectButton.isHidden = eject == nil || eject?.isBusy == true
        ejectButton.toolTip = eject?.label
        ejectButton.setAccessibilityLabel(eject?.label)
        if eject?.isBusy == true { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        ejectLabel = eject?.label
        isEjectBusy = eject?.isBusy == true
        needsLayout = true
    }

    private(set) var ejectLabel: String?
    private(set) var isEjectBusy = false
    var isEjectVisible: Bool { hasEject && !ejectButton.isHidden }

    func pressEject() {
        guard isEjectVisible else { return }
        ejectPressed()
    }

    @objc private func ejectPressed() { ejectAction?() }

    override func layout() {
        super.layout()
        let height = bounds.height
        var right = bounds.width
        if hasEject {
            let side: CGFloat = 16
            let frame = NSRect(x: right - side - 4, y: ((height - side) / 2).rounded(), width: side, height: side)
            ejectButton.frame = frame
            spinner.frame = frame
            right = frame.minX - 4
        }
        var left: CGFloat = 0
        if !isHeader {
            icon.frame = NSRect(x: 0, y: ((height - 20) / 2).rounded(), width: 20, height: 20)
            left = 28
        }
        let size = label.intrinsicContentSize.height
        label.frame = NSRect(x: left, y: ((height - size) / 2).rounded(), width: max(right - left, 0), height: size)
    }
}
