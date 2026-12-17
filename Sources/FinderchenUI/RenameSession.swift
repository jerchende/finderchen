import AppKit
import FinderchenKit

/// Where a commit goes on: stay, or open the field of the next or the previous row (Tab, ⇧Tab).
enum Next { case stay, next, previous }

/// The field over one row of the list in which a file is renamed.
///
/// The field is a view of its own over the row, not part of the cell: `reloadData` would throw a cell away
/// together with what was typed. It is bound to the item it was opened on (name and `fileID`), so what is renamed
/// is never another item that has its name by now. From the commit until the answer of the center the field stays
/// up, is first responder and takes no input, so that nothing typed in that time reaches the table (it would
/// filter or open something). A commit caused by a click elsewhere, a change of folder or closing the window runs
/// to its end after the field is gone; its failure goes to `report`.
@MainActor
final class RenameSession: NSObject, NSTextFieldDelegate {
    enum Phase: Equatable {
        /// The user types.
        case editing
        /// Committed; the center has not answered.
        case waiting
        /// Renamed, and Tab goes on: waits until the list shows the new name, so that the next field opens on
        /// the list as it is then.
        case settling
        case ended
    }

    enum Ending: Equatable {
        case cancelled, unchanged, gone
        case renamed(to: String)
    }

    /// The field, a subview of the table while the session is attached.
    let field = NSTextField()
    private(set) var phase = Phase.editing
    /// The item the field was opened on, as the list shows it now.
    private(set) var item: FileItem
    private(set) var ending: Ending?
    /// The row Tab or ⇧Tab goes to once this one ended in a rename or without a change.
    private(set) var advance: FileItem?

    /// The field is gone (ended, or let go of by a click elsewhere, a folder change or closing the window).
    var onEnd: (() -> Void)?
    /// A text for the status bar: a failure, or a name problem.
    var report: (String) -> Void = { _ in }
    /// After a rename that happened, with the new name.
    var renamed: ((String) -> Void)?
    /// The item Tab or ⇧Tab goes to from `item`, if there is one.
    var neighbor: ((FileItem, Next) -> FileItem?)?

    private weak var list: FileListController?
    private let operations: OperationCenter
    /// The folder of the item. Fixed: the window may be somewhere else by the time a commit is answered.
    private let folder: URL
    private var attached = true
    private var columnObserver: NSObjectProtocol?
    private var selectionBeforeWait = NSRange(location: 0, length: 0)
    private var settled: (name: String, fileID: UInt64, next: FileItem)?
    /// How long a Tab waits for the list to show the new name before going on with the list as it is.
    private let settleLimit: TimeInterval = 2

    init(list: FileListController, item: FileItem, operations: OperationCenter) {
        self.list = list
        self.item = item
        self.operations = operations
        folder = list.model.folder
        super.init()
        let text = FileNames.shown(item.name)
        field.stringValue = text
        field.font = ListMetrics.font
        field.delegate = self
        field.isBordered = true
        field.bezelStyle = .squareBezel
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.focusRingType = .exterior
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.lineBreakMode = .byClipping
        field.setAccessibilityLabel(Strings.renameField(item.name))
        list.table.addSubview(field)
        place()
        columnObserver = NotificationCenter.default.addObserver(
            forName: NSTableView.columnDidResizeNotification, object: list.table, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        guard let window = list.view.window else { return }
        window.makeFirstResponder(field)
        // The name without its extension; a folder, and a name that has no extension, whole.
        let base = FileNames.split(text, isFolder: item.kind == .folder).base
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (base as NSString).length)
    }

    deinit {
        if let columnObserver { NotificationCenter.default.removeObserver(columnObserver) }
    }

    // MARK: - Commands

    /// Renames what the field was opened on to the typed name. Nothing happens for a name that is no name or
    /// for an unchanged one; the field stays open for the first and closes for the second.
    func commit(then next: Next) {
        run(then: next, detaching: false)
    }

    /// For a click elsewhere, a change of folder, opening something and closing the window: commits, and lets go of
    /// the field at once. The operation runs to its end; its failure is reported. True when a rename was started.
    @discardableResult
    func commitAndDetach() -> Bool {
        run(then: .stay, detaching: true)
    }

    func cancel() {
        guard phase == .editing else { return }
        finish(.cancelled)
    }

    /// The list shows other rows: the field follows its item, or closes when that is gone.
    func listChanged() {
        switch phase {
        case .ended:
            return
        case .editing:
            guard let found = locate() else {
                report(Strings.message(for: FileFailure(url: url(of: item), reason: .gone)))
                finish(.gone)
                return
            }
            item = found.item
            place()
        case .waiting:
            if let found = locate() {
                item = found.item
                place()
            }
        case .settling:
            guard let settled, let list else { return }
            if list.items.contains(where: { $0.name == settled.name && $0.fileID == settled.fileID }) { completeAdvance() }
        }
    }

    // MARK: - Commit

    @discardableResult
    private func run(then requested: Next, detaching: Bool) -> Bool {
        guard phase == .editing else {
            if detaching { detach() }
            return false
        }
        let text = field.stringValue
        let name: String
        do {
            name = try FileNames.typed(text)
        } catch {
            report(Strings.message(for: (error as? NameProblem) ?? .empty, typed: text))
            if detaching { finish(.cancelled) }
            return false
        }
        guard let found = locate() else {
            report(Strings.message(for: FileFailure(url: url(of: item), reason: .gone)))
            finish(.gone)
            return false
        }
        item = found.item
        var following = requested == .stay ? nil : neighbor?(item, requested)
        if detaching { following = nil }
        if Array(name.utf8) == Array(item.name.utf8) {
            advance = following
            finish(.unchanged)
            return false
        }
        let source = url(of: item)
        // The wish to select the new name goes before the rename, so that the load it causes is started after.
        if following == nil, !detaching { list?.model.select(whenShown: [name]) }
        phase = .waiting
        selectionBeforeWait = field.currentEditor()?.selectedRange ?? NSRange(location: 0, length: 0)
        setEditable(false)
        let item = item
        let operations = operations
        if detaching { detach() }
        // The task keeps the session alive until the answer, also when the field is gone.
        Task { @MainActor in
            let result = await operations.rename(source, to: name)
            self.answered(result, name: name, renamedItem: item, following: following)
        }
        return true
    }

    private func answered(_ result: Result<URL, FileFailure>, name: String, renamedItem: FileItem, following: FileItem?) {
        switch result {
        case .success:
            renamed?(name)
            guard attached else {
                phase = .ended
                return
            }
            if let following {
                settled = (name, renamedItem.fileID, following)
                phase = .settling
                DispatchQueue.main.asyncAfter(deadline: .now() + settleLimit) { [weak self] in
                    MainActor.assumeIsolated {
                        if self?.phase == .settling { self?.completeAdvance() }
                    }
                }
                listChanged()
            } else {
                finish(.renamed(to: name))
            }
        case let .failure(failure):
            report(Strings.message(for: failure))
            guard attached else {
                phase = .ended
                return
            }
            list?.model.select(whenShown: [])
            if failure.reason == .gone {
                finish(.gone)
                return
            }
            phase = .editing
            setEditable(true)
            if let editor = field.currentEditor() {
                editor.selectedRange = selectionBeforeWait
                if list?.view.window?.firstResponder !== editor { list?.view.window?.makeFirstResponder(field) }
            }
        }
    }

    private func completeAdvance() {
        guard phase == .settling, let settled else { return }
        advance = settled.next
        finish(.renamed(to: settled.name))
    }

    // MARK: - Field

    /// Where the item is in the list now: the row with its name and identity, else the one with its identity
    /// (it was renamed from outside). An item of the same name but another identity is not it.
    private func locate() -> (row: Int, item: FileItem)? {
        guard let list else { return nil }
        let items = list.items
        let known = item.fileID != 0
        if let row = items.firstIndex(where: { $0.name == item.name && (!known || $0.fileID == item.fileID) }) {
            return (row, items[row])
        }
        guard known, let row = items.firstIndex(where: { $0.fileID == item.fileID }) else { return nil }
        return (row, items[row])
    }

    private func url(of item: FileItem) -> URL {
        folder.appendingPathComponent(item.name, isDirectory: item.kind != .file)
    }

    /// Puts the field over the name of the item's row.
    private func place() {
        guard attached, let list, let found = locate() else { return }
        let cell = list.table.frameOfCell(atColumn: 0, row: found.row)
        // The text of a name cell starts right of the icon.
        let left: CGFloat = 26
        let frame = NSRect(x: cell.minX + left, y: cell.minY + 1, width: max(cell.width - left - 4, 40), height: max(cell.height - 2, 0))
        if field.frame != frame { field.frame = frame }
    }

    private func setEditable(_ editable: Bool) {
        (field.currentEditor() as? NSTextView)?.isEditable = editable
    }

    /// Lets go of the field: it leaves the table, the focus goes back to the table if it was in the field. What
    /// is committed goes on without it.
    private func detach() {
        guard attached else { return }
        attached = false
        removeField()
        onEnd?()
    }

    private func removeField() {
        if let columnObserver {
            NotificationCenter.default.removeObserver(columnObserver)
            self.columnObserver = nil
        }
        setEditable(true)
        if let window = field.window, let editor = field.currentEditor(), window.firstResponder === editor, let table = list?.table {
            window.makeFirstResponder(table)
        }
        field.removeFromSuperview()
    }

    private func finish(_ ending: Ending) {
        self.ending = ending
        phase = .ended
        guard attached else { return }
        attached = false
        removeField()
        onEnd?()
    }

    // MARK: - NSTextFieldDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // Waiting for the answer takes no command either.
        guard phase == .editing else { return true }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            commit(then: .stay)
        case #selector(NSResponder.insertTab(_:)):
            commit(then: .next)
        case #selector(NSResponder.insertBacktab(_:)):
            commit(then: .previous)
        case #selector(NSResponder.cancelOperation(_:)):
            cancel()
        default:
            return false
        }
        return true
    }

    /// The focus cannot leave while an answer is awaited.
    func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
        phase == .editing || !attached
    }

    /// The focus went elsewhere, for example by a click: that commits.
    func controlTextDidEndEditing(_ notification: Notification) {
        guard phase == .editing, attached else { return }
        commitAndDetach()
    }
}
