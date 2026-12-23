import AppKit
import FinderchenKit

/// The file list of one window: table, status bar and the texts in the middle of the list.
/// It shows what `model` holds; the selection lives in `model.selection`, and typing changes
/// `model.filter`. Navigation is left to the owner through the callbacks.
final class FileListController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    /// Inside finderchen the target decides with the keys; between favourites a folder is only linked.
    static let localDragMask: NSDragOperation = [.copy, .move, .generic, .link]
    /// Other apps the same, and the Trash in the Dock: that ends in `.delete`, and the list trashes the items.
    static let externalDragMask: NSDragOperation = localDragMask.union(.delete)

    let table = FileTableView()
    let statusBar = StatusBar()

    /// Items to open and whether that is meant for a new window (Command + double click).
    var onOpen: (([FileItem], _ newWindow: Bool) -> Void)?
    /// A header was clicked; the order itself is changed by the owner.
    var onSort: ((FinderchenKit.SortOrder.Key) -> Void)?
    /// Space was pressed with a selection.
    var onPreview: (([FileItem]) -> Void)?
    /// The entries of the context menu; the window fills them in.
    var contextActions = ContextMenu.Actions()
    /// The selection of the table changed, by the user or from the model.
    var onSelectionChange: (() -> Void)?
    /// The user changed the selection (not the model or the list itself).
    var onUserSelection: (() -> Void)?
    /// The user typed, shortened or cleared the filter.
    var onUserFilter: (() -> Void)?
    /// Called after the list has processed a change of the model.
    var onModelChange: ((FolderModel.Change) -> Void)?
    /// A key of the list that belongs to the search field while it is open; true when the window took it.
    var onSearchKey: ((SearchKey) -> Bool)?

    enum SearchKey: Equatable {
        case text(String)
        case backspace
        case escape
    }

    /// The column "Ort" next to the name: on while the model shows a search, set with every change the model reports.
    var showsLocation = false {
        didSet { if showsLocation != oldValue { applyLocationColumn() } }
    }
    /// What a drop on `target` would do now, while the mouse moves; the owner asks its `DropCoordinator`.
    var onDropUpdate: ((NSDraggingInfo, URL) -> NSDragOperation)?
    /// The mouse is where nothing is taken.
    var onDropWithdraw: ((NSDraggingInfo) -> Void)?
    /// The drop on `target`; returns whether it was taken.
    var onDrop: ((NSDraggingInfo, URL) -> Bool)?
    /// The address a dragged row is written with, or nil when it cannot be dragged now (its rename is not answered).
    var dragURL: ((FileItem, URL) -> URL?)?
    /// At the start of a drag of these items of `folder`: what puts them into the Trash if the drag ends on the
    /// Trash in the Dock. The list holds it until the drag ends, with everything it needs.
    var trashAfterDrag: (([FileItem], URL) -> (() -> Void)?)?

    var freeBytes: Int64? {
        get { statusBar.freeBytes }
        set { statusBar.freeBytes = newValue }
    }

    var selectedItems: [FileItem] {
        table.selectedRowIndexes.compactMap { $0 < items.count ? items[$0] : nil }
    }

    /// Vertical scroll position in points, 0 at the top.
    var scrollY: Double {
        get { Double(clipView.bounds.origin.y + clipView.contentInsets.top) }
        set { scroll(toContentY: CGFloat(newValue)) }
    }

    /// Text in the middle of the list, if any.
    var messageText: String? {
        switch model.state {
        case .loading: return Strings.loading
        case let .failed(error): return Self.text(for: error)
        case .loaded:
            if let search = model.searchState {
                // Not "empty folder": a search that is still going has nothing to say here, the status bar does.
                return items.isEmpty && search.phase == .finished && search.showsHitsOfText ? Strings.noHits : nil
            }
            return items.isEmpty ? (model.totalCount == 0 ? Strings.emptyFolder : Strings.noMatch) : nil
        }
    }

    let model: FolderModel
    private let scrollView = NSScrollView()
    private let messageLabel = PassThroughLabel(labelWithString: "")
    let icons: IconProvider
    /// The keys of the rows that are cut, pale like hidden ones. The owner computes the set once per change of
    /// folder or clipboard; a row only looks its key up.
    var cutKeys: Set<String> = [] {
        didSet { if cutKeys != oldValue { refreshVisibleRows() } }
    }

    /// The rows the table shows: what the model reported last.
    private(set) var items: [FileItem]
    /// The order `items` were shown in last; see `modelChanged`.
    private var shownSort: FinderchenKit.SortOrder
    /// Set while the table is changed from the model so that it is not read back.
    private var syncing = false
    /// True from a typed filter character until the next arrow, click or Esc.
    private var typing = false
    /// The filter the visible name cells were made with (for the highlight).
    private var renderedFilter = ""
    /// What the first click of a double click hit, by keys, because rows can move between the
    /// clicks.
    private var clickStart: ClickStart?
    /// When that click was, in the time of its event.
    private var clickStartTime: TimeInterval = 0
    /// `clickStart` once the second click followed in the list; what the double click opens, once.
    private var doubleClickStart: ClickStart?

    struct ClickStart: Equatable {
        var folder: String
        var clickedKey: String?
        var selection: Set<String>
    }
    /// True while the list itself changes the filter (typing), so the position is not restored.
    private var changingFilter = false

    private var clipObserver: NSObjectProtocol?
    private var scrollObserver: NSObjectProtocol?

    deinit {
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
    }

    private var clipView: NSClipView { scrollView.contentView }

    /// `icons` can be shared by all windows so that every icon is made once.
    init(model: FolderModel, icons: IconProvider? = nil) {
        self.model = model
        self.icons = icons ?? IconProvider()
        items = model.rows
        shownSort = model.sort
        super.init(nibName: nil, bundle: nil)
        model.onChange = { [weak self] change in self?.modelChanged(change) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - View

    override func loadView() {
        let container = ListContainer()
        container.onLayout = { [unowned self] in layoutContent($0) }
        container.onAppearanceChange = { [unowned self] in refreshVisibleNames() }
        container.addSubview(scrollView)
        container.addSubview(statusBar)
        container.addSubview(messageLabel)
        view = container
        items = model.rows
        shownSort = model.sort
        setUpTable()
        applyLocationColumn()
        setUpChrome()
        table.reloadData()
        applyModelSelection()
        refreshChrome()
    }

    private func makeColumn(
        _ key: FinderchenKit.SortOrder.Key, _ title: String, width: CGFloat, minWidth: CGFloat, right: Bool = false
    ) -> NSTableColumn {
        let column = NSTableColumn(identifier: Self.identifier(of: key))
        column.title = title
        column.width = width
        column.minWidth = minWidth
        column.resizingMask = key == .name ? [.autoresizingMask, .userResizingMask] : .userResizingMask
        let header = InsetHeaderCell(textCell: title)
        header.font = column.headerCell.font
        header.alignment = right ? .right : .left
        header.rightInset = right ? ListMetrics.columnGap : 0
        header.leftInset = key == .kind ? ListMetrics.columnGap : 0
        column.headerCell = header
        return column
    }

    /// "Ort" sits right of the name while a search is shown, and is not there otherwise.
    private func applyLocationColumn() {
        guard isViewLoaded else { return }
        let existing = table.tableColumn(withIdentifier: Self.identifier(of: .location))
        if showsLocation, existing == nil {
            table.addTableColumn(makeColumn(.location, Strings.columnLocation, width: 160, minWidth: ColumnFit.minimums[.location]!))
            table.moveColumn(table.numberOfColumns - 1, toColumn: 1)
        } else if !showsLocation, let existing {
            table.removeTableColumn(existing)
        }
    }

    private func setUpTable() {
        table.addTableColumn(makeColumn(.name, Strings.columnName, width: 360, minWidth: ColumnFit.minimums[.name]!))
        table.addTableColumn(makeColumn(.modified, Strings.columnModified, width: 140, minWidth: ColumnFit.minimums[.modified]!))
        table.addTableColumn(makeColumn(.size, Strings.columnSize, width: 90, minWidth: ColumnFit.minimums[.size]!, right: true))
        table.addTableColumn(makeColumn(.kind, Strings.columnKind, width: 130, minWidth: ColumnFit.minimums[.kind]!))
        table.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: ListMetrics.headerHeight))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = ListMetrics.rowHeight
        table.intercellSpacing = .zero
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsTypeSelect = false
        table.focusRingType = .none
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.setDraggingSourceOperationMask(Self.externalDragMask, forLocal: false)
        table.setDraggingSourceOperationMask(Self.localDragMask, forLocal: true)
        table.registerForDraggedTypes(DropCoordinator.draggedTypes)
        table.setAccessibilityLabel(Strings.accessibilityList)
        table.onText = { [unowned self] in typed($0) }
        table.onKey = { [unowned self] key, _ in handle(key) }
        table.onNavigation = { [unowned self] in typing = false }
        table.menuProvider = { [unowned self] row in
            typing = false
            // The click that closes the menu never reaches the list: the next one must not continue an older click.
            clickStart = nil
            doubleClickStart = nil
            return contextMenu(forRow: row)
        }
        table.onMouseDown = { [unowned self] event in
            typing = false
            mousePressed(event)
        }

        scrollView.documentView = table
        // A scroller appearing or going changes the room the columns have.
        clipView.postsFrameChangedNotifications = true
        clipObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: clipView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.fitColumns(to: self.clipView.bounds.width)
            }
        }
        clipView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onVisibleRowsChange?() }
        }
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    private func setUpChrome() {
        messageLabel.font = ListMetrics.font
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.alignment = .center
        messageLabel.isHidden = true
        statusBar.onClearFilter = { [unowned self] in
            typing = false
            userSetsFilter("")
            view.window?.makeFirstResponder(table)
        }
        refreshSortIndicator()
    }

    private func layoutContent(_ bounds: NSRect) {
        let barHeight = StatusBar.height
        statusBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        scrollView.frame = NSRect(x: 0, y: barHeight, width: bounds.width, height: max(bounds.height - barHeight, 0))
        fitColumns(to: scrollView.contentSize.width)
        let labelHeight: CGFloat = 20
        let top = ListMetrics.headerHeight + 60
        messageLabel.frame = NSRect(
            x: 20, y: max(bounds.height - top - labelHeight, barHeight), width: max(bounds.width - 40, 0), height: labelHeight)
    }

    /// A narrow window never cuts off sizes and dates: when the columns do not fit at their
    /// minimum, "Art" goes first, then "Größe"; they return when there is room. What is left
    /// shrinks from the right, the name last.
    /// Measured once: the table's inset style puts room at both ends and between the columns.
    private var columnSpacing: CGFloat = 6
    private var tableSide: CGFloat = 10
    private var shownColumnCount: Int { table.tableColumns.filter { !$0.isHidden }.count }

    private func tableInsets() -> NSEdgeInsets {
        let columns = table.tableColumns
        let shown = columns.indices.filter { !columns[$0].isHidden }
        if let first = shown.first, let last = shown.last, shown.count > 1 {
            let span = table.rect(ofColumn: last).maxX - table.rect(ofColumn: first).minX
            let widths = shown.reduce(0) { $0 + columns[$1].width }
            if span > 0 { columnSpacing = max((span - widths) / CGFloat(shown.count - 1), 0) }
            tableSide = max(table.rect(ofColumn: first).minX, 0)
        }
        let scroll = scrollView.contentInsets
        return NSEdgeInsets(top: 0, left: scroll.left + tableSide, bottom: 0, right: scroll.right + tableSide)
    }

    private func fitColumns(to width: CGFloat) {
        guard width > 0 else { return }
        let available = ColumnFit.available(
            contentWidth: width, insets: tableInsets(), spacing: columnSpacing * CGFloat(max(shownColumnCount - 1, 0)))
        let hidden = ColumnFit.hidden(
            available: available, minimums: ColumnFit.minimums, sortedBy: model.sort.key, withLocation: showsLocation)
        for column in table.tableColumns {
            let key = Self.key(of: column)
            if column.isHidden != hidden.contains(key) { column.isHidden = hidden.contains(key) }
        }
        let shown = table.tableColumns.filter { !$0.isHidden }
        guard let name = shown.first(where: { Self.key(of: $0) == .name }) else { return }
        let others = shown.filter { $0 !== name }
        var overflow = others.reduce(0) { $0 + $1.width } + name.minWidth - available
        for column in others.reversed() where overflow > 0 {
            let cut = min(max(column.width - column.minWidth, 0), overflow)
            column.width -= cut
            overflow -= cut
        }
        // The name takes what is left, so the table is exactly as wide as the list.
        name.width = max(available - others.reduce(0) { $0 + $1.width }, name.minWidth)
    }

    // MARK: - Model

    func modelChanged(_ change: FolderModel.Change) {
        guard isViewLoaded else { return }
        showsLocation = model.searchState != nil
        switch change {
        case .replaced:
            typing = false
            items = model.rows
            shownSort = model.sort
            reloadTable()
            scroll(toContentY: 0)
            applyModelSelection()
        case .updated:
            // Rows that come or go (hits of a search, changes on disk) do not move what is in sight. The list goes to
            // the selection when the user filtered or sorted, and when the model selected something new (an item that
            // was placed, renamed or brought back). Otherwise a chosen row in sight, with or without a rename field,
            // stays in sight.
            let inSight = selectedInSight()
            var scrolls = changingFilter || !model.selection.isSubset(of: Set(selectedItems.map(\.key)))
            if items != model.rows {
                // Typing a filter shows a different list; there is no position to keep.
                let anchor = changingFilter ? nil : captureAnchor()
                let old = items
                items = model.rows
                if changingFilter { refillTable() } else { reloadTable() }
                if let anchor { restore(anchor, from: old) } else if changingFilter { scroll(toContentY: 0) }
                if !changingFilter, shownSort != model.sort {
                    shownSort = model.sort
                    if !model.selection.isEmpty, Self.isReordered(old, items) { scrolls = true }
                }
            }
            applyModelSelection(scrolling: scrolls)
            if !scrolls { keepInSight(inSight) }
        case .state:
            // Return and Space must never act on rows the model considers unselected.
            applyModelSelection()
        }
        refreshSortIndicator()
        refreshFilterDisplay()
        onModelChange?(change)
    }

    private func reloadTable() {
        syncing = true
        table.reloadData()
        syncing = false
        renderedFilter = model.filter
    }

    /// Shows `items` in the row views that are already there. Every typed character changes the
    /// rows; `reloadData` would throw all row views away and make them again.
    private func refillTable() {
        syncing = true
        table.noteNumberOfRowsChanged()
        table.enumerateAvailableRowViews { [self] rowView, row in
            guard row < items.count else { return }
            (rowView as? FileRowView)?.item = items[row]
            for (index, column) in table.tableColumns.enumerated() {
                if let cell = table.view(atColumn: index, row: row, makeIfNecessary: false) { fill(cell, column: column, row: row) }
            }
        }
        syncing = false
        renderedFilter = model.filter
    }

    /// Clears the filter for something the list is to show; not an act of the user.
    func clearFilter() {
        typing = false
        setFilter("")
    }

    private func userSetsFilter(_ filter: String) {
        setFilter(filter)
        onUserFilter?()
    }

    /// Typing does not always report a change (when the rows stay the same), so the list looks
    /// after the highlight and the status bar itself.
    private func setFilter(_ filter: String) {
        changingFilter = true
        model.filter = filter
        changingFilter = false
        refreshFilterDisplay()
    }

    private func refreshFilterDisplay() {
        if renderedFilter != model.filter {
            renderedFilter = model.filter
            refreshVisibleNames()
        }
        refreshChrome()
    }

    /// Makes the visible name cells again (highlight, or icons of another appearance).
    func refreshVisibleNames() {
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return }
        syncing = true
        table.reloadData(
            forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)),
            columnIndexes: [0])
        syncing = false
    }

    /// Fills the visible rows again, every column: a look that depends on more than the item changed.
    private func refreshVisibleRows() {
        guard isViewLoaded else { return }
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return }
        syncing = true
        table.reloadData(
            forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)),
            columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        syncing = false
    }

    /// Selects the rows of these keys (those that are shown) and scrolls to the first of them.
    func showSelection(_ keys: Set<String>) {
        model.selection = keys.intersection(items.map(\.key))
        applyModelSelection()
        refreshChrome()
    }

    /// Whether the rows both lists have stand in another order. A sort that changes nothing is not seen when it is made
    /// (the model has nothing to report), only later, when rows come or go.
    private static func isReordered(_ old: [FileItem], _ new: [FileItem]) -> Bool {
        let newKeys = new.map(\.key)
        let kept = Set(newKeys)
        let before = old.map(\.key).filter(kept.contains)
        let common = Set(before)
        return before != newKeys.filter(common.contains)
    }

    /// Shows `model.selection` in the table; with `scrolling`, goes to it when that changes the selected rows.
    private func applyModelSelection(scrolling: Bool = true) {
        let wanted = model.selection
        let shown = Set(selectedItems.map(\.key))
        if wanted == shown { return }
        var indexes = IndexSet()
        if !wanted.isEmpty {
            for (index, item) in items.enumerated() where wanted.contains(item.key) { indexes.insert(index) }
        }
        syncing = true
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        syncing = false
        if scrolling, let first = indexes.first { table.scrollRowToVisible(first) }
    }

    /// The chosen rows in sight, by key, each with the height that shows.
    private func selectedInSight() -> [String: CGFloat] {
        let visible = table.rows(in: table.visibleRect)
        var heights: [String: CGFloat] = [:]
        for row in visible.location..<(visible.location + visible.length) where row < items.count && table.isRowSelected(row) {
            let height = visibleHeight(ofRow: row)
            if height > 0 { heights[items[row].key] = height }
        }
        return heights
    }

    /// Scrolls to the first chosen row that was in sight, if less of it shows now. At the top of the list, and between
    /// the first visible row and a chosen one, new rows push it down. One that was cut off already stays as it is.
    private func keepInSight(_ before: [String: CGFloat]) {
        guard !before.isEmpty,
              let row = table.selectedRowIndexes.first(where: { $0 < items.count && before[items[$0].key] != nil }),
              let height = before[items[row].key], visibleHeight(ofRow: row) < height - 0.5
        else { return }
        table.scrollRowToVisible(row)
    }

    private func visibleHeight(ofRow row: Int) -> CGFloat {
        let rect = table.rect(ofRow: row)
        let bottom = clipView.bounds.maxY - clipView.contentInsets.bottom
        return max(min(rect.maxY, bottom) - max(rect.minY, CGFloat(scrollY)), 0)
    }

    func refreshSortIndicator() {
        let sort = model.sort
        for column in table.tableColumns {
            let image: NSImage? = Self.key(of: column) == sort.key
                ? NSImage(named: sort.ascending ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator")
                : nil
            table.setIndicatorImage(image, in: column)
        }
        // The sorted column must not be the one that is hidden.
        fitColumns(to: clipView.bounds.width)
    }

    private func refreshChrome() {
        let selected = table.numberOfSelectedRows
        statusBar.update(
            filter: model.filter, shown: items.count, total: model.totalCount, selected: selected,
            search: model.searchState.map { Strings.searchStatus($0, selected: selected) })
        let text = messageText
        // Stripes behind a message would cut through its text.
        if table.usesAlternatingRowBackgroundColors == items.isEmpty {
            table.usesAlternatingRowBackgroundColors = !items.isEmpty
        }
        messageLabel.stringValue = text ?? ""
        messageLabel.isHidden = text == nil
        messageLabel.setAccessibilityElement(text != nil)
    }

    private static func text(for error: ReadError) -> String {
        switch error {
        case .noPermission: Strings.noAccess
        case .notFound: Strings.notFound
        case .notAFolder: Strings.notAFolder
        case .other: Strings.cannotRead
        }
    }

    // MARK: - Scroll position

    private struct Anchor {
        let row: Int
        let key: String
        /// Distance of the top of the visible area below the top of the row.
        let offset: CGFloat
        let atTop: Bool
    }

    private func captureAnchor() -> Anchor? {
        let top = scrollY
        guard !items.isEmpty else { return nil }
        if top <= 0.5 { return Anchor(row: 0, key: items[0].key, offset: 0, atTop: true) }
        let row = table.row(at: NSPoint(x: 1, y: CGFloat(top)))
        guard row >= 0, row < items.count else { return nil }
        return Anchor(row: row, key: items[row].key, offset: CGFloat(top) - table.rect(ofRow: row).minY, atTop: false)
    }

    /// Keeps the first visible file where it was, or the next one that is still there.
    private func restore(_ anchor: Anchor, from old: [FileItem]) {
        if anchor.atTop { return }
        var target = items.firstIndex { $0.key == anchor.key }
        var offset = anchor.offset
        if target == nil {
            var positions: [String: Int] = [:]
            positions.reserveCapacity(items.count)
            for (index, item) in items.enumerated() { positions[item.key] = index }
            var next = anchor.row + 1
            while next < old.count {
                if let found = positions[old[next].key] { target = found; break }
                next += 1
            }
            offset = 0
        }
        guard let target else { return }
        scroll(toContentY: table.rect(ofRow: target).minY + offset)
    }

    private func scroll(toContentY y: CGFloat) {
        // After `reloadData` the table works out its new height only when something asks for its frame. Asked here,
        // before `constrainBoundsRect`: with the old height the clip view would allow a place past the end, and
        // `scroll(to:)`, laying the table out in the middle, would apply the shift twice (a short folder after a
        // scrolled long one would look empty).
        _ = table.frame
        var origin = NSPoint(x: clipView.bounds.origin.x, y: y - clipView.contentInsets.top)
        origin = clipView.constrainBoundsRect(NSRect(origin: origin, size: clipView.bounds.size)).origin
        clipView.scroll(to: origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    // MARK: - Keys

    private func typed(_ text: String) {
        if onSearchKey?(.text(text)) == true { return }
        typing = true
        userSetsFilter(model.filter + text)
    }

    /// Returns true when the key is dealt with.
    private func handle(_ key: FileTableView.Key) -> Bool {
        switch key {
        case .backspace:
            if onSearchKey?(.backspace) == true { return true }
            if !model.filter.isEmpty { userSetsFilter(String(model.filter.dropLast())) }
            if model.filter.isEmpty { typing = false }
            return true
        case .escape:
            typing = false
            if onSearchKey?(.escape) == true { return true }
            if !model.filter.isEmpty { userSetsFilter("") }
            return true
        case .space:
            if typing && !model.filter.isEmpty { return false }
            typing = false
            let selection = selectedItems
            if !selection.isEmpty { onPreview?(selection) }
            return true
        case .enter:
            typing = false
            openSelection(newWindow: false)
            return true
        case .home:
            typing = false
            select(row: 0)
            return true
        case .end:
            typing = false
            select(row: items.count - 1)
            return true
        case .other:
            return false
        }
    }

    private func select(row: Int) {
        guard row >= 0, row < items.count else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    // MARK: - Opening

    private func openSelection(newWindow: Bool) {
        let selection = selectedItems
        if !selection.isEmpty { onOpen?(selection, newWindow) }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let command = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
        // The headers send this action too, with no row.
        guard table.clickedRow >= 0 else { return }
        openDoubleClicked(newWindow: command)
    }

    /// The selection a double click belongs to is the one from before its first click. A second click whose first
    /// one went elsewhere (a menu, the status bar, another view) belongs to no click of the list and opens nothing.
    private func mousePressed(_ event: NSEvent) {
        doubleClickStart = nil
        if event.clickCount <= 1 {
            clickStart = captureClick(row: table.row(at: table.convert(event.locationInWindow, from: nil)))
            clickStartTime = event.timestamp
        } else {
            // Twice the interval: the system counted this as a double click, its measure need not be ours exactly.
            if event.clickCount == 2, event.timestamp - clickStartTime <= 2 * NSEvent.doubleClickInterval {
                doubleClickStart = clickStart
            }
            clickStart = nil
        }
    }

    /// Opens what the double click hit, once.
    func openDoubleClicked(newWindow: Bool) {
        guard let start = doubleClickStart else { return }
        doubleClickStart = nil
        openClicked(start, newWindow: newWindow)
    }

    func captureClick(row: Int) -> ClickStart {
        ClickStart(
            folder: model.folder.standardizedFileURL.path,
            clickedKey: row >= 0 && row < items.count ? items[row].key : nil,
            selection: Set(selectedItems.map(\.key)))
    }

    /// Keys of the rows a double click opens: the selection from before the first click if it contained the
    /// clicked file, otherwise only the clicked file.
    static func doubleClickTargets(clickedKey: String?, selectionBeforeClick: Set<String>) -> Set<String> {
        guard let clickedKey else { return [] }
        return selectionBeforeClick.contains(clickedKey) ? selectionBeforeClick : [clickedKey]
    }

    /// Opens what the first click hit. Nothing opens when another folder is shown by now or the
    /// clicked file is gone.
    func openClicked(_ start: ClickStart, newWindow: Bool) {
        guard start.folder == model.folder.standardizedFileURL.path,
            let clicked = start.clickedKey, items.contains(where: { $0.key == clicked })
        else { return }
        let keys = Self.doubleClickTargets(clickedKey: clicked, selectionBeforeClick: start.selection)
        let targets = items.filter { keys.contains($0.key) }
        if !targets.isEmpty { onOpen?(targets, newWindow) }
    }

    func openClicked(row: Int, newWindow: Bool) {
        openClicked(captureClick(row: row), newWindow: newWindow)
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: FileRowView.identifier, owner: nil) as? FileRowView ?? {
            let created = FileRowView()
            created.identifier = FileRowView.identifier
            return created
        }()
        view.place = { [weak self] item in
            guard let self, self.showsLocation else { return nil }
            return self.locationText(of: item)
        }
        view.item = row < items.count ? items[row] : nil
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, row < items.count else { return nil }
        let cell: NSView = if Self.key(of: tableColumn) == .name {
            tableView.makeView(withIdentifier: NameCellView.identifier, owner: nil) ?? NameCellView(frame: .zero)
        } else {
            tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) ?? TextCellView(frame: .zero)
        }
        fill(cell, column: tableColumn, row: row)
        return cell
    }

    /// Puts the item of `row` into a cell, new or already on screen.
    private func fill(_ cell: NSView, column: NSTableColumn, row: Int) {
        let item = items[row]
        let cut = !cutKeys.isEmpty && cutKeys.contains(item.key)
        if let cell = cell as? NameCellView {
            let folder = model.folder
            let appearance = table.effectiveAppearance
            cell.configure(item: item, filter: model.filter, cut: cut) { update in
                icons.icon(for: item, in: folder, appearance: appearance, requester: ObjectIdentifier(self), update: update)
            }
            return
        }
        guard let cell = cell as? TextCellView else { return }
        switch Self.key(of: column) {
        case .modified:
            cell.configure(Formatters.date(item.modified, now: Date()), column: .modified, identifier: column.identifier, hidden: item.isHidden || cut)
        case .size:
            cell.configure(Formatters.size(item.size), column: .size, identifier: column.identifier, hidden: item.isHidden || cut)
        case .location:
            cell.configure(locationText(of: item), column: .location, identifier: column.identifier, hidden: item.isHidden || cut)
        default:
            cell.configure(FileKinds.name(for: item), column: .kind, identifier: column.identifier, hidden: item.isHidden || cut)
        }
    }

    /// The name the window shows the start folder by (its title and path bar); the "Ort" of a hit directly in it.
    /// Until the window knows it, the folder's name on disk.
    var startFolderName: String? {
        didSet {
            guard startFolderName != oldValue, showsLocation else { return }
            let column = table.column(withIdentifier: Self.identifier(of: .location))
            if column >= 0 { table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<table.numberOfRows), columnIndexes: [column]) }
        }
    }

    /// "a › b" for a hit in "a/b" below the start folder, the name of the start folder for a hit directly in it.
    func locationText(of item: FileItem) -> String {
        let start = model.folder.standardizedFileURL
        let name = startFolderName ?? FileNames.shown(start.path == "/" ? "/" : start.lastPathComponent)
        return Strings.hitLocation(item.location.split(separator: "/").map(String.init), startFolder: name)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        defer { onSelectionChange?() }
        guard !syncing else { return }
        model.selection = Set(selectedItems.map(\.key))
        refreshChrome()
        onUserSelection?()
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        onSort?(Self.key(of: tableColumn))
    }

    // MARK: - Dragging out

    /// One drag out: its session and what puts its items into the Trash, bound at its start.
    private struct DragOut {
        /// Weak: a session that is gone never matches a new one at the same address.
        weak var session: AnyObject?
        let trash: (() -> Void)?
    }

    /// The drags out that have begun and not ended, oldest first, in all windows. A late end finds its own drag by
    /// its session, never another one. A binding holds its window, so it is kept here and not in the list: a drag
    /// whose end AppKit never reports is let go of when a drag that began after it has ended.
    private static var draggedOut: [DragOut] = []

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard row < items.count else { return nil }
        return address(of: items[row], in: model.folder) as NSURL?
    }

    private func address(of item: FileItem, in folder: URL) -> URL? {
        guard let dragURL else { return item.url(in: folder) }
        return dragURL(item, folder)
    }

    func tableView(
        _ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
        forRowIndexes rowIndexes: IndexSet
    ) {
        beginDragOut(rows: rowIndexes, session: session)
    }

    func tableView(
        _ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        endDragOut(session: session, operation: operation)
    }

    /// The rows that were written for the drag of `session`, as they are at its start.
    func beginDragOut(rows: IndexSet, session: AnyObject) {
        let folder = model.folder
        let dragged = rows.compactMap { $0 < items.count ? items[$0] : nil }.filter { address(of: $0, in: folder) != nil }
        let trash = dragged.isEmpty ? nil : trashAfterDrag?(dragged, folder)
        Self.draggedOut.removeAll { $0.session == nil || $0.session === session }
        Self.draggedOut.append(DragOut(session: session, trash: trash))
    }

    /// The drag of `session` ended. On the Trash in the Dock exactly its items go to the Trash, once. Anything else
    /// ended elsewhere or did its work there; the watcher shows what changed. Drags that began before it and have not
    /// ended are let go of: an end of theirs that comes after this one does nothing, also on the Trash in the Dock
    /// (their items stay where they are; never are this drag's items trashed by it).
    func endDragOut(session: AnyObject, operation: NSDragOperation) {
        guard let index = Self.draggedOut.firstIndex(where: { $0.session === session }) else { return }
        let drag = Self.draggedOut[index]
        Self.draggedOut.removeSubrange(...index)
        if operation.contains(.delete) { drag.trash?() }
    }

    // MARK: - Dropping

    /// The folders a drop in the list can go into now: the folder shown and the folder rows in sight, for the facts
    /// a drag asks ahead. Nothing while the list cannot take a drop.
    var dropTargets: [URL] { takesDrops ? (shownDropTarget.map { [$0] } ?? []) + rowDropTargets : [] }

    /// The list is settled on its folder (loaded, none opening): its folder rows take drops.
    private var takesDrops: Bool {
        model.state == .loaded && model.requestedFolder.isSamePlace(as: model.folder)
    }

    /// The folder shown, when it takes drops now: not while searching, when the free area is no folder.
    var shownDropTarget: URL? {
        guard takesDrops, model.searchState == nil else { return nil }
        return model.folder
    }

    /// The folder rows in sight, from the row a drag last hovered outwards (from the top when it hovered none in
    /// sight), so that what the pointer reaches next is asked first.
    var rowDropTargets: [URL] {
        guard takesDrops else { return [] }
        let visible = table.rows(in: table.visibleRect)
        let rows = visible.location..<min(visible.location + visible.length, items.count)
        guard !rows.isEmpty else { return [] }
        let center = min(max(lastDropRow ?? rows.lowerBound, rows.lowerBound), rows.upperBound - 1)
        let ordered = rows.sorted { abs($0 - center) == abs($1 - center) ? $0 > $1 : abs($0 - center) < abs($1 - center) }
        return ordered.compactMap { row in
            let item = items[row]
            return item.kind == .folder && !item.isSymlink ? item.url(in: model.folder) : nil
        }
    }

    /// The row a drag hovered last, for the order of `rowDropTargets`.
    private(set) var lastDropRow: Int?

    /// The rows in sight changed by scrolling; a drag going on asks ahead for the folders that came in.
    var onVisibleRowsChange: (() -> Void)?

    /// Where a drop at `row` goes: a folder row is the folder itself; a file, a package, the gap between rows and
    /// the free area are the folder on screen (-1, the whole list). Nothing while the list shows an error or
    /// another folder is opening.
    private func dropTarget(row: Int, operation: NSTableView.DropOperation) -> (row: Int, url: URL)? {
        guard takesDrops else { return nil }
        if operation == .on, row >= 0, row < items.count, items[row].kind == .folder, !items[row].isSymlink {
            return (row, items[row].url(in: model.folder))
        }
        // A list of hits is not a folder: the free area takes nothing.
        return model.searchState == nil ? (-1, model.folder) : nil
    }

    func tableView(
        _ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        lastDropRow = row >= 0 ? row : nil
        guard let target = dropTarget(row: row, operation: dropOperation) else {
            onDropWithdraw?(info)
            return []
        }
        tableView.setDropRow(target.row, dropOperation: .on)
        return onDropUpdate?(info, target.url) ?? []
    }

    func tableView(
        _ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard let target = dropTarget(row: row, operation: dropOperation) else { return false }
        return onDrop?(info, target.url) ?? false
    }

    // MARK: - Columns

    private static func identifier(of key: FinderchenKit.SortOrder.Key) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier(key.rawValue)
    }

    private static func key(of column: NSTableColumn) -> FinderchenKit.SortOrder.Key {
        FinderchenKit.SortOrder.Key(rawValue: column.identifier.rawValue) ?? .name
    }
}

private final class ListContainer: NSView {
    var onLayout: ((NSRect) -> Void)?
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func layout() {
        super.layout()
        onLayout?(bounds)
    }
}

/// A label that lets clicks through to the list below.
private final class PassThroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
