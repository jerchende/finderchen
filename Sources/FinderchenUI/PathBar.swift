import AppKit
import FinderchenKit

/// Translated folder names for the path bar and window titles. Reading a name touches the file
/// system, so it happens in the background; the main thread only ever sees the cache. Every call
/// looks the names up again (a folder may have been renamed). A path that is being looked up is
/// not looked up twice (callers share the answer), and every name is shown as soon as it is known,
/// so one hung segment does not hold back the others.
@MainActor
final class DisplayNames {
    typealias Fetch = @Sendable (URL) -> String

    private final class Call {
        var last: [String]
        init(last: [String]) { self.last = last }
    }

    private var cache: [String: String] = [:]
    private var cancels: [AnyHashable: [() -> Void]] = [:]
    private let lookups = Lookups<String>()
    private let fetch: Fetch

    init(fetch: @escaping Fetch = { FolderNames.displayName(of: $0) }) {
        self.fetch = fetch
    }

    private nonisolated static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    /// Returns the names known now (the plain last component for the others). Each name found
    /// later calls `resolved` with all names, as far as they changed. A new call with the same
    /// `slot` drops the callers of the earlier one, `cancel(slot:)` drops them all.
    func names(for urls: [URL], slot: AnyHashable? = nil, resolved: @escaping @MainActor ([String]) -> Void) -> [String] {
        let known = urls.map { cache[Self.key($0)] ?? Self.fallback($0) }
        if let slot { cancel(slot: slot) }
        let call = Call(last: known)
        var unique: [String: URL] = [:]
        for url in urls { unique[Self.key(url)] = url }
        let fetch = fetch
        var mine: [() -> Void] = []
        for (key, url) in unique {
            let cancel = lookups.request(key, work: { fetch(url) }) { [weak self] outcome in
                guard case let .value(name) = outcome else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.cache[key] = name
                        let now = urls.map { self.cache[Self.key($0)] ?? Self.fallback($0) }
                        if now != call.last {
                            call.last = now
                            resolved(now)
                        }
                    }
                }
            }
            mine.append(cancel)
        }
        if let slot { cancels[slot] = mine }
        return known
    }

    func cancel(slot: AnyHashable) {
        for cancel in cancels.removeValue(forKey: slot) ?? [] { cancel() }
    }

    private static func fallback(_ url: URL) -> String {
        url.standardizedFileURL.path == "/" ? "/" : url.lastPathComponent
    }
}

enum PathSegments {
    /// The folders of a path from the top: "/" for the startup volume, `/Volumes/X` for another one.
    static func folders(for folder: URL) -> [URL] {
        let parts = folder.standardizedFileURL.pathComponents.filter { $0 != "/" }
        var start = 0
        var base = URL(fileURLWithPath: "/", isDirectory: true)
        if parts.count >= 2, parts[0] == "Volumes" {
            base = base.appendingPathComponent("Volumes", isDirectory: true).appendingPathComponent(parts[1], isDirectory: true)
            start = 2
        }
        var result = [base]
        var current = base
        for part in parts[start...] {
            current = current.appendingPathComponent(part, isDirectory: true)
            result.append(current)
        }
        return result
    }

    /// Which segments stay visible. `hidden` is the range collapsed into "…"; `widths` are the
    /// widths the visible segments get (long names are cut in the middle when even that is not enough).
    static func plan(
        widths: [CGFloat], available: CGFloat, separator: CGFloat, ellipsis: CGFloat, maxWidth: CGFloat = 240, minWidth: CGFloat = 40
    ) -> (hidden: Range<Int>, widths: [CGFloat]) {
        let capped = widths.map { min($0, maxWidth) }
        let count = capped.count
        guard count > 0 else { return (0..<0, []) }
        func needed(hidden: Range<Int>) -> CGFloat {
            var total: CGFloat = 0
            var parts = 0
            for (index, width) in capped.enumerated() where !hidden.contains(index) {
                total += width
                parts += 1
            }
            if !hidden.isEmpty {
                total += ellipsis
                parts += 1
            }
            return total + separator * CGFloat(max(parts - 1, 0))
        }
        let maxHidden = max(count - 2, 0)
        for hiddenCount in 0...maxHidden {
            let hidden = hiddenCount == 0 ? 0..<0 : 1..<(1 + hiddenCount)
            if needed(hidden: hidden) <= available { return (hidden, capped) }
        }
        // Even first and last alone are too wide: share the space, and what a short name does not
        // need goes to the long one.
        let hidden = maxHidden > 0 ? 1..<(count - 1) : 0..<0
        var shrunk = capped
        let shown = Set([0, count - 1]).sorted { capped[$0] < capped[$1] }
        var space = available - (needed(hidden: hidden) - shown.reduce(0) { $0 + capped[$1] })
        for (position, index) in shown.enumerated() {
            let share = space / CGFloat(shown.count - position)
            shrunk[index] = min(capped[index], max(share, minWidth))
            space -= shrunk[index]
        }
        return (hidden, shrunk)
    }
}

/// Back and forward buttons plus the path, in the title bar area. A click on a segment opens it;
/// a click on the free area behind it (or ⌘L) turns the path into a text field.
final class PathBar: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 40
    private static let font = NSFont.systemFont(ofSize: 13)
    private static let lastFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let segmentPadding: CGFloat = 14
    private static let separatorWidth: CGFloat = 12
    private static let ellipsisWidth: CGFloat = 28
    /// Kept free behind a path that fills the bar, so that there is always something to click.
    static let minimumFreeWidth: CGFloat = 28
    private static let buttonSize = NSSize(width: 28, height: 26)

    /// A segment was clicked (the last one never reports).
    var onSelect: ((URL) -> Void)?
    /// "Pfad kopieren" from the context menu of a segment (or the free area: the shown folder).
    var onCopyPath: ((URL) -> Void)?
    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    /// Enter in the text field.
    var onSubmit: ((String) -> Void)?
    /// The text field was closed by Esc or by losing the focus.
    var onEndEditing: (() -> Void)?
    /// The ⌕ at the right end was pressed.
    var onSearchButton: (() -> Void)?
    /// What a drop on the folder of a segment would do now; the owner asks its `DropCoordinator`.
    var onDropUpdate: ((NSDraggingInfo, URL) -> NSDragOperation)?
    /// The mouse is over no segment.
    var onDropWithdraw: ((NSDraggingInfo) -> Void)?
    /// The drop on the folder of a segment; returns whether it was taken.
    var onDrop: ((NSDraggingInfo, URL) -> Bool)?

    /// Space the window buttons take on the left, set by the owner.
    var leadingInset: CGFloat = 12 {
        didSet { if leadingInset != oldValue { needsLayout = true } }
    }

    var canGoBack = false {
        didSet { backButton.isEnabled = canGoBack }
    }
    var canGoForward = false {
        didSet { forwardButton.isEnabled = canGoForward }
    }

    private let backButton = NSButton()
    private let forwardButton = NSButton()
    /// The ⌕ at the right end; the search field takes its place while it is shown.
    private let searchButton = NSButton()
    let searchField = SearchField()
    private static let searchFieldWidth: CGFloat = 200
    private let field = NSTextField()
    private let errorLabel = NSTextField(labelWithString: "")
    private let pathArea = PathArea()
    var pathAreaGesture: TitleBarGesture { pathArea.titleBar }
    /// The strip with the segments, for tests.
    var pathAreaForTests: PathArea { pathArea }
    private var segments: [(url: URL, name: String)] = []
    private var buttons: [SegmentButton] = []
    private let ellipsisButton = SegmentButton()
    private var separatorXs: [CGFloat] = []
    private var collapsed: Range<Int> = 0..<0
    private var isBeginningEditing = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityLabel(Strings.pathBar)
        setAccessibilityRole(.group)
        for (button, symbol, label, help) in [
            (backButton, "chevron.left", Strings.back, Strings.backHelp),
            (forwardButton, "chevron.right", Strings.forward, Strings.forwardHelp),
        ] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.bezelStyle = .toolbar
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel(label)
            button.toolTip = help
            button.target = self
            button.isEnabled = false
            addSubview(button)
        }
        backButton.action = #selector(backPressed)
        forwardButton.action = #selector(forwardPressed)

        searchButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: Strings.find)
        searchButton.bezelStyle = .toolbar
        searchButton.isBordered = false
        searchButton.imagePosition = .imageOnly
        searchButton.setAccessibilityLabel(Strings.find)
        searchButton.toolTip = Strings.searchHelp
        searchButton.target = self
        searchButton.action = #selector(searchPressed)
        addSubview(searchButton)
        searchField.isHidden = true
        addSubview(searchField)

        pathArea.onClickInFreeArea = { [unowned self] in beginEditing(text: currentPath) }
        pathArea.dropTarget = { [unowned self] point in segment(at: point) }
        pathArea.contextMenuAt = { [unowned self] point in contextMenu(at: point) }
        pathArea.onDropUpdate = { [unowned self] info, index in
            guard let index else {
                highlightDrop(on: nil)
                onDropWithdraw?(info)
                return []
            }
            let operation = onDropUpdate?(info, segments[index].url) ?? []
            // Lit only where something would happen.
            highlightDrop(on: operation.isEmpty ? nil : index)
            return operation
        }
        pathArea.onDrop = { [unowned self] info, index in
            highlightDrop(on: nil)
            guard let index else { return false }
            return onDrop?(info, segments[index].url) ?? false
        }
        addSubview(pathArea)

        ellipsisButton.title = Strings.collapsedSegments
        ellipsisButton.toolTip = Strings.collapsedSegmentsHelp
        ellipsisButton.setAccessibilityLabel(Strings.collapsedSegmentsHelp)
        ellipsisButton.target = self
        ellipsisButton.action = #selector(ellipsisPressed(_:))
        ellipsisButton.isHidden = true
        pathArea.addSubview(ellipsisButton)

        field.delegate = self
        field.font = Self.font
        field.placeholderString = nil
        field.setAccessibilityLabel(Strings.pathField)
        field.isHidden = true
        field.focusRingType = .default
        field.bezelStyle = .roundedBezel
        // One line that scrolls: a long path must not wrap, or ⌘⌫ would delete only its last visual line.
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        addSubview(field)

        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.isHidden = true
        addSubview(errorLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Path

    private var currentPath: String {
        segments.last.map(\.url.path) ?? "/"
    }

    /// `segments` run from the top down to the folder.
    func setSegments(_ new: [(url: URL, name: String)]) {
        segments = new
        rebuildButtons()
        needsLayout = true
    }

    private func rebuildButtons() {
        for button in buttons { button.removeFromSuperview() }
        buttons = segments.enumerated().map { index, segment in
            let button = SegmentButton()
            button.title = segment.name
            button.isLast = index == segments.count - 1
            button.font = button.isLast ? Self.lastFont : Self.font
            button.tag = index
            button.target = self
            button.action = #selector(segmentPressed(_:))
            button.setAccessibilityLabel(segment.name)
            pathArea.addSubview(button, positioned: .below, relativeTo: ellipsisButton)
            return button
        }
    }

    /// Titles of the segments that are shown now ("…" stands for the collapsed ones).
    var visibleTitles: [String] {
        var titles: [String] = []
        for (index, button) in buttons.enumerated() {
            if index == collapsed.lowerBound, !collapsed.isEmpty { titles.append(Strings.collapsedSegments) }
            if !button.isHidden { titles.append(button.title) }
        }
        return titles
    }

    /// Names of the segments inside "…".
    var collapsedTitles: [String] { collapsed.map { segments[$0].name } }

    func clickSegment(at index: Int) {
        guard buttons.indices.contains(index) else { return }
        segmentPressed(buttons[index])
    }

    @objc private func segmentPressed(_ sender: NSButton) {
        guard segments.indices.contains(sender.tag), sender.tag != segments.count - 1 else { return }
        onSelect?(segments[sender.tag].url)
    }

    func collapsedMenu() -> NSMenu {
        let menu = NSMenu()
        for index in collapsed.reversed() {
            let item = NSMenuItem(title: segments[index].name, action: #selector(menuItemChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            menu.addItem(item)
        }
        return menu
    }

    /// The menu for a right click at `point` (of the path strip): "Pfad kopieren" for the folder of the
    /// segment there, for the shown folder on the free area. None on "…" and in the gaps.
    func contextMenu(at point: NSPoint) -> NSMenu? {
        let url: URL
        if let index = segment(at: point) {
            url = segments[index].url
        } else if pathArea.freeArea.contains(point), let last = segments.last {
            url = last.url
        } else {
            return nil
        }
        let menu = NSMenu()
        let item = NSMenuItem(title: Strings.copyPath, action: #selector(copyPathChosen(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        menu.addItem(item)
        return menu
    }

    @objc private func copyPathChosen(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        onCopyPath?(url)
    }

    /// Centre of the visible segment `index` in the path strip, for tests.
    func segmentCenterForTests(at index: Int) -> NSPoint? {
        guard buttons.indices.contains(index), !buttons[index].isHidden else { return nil }
        return NSPoint(x: buttons[index].frame.midX, y: buttons[index].frame.midY)
    }

    /// Centre of "…" while segments are collapsed, for tests.
    var ellipsisCenterForTests: NSPoint? {
        ellipsisButton.isHidden ? nil : NSPoint(x: ellipsisButton.frame.midX, y: ellipsisButton.frame.midY)
    }

    /// A point of the free area behind the last segment, for tests.
    var freePointForTests: NSPoint? {
        let free = pathArea.freeArea
        return free.isEmpty ? nil : NSPoint(x: free.midX, y: free.midY)
    }

    @objc private func ellipsisPressed(_ sender: NSButton) {
        collapsedMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    @objc private func menuItemChosen(_ sender: NSMenuItem) {
        guard segments.indices.contains(sender.tag) else { return }
        onSelect?(segments[sender.tag].url)
    }

    /// The folders of the segments that take drops now (the visible ones), for the facts a drag asks ahead.
    var dropTargets: [URL] {
        buttons.indices.filter { !buttons[$0].isHidden && segments.indices.contains($0) }.map { segments[$0].url }
    }

    /// The segment under `point` of the path strip that takes drops: every visible one, the last one too; not
    /// "…" and not the gaps.
    private func segment(at point: NSPoint) -> Int? {
        for (index, button) in buttons.enumerated() where !button.isHidden && button.frame.contains(point) {
            return segments.indices.contains(index) ? index : nil
        }
        return nil
    }

    private func highlightDrop(on index: Int?) {
        for (position, button) in buttons.enumerated() { button.isDropTarget = position == index }
    }

    @objc private func searchPressed() { onSearchButton?() }

    // MARK: - Search field

    var isSearchShown: Bool { !searchField.isHidden }

    /// Shows the field in place of the ⌕; the window gives it the focus.
    func showSearch() {
        guard !isSearchShown else { return }
        searchField.isHidden = false
        searchButton.isHidden = true
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Hides the field and clears it without telling anyone; the window has taken the focus away before.
    func hideSearch() {
        searchField.reset()
        guard isSearchShown else { return }
        searchField.isHidden = true
        searchButton.isHidden = false
        needsLayout = true
    }

    @objc private func backPressed() { onBack?() }
    @objc private func forwardPressed() { onForward?() }

    // MARK: - Text field

    var isEditing: Bool { !field.isHidden }
    var text: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }
    var errorText: String? { errorLabel.isHidden ? nil : errorLabel.stringValue }

    func beginEditing(text: String) {
        field.stringValue = text
        clearError()
        field.isHidden = false
        pathArea.isHidden = true
        needsLayout = true
        layoutSubtreeIfNeeded()
        guard let window else { return }
        // Moving the focus into the field makes the system report the end of earlier editing.
        isBeginningEditing = true
        window.makeFirstResponder(field)
        field.selectText(nil)
        isBeginningEditing = false
    }

    /// Closes the field without telling the owner.
    func endEditing() {
        pathArea.titleBar.cancel()
        guard isEditing else { return }
        clearError()
        field.isHidden = true
        pathArea.isHidden = false
        needsLayout = true
    }

    func showError() {
        errorLabel.stringValue = Strings.pathNotFound
        errorLabel.isHidden = false
        field.setAccessibilityHelp(Strings.pathNotFound)
        errorLabel.setAccessibilityLabel(Strings.pathNotFound)
        needsLayout = true
        NSAccessibility.post(
            element: field, notification: .announcementRequested,
            userInfo: [.announcement: Strings.pathNotFound, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func clearError() {
        errorLabel.isHidden = true
        field.setAccessibilityHelp(nil)
    }

    func submit() {
        guard isEditing else { return }
        clearError()
        onSubmit?(field.stringValue)
    }

    func cancelEditing() {
        guard isEditing else { return }
        endEditing()
        onEndEditing?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            submit()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancelEditing()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if isBeginningEditing { return }
        // Enter keeps the field open (handled above); only a lost focus gets here.
        if (notification.userInfo?["NSTextMovement"] as? Int) == NSReturnTextMovement { return }
        cancelEditing()
    }

    func controlTextDidChange(_ notification: Notification) {
        if !errorLabel.isHidden { clearError(); needsLayout = true }
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        let size = Self.buttonSize
        let y = ((bounds.height - size.height) / 2).rounded()
        backButton.frame = NSRect(origin: NSPoint(x: leadingInset, y: y), size: size)
        forwardButton.frame = NSRect(origin: NSPoint(x: backButton.frame.maxX, y: y), size: size)
        let left = forwardButton.frame.maxX + 8
        // The ⌕ or the search field at the right end; the path gets what is left.
        let searchWidth = isSearchShown ? Self.searchFieldWidth : size.width
        let searchX = max(bounds.width - 12 - searchWidth, left)
        let areaWidth = max(searchX - 8 - left, 0)
        let areaHeight: CGFloat = 28
        let areaY = ((bounds.height - areaHeight) / 2).rounded()
        searchButton.frame = NSRect(x: searchX, y: y, width: searchWidth, height: size.height)
        searchField.frame = NSRect(x: searchX, y: ((bounds.height - 24) / 2).rounded(), width: searchWidth, height: 24)
        pathArea.frame = NSRect(x: left, y: areaY, width: areaWidth, height: areaHeight)
        if isEditing {
            layoutField(left: left, width: areaWidth, y: areaY, height: areaHeight)
        } else {
            layoutSegments(width: areaWidth, height: areaHeight)
        }
    }

    private func layoutField(left: CGFloat, width: CGFloat, y: CGFloat, height: CGFloat) {
        var errorWidth: CGFloat = 0
        if !errorLabel.isHidden {
            errorWidth = min(ceil(errorLabel.attributedStringValue.size().width) + 12, width / 2)
            errorLabel.frame = NSRect(
                x: left + width - errorWidth + 4, y: y + (height - 16) / 2, width: errorWidth - 4, height: 16)
        }
        field.frame = NSRect(x: left, y: y, width: max(width - errorWidth, 0), height: height)
    }

    private func layoutSegments(width: CGFloat, height: CGFloat) {
        guard !buttons.isEmpty else { return }
        let widths = buttons.map { button -> CGFloat in
            let font = button.isLast ? Self.lastFont : Self.font
            return ceil(NSAttributedString(string: button.title, attributes: [.font: font]).size().width) + Self.segmentPadding
        }
        let plan = PathSegments.plan(
            widths: widths, available: width - 4 - Self.minimumFreeWidth, separator: Self.separatorWidth, ellipsis: Self.ellipsisWidth)
        collapsed = plan.hidden
        var x: CGFloat = 4
        separatorXs = []
        var placedAny = false
        func advance(_ width: CGFloat) {
            if placedAny { separatorXs.append(x + Self.separatorWidth / 2); x += Self.separatorWidth }
            placedAny = true
        }
        let buttonHeight: CGFloat = 22
        let buttonY = ((height - buttonHeight) / 2).rounded()
        for (index, button) in buttons.enumerated() {
            if index == collapsed.lowerBound, !collapsed.isEmpty {
                advance(Self.ellipsisWidth)
                ellipsisButton.frame = NSRect(x: x, y: buttonY, width: Self.ellipsisWidth, height: buttonHeight)
                x += Self.ellipsisWidth
            }
            if collapsed.contains(index) {
                button.isHidden = true
                continue
            }
            button.isHidden = false
            advance(plan.widths[index])
            button.frame = NSRect(x: x, y: buttonY, width: plan.widths[index], height: buttonHeight)
            x += plan.widths[index]
        }
        ellipsisButton.isHidden = collapsed.isEmpty
        pathArea.separatorXs = separatorXs
        let end = buttons.last?.frame.maxX ?? 0
        pathArea.freeArea = NSRect(x: end, y: 0, width: max(width - end, 0), height: height)
        pathArea.needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        pathArea.needsDisplay = true
    }

    // MARK: - Window dragging

    /// The bar sits in the title bar: outside the path itself (next to the window buttons, at the
    /// edges) it only acts as a title bar.
    override var mouseDownCanMoveWindow: Bool { false }

    let titleBar = TitleBarGesture()

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        titleBar.mouseDown(event, in: window, singleClick: nil)
    }
}

/// What a mouse press on the free space of the title bar does: a drag moves the window, a double
/// click does what the system setting for title bars says, a single click runs `singleClick`
/// once the double click interval has passed without a second click.
@MainActor
final class TitleBarGesture {
    enum DoubleClick: Equatable { case zoom, minimize, none }

    /// `action` is the value of AppleActionOnDoubleClick, `legacyMinimize` that of AppleMiniaturizeOnDoubleClick.
    static func doubleClick(for action: String?, legacyMinimize: Bool = false) -> DoubleClick {
        switch action {
        case "Minimize": return .minimize
        case "None": return .none
        case "Maximize", "Fill": return .zoom
        default: return legacyMinimize ? .minimize : .zoom
        }
    }

    var onDoubleClick: (NSWindow) -> Void = { window in
        let defaults = UserDefaults.standard
        switch doubleClick(
            for: defaults.string(forKey: "AppleActionOnDoubleClick"),
            legacyMinimize: defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick"))
        {
        case .zoom: window.zoom(nil)
        case .minimize: window.miniaturize(nil)
        case .none: break
        }
    }

    private var pending: DispatchWorkItem?

    /// For tests: whether a single click still waits for the double click interval to pass.
    var hasPendingClickForTests: Bool { pending != nil }

    func cancel() {
        pending?.cancel()
        pending = nil
    }

    func mouseDown(_ event: NSEvent, in window: NSWindow, singleClick: (() -> Void)?) {
        cancel()
        if event.clickCount >= 2 {
            onDoubleClick(window)
            return
        }
        let start = event.locationInWindow
        while let next = window.nextEvent(
            matching: [.leftMouseUp, .leftMouseDragged], until: .distantFuture, inMode: .eventTracking, dequeue: true)
        {
            if next.type == .leftMouseUp {
                guard let singleClick else { return }
                let item = DispatchWorkItem { [weak self] in
                    self?.pending = nil
                    singleClick()
                }
                pending = item
                DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: item)
                return
            }
            if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) > 3 {
                window.performDrag(with: event)
                return
            }
        }
    }
}

/// The strip the segments sit in: draws the separators, and turns into a text field by a click on
/// the free space after the last segment. Only there it lights up and explains itself; over the
/// segments and the gaps between them it stays as it is.
final class PathArea: NSView {
    var onClickInFreeArea: (() -> Void)?
    /// The index of the segment under a point of this view that takes drops, if any.
    var dropTarget: ((NSPoint) -> Int?)?
    /// The context menu at a point of this view (nil: none).
    var contextMenuAt: ((NSPoint) -> NSMenu?)?
    /// What a drop at the segment (nil: none) would do; also called with nil when the drag leaves.
    var onDropUpdate: ((NSDraggingInfo, Int?) -> NSDragOperation)?
    var onDrop: ((NSDraggingInfo, Int?) -> Bool)?
    var separatorXs: [CGFloat] = []
    /// From the end of the last segment to the right edge.
    var freeArea: NSRect = .zero {
        didSet {
            guard freeArea != oldValue else { return }
            removeAllToolTips()
            if !freeArea.isEmpty { addToolTip(freeArea, owner: Self.help, userData: nil) }
            // The segments may have changed under a resting pointer.
            hoverAtPointer()
        }
    }
    private(set) var isHighlighted = false { didSet { if isHighlighted != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?
    /// Tooltips do not retain their owner.
    private static let help = Strings.editPathHelp as NSString

    override var mouseDownCanMoveWindow: Bool { false }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuAt?(convert(event.locationInWindow, from: nil))
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(DropCoordinator.draggedTypes)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Dropping on segments

    private func segment(of info: NSDraggingInfo) -> Int? {
        dropTarget?(convert(info.draggingLocation, from: nil))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        onDropUpdate?(sender, segment(of: sender)) ?? []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        guard let sender else { return }
        _ = onDropUpdate?(sender, nil)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDrop?(sender, segment(of: sender)) ?? false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    private func isFree(_ locationInWindow: NSPoint) -> Bool {
        freeArea.contains(convert(locationInWindow, from: nil))
    }

    private func hoverAtPointer() {
        guard let window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor else {
            isHighlighted = false
            return
        }
        isHighlighted = isFree(window.mouseLocationOutsideOfEventStream)
    }

    override func mouseEntered(with event: NSEvent) { isHighlighted = isFree(event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { isHighlighted = isFree(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { isHighlighted = false }

    /// While the text field is shown the pointer may go anywhere unnoticed.
    override func viewDidHide() {
        super.viewDidHide()
        isHighlighted = false
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hoverAtPointer()
    }

    let titleBar = TitleBarGesture()

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let edit: (() -> Void)? = isFree(event.locationInWindow) ? { [weak self] in self?.onClickInFreeArea?() } : nil
        titleBar.mouseDown(event, in: window, singleClick: edit)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let glyph = NSAttributedString(string: "›", attributes: attributes)
        let size = glyph.size()
        for x in separatorXs {
            glyph.draw(at: NSPoint(x: x - size.width / 2, y: (bounds.height - size.height) / 2))
        }
    }
}

/// One path segment: plain text, a light background under the pointer.
private final class SegmentButton: NSButton {
    var isLast = false
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    /// A drag hovers here and would be dropped into this folder.
    var isDropTarget = false { didSet { if isDropTarget != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        lineBreakMode = .byTruncatingMiddle
        (cell as? NSButtonCell)?.lineBreakMode = .byTruncatingMiddle
        focusRingType = .none
        alignment = .center
        wantsLayer = true
        layer?.cornerRadius = 5
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    /// The strip decides what a right click on a segment offers.
    override func menu(for event: NSEvent) -> NSMenu? { superview?.menu(for: event) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = !isLast }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor =
            isDropTarget
            ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.35).cgColor
            : hovering ? NSColor.quaternaryLabelColor.cgColor : nil
    }

    override func drawFocusRingMask() {}
}
