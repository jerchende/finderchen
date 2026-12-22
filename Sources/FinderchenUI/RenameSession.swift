import AppKit
import FinderchenKit

/// Where a commit goes on: stay, or open the field of the next or the previous row (Tab, ⇧Tab).
enum Next { case stay, next, previous }

/// The field over one row of the list in which a file is renamed.
///
/// The field is a view of its own over the row, not part of the cell: `reloadData` would throw a cell away
/// together with what was typed. It is bound to the item it was opened on (key and `fileID`), so what is renamed
/// is never another item that has its key by now. A search hit is renamed in its own folder, below the start folder. From the commit until the answer of the center the field stays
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
    /// Nothing is left to do: the field is gone and the answer is in.
    var onDone: (() -> Void)?
    /// Same, for the window manager, which keeps every unfinished session whatever happens to its window.
    var onFinal: (() -> Void)?
    /// The commit was caused by leaving (a click elsewhere, a change of folder, closing): its reports are the last word.
    private(set) var leaving = false
    /// Set by the window when the field is let go of: the count of its changes of folder then, -1 when a change of
    /// folder itself let go of it; `nil` until then. A report is kept only through the change that follows the
    /// leaving.
    var leftAtChange: Int?
    /// The new name while the answer is in and the field waits for the list to settle.
    var settledName: String? { phase == .settling ? settled?.name : nil }
    /// Test seam: runs when the answer is in and the field waits for the list to settle.
    var didSettle: (() -> Void)?
    /// The window follows the renamed folder of the field: the next change of rows is that, not a change of folder.
    var followsFolder = false
    /// The item as it was when the commit started; the chain finds its stop by it.
    private(set) var committed: FileItem?
    private var endBlocks: [() -> Void] = []
    private var answerBlocks: [(String?) -> Void] = []
    private var knownKeys: Set<String> = []
    private var verifying = false
    /// The keys this session asked the model to select before its rename was answered; a failure withdraws only that.
    private var wish: Set<String>?
    /// A text for the status bar: a failure, or a name problem, when the field is not open any more to say it.
    var report: (String) -> Void = { _ in }
    /// Says a refusal at the field while it stays open; gone when the user types on, the field ends, its row
    /// scrolls out of sight or the window closes.
    var bubble: RenameBubble = PopoverBubble()
    private var scrollObserver: NSObjectProtocol?
    /// After a rename that happened, with the new name.
    var renamed: ((String) -> Void)?
    /// The item Tab or ⇧Tab goes to from `item`, if there is one.
    var neighbor: ((FileItem, Next) -> FileItem?)?

    private weak var list: FileListController?
    private let operations: OperationCenter
    /// The folder the item's row is listed for (a hit's lies below it, at its `location`). Not the window's: it may be
    /// somewhere else by the time a commit is answered. It moves with the folder when that is renamed in finderchen.
    private(set) var folder: URL
    private var attached = true
    private var columnObserver: NSObjectProtocol?
    private var selectionBeforeWait = NSRange(location: 0, length: 0)
    private var settled: (name: String, fileID: UInt64, next: FileItem)?
    /// How long a Tab waits for the list to show the new name before going on with the list as it is.
    /// A test lifts it to see that a Tab goes on without it; nothing else sets it.
    var settleLimitForTests: TimeInterval = 2

    init(list: FileListController, item: FileItem, operations: OperationCenter) {
        self.list = list
        self.item = item
        self.operations = operations
        folder = list.model.folder
        knownKeys = Set(list.items.map(\.key))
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
        list.table.topmost = field
        place()
        columnObserver = NotificationCenter.default.addObserver(
            forName: NSTableView.columnDidResizeNotification, object: list.table, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        if let clip = list.table.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.closeBubbleIfOutOfSight() }
            }
        }
        guard let window = list.view.window else { return }
        window.makeFirstResponder(field)
        // The name without its extension; a folder, and a name that has no extension, whole.
        let base = FileNames.split(text, isFolder: item.kind == .folder).base
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (base as NSString).length)
    }

    deinit {
        if let columnObserver { NotificationCenter.default.removeObserver(columnObserver) }
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
    }

    // MARK: - Commands

    /// Renames what the field was opened on to the typed name. Nothing happens for a name that is no name or
    /// for an unchanged one; the field stays open for the first and closes for the second.
    func commit(then next: Next) {
        run(then: next, detaching: false)
    }

    /// For a click elsewhere, a change of folder, opening something and closing the window: commits, and lets go of
    /// the field at once. The operation runs to its end; its failure is reported. True when a rename was started.
    /// `restoringFocus` is false when the focus is on its way to another control: it must end there.
    @discardableResult
    func commitAndDetach(restoringFocus: Bool = true) -> Bool {
        run(then: .stay, detaching: true, restoringFocus: restoringFocus)
    }

    func cancel() {
        guard phase == .editing else { return }
        answerBlocks.removeAll()
        finish(.cancelled)
    }

    /// Runs `block` when the rename of this session has been answered: with the new name, or with nil for a commit
    /// that changed nothing. It never runs for a failure, which is shown instead.
    func whenAnswered(_ block: @escaping (String?) -> Void) {
        answerBlocks.append(block)
    }

    /// Runs `block` once nothing is left to do, however it ended: renamed, unchanged, refused or failed.
    func whenDone(_ block: @escaping () -> Void) {
        endBlocks.append(block)
    }

    /// The folder was renamed or moved in finderchen.
    func folderMoved(from old: URL, to new: URL) {
        guard old.contains(folder) else { return }
        let base = old.standardizedFileURL.pathComponents.count
        let rest = folder.standardizedFileURL.pathComponents.dropFirst(base)
        folder = rest.reduce(new.standardizedFileURL) { $0.appendingPathComponent($1, isDirectory: true) }
        followsFolder = true
    }

    /// The list shows other rows: the field follows its item, or closes when that is gone.
    func listChanged() {
        guard phase != .ended, let list, list.model.state == .loaded else { return }
        defer { if phase != .ended { knownKeys = Set(list.items.map(\.key)) } }
        switch phase {
        case .ended:
            return
        case .editing:
            guard let found = locate() else {
                verifyPresence()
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
            if !list.model.hasSelectionWish { completeAdvance() }
        }
    }

    /// The item is not among the rows: hidden by the filter or the hidden setting, or really gone. The folder tells.
    private func verifyPresence() {
        guard !verifying else { return }
        verifying = true
        let path = url(of: item).path
        let identity = item.fileID
        DispatchQueue.global(qos: .userInitiated).async {
            let present = Self.isStillThere(path, identity: identity)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.verifying = false
                    guard self.phase == .editing else { return }
                    if let back = self.locate() {
                        // The row came back while the folder was looked at: the field stays.
                        self.item = back.item
                        self.place()
                    } else if present {
                        // Like a click elsewhere, what was typed is renamed; but nothing was left, so its report is
                        // not kept through a change of folder.
                        self.run(then: .stay, detaching: true, isLeaving: false)
                    } else {
                        self.reportGone()
                        self.finish(.gone)
                    }
                }
            }
        }
    }

    private nonisolated static func isStillThere(_ path: String, identity: UInt64) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (identity == 0 || UInt64(info.st_ino) == identity)
    }

    /// At the field in the bubble; where it cannot be shown (the window is not on screen), in the status bar, so
    /// that the reason is never lost.
    private func say(_ message: String) {
        if !bubble.show(message, at: field) { report(message) }
    }

    private func reportGone() {
        report(Strings.message(for: FileFailure(url: url(of: item), reason: .gone)))
        answerBlocks.removeAll()
    }

    // MARK: - Commit

    @discardableResult
    private func run(then requested: Next, detaching: Bool, restoringFocus: Bool = true, isLeaving: Bool = true) -> Bool {
        if detaching && isLeaving && phase == .editing { leaving = true }
        guard phase == .editing else {
            if detaching { detach(restoringFocus: restoringFocus) }
            return false
        }
        let text = field.stringValue
        let name: String
        do {
            name = try FileNames.typed(text)
        } catch {
            answerBlocks.removeAll()
            let message = Strings.message(for: (error as? NameProblem) ?? .empty, typed: text)
            if detaching {
                report(message)
                finish(.cancelled, restoringFocus: restoringFocus)
            } else {
                say(message)
            }
            return false
        }
        guard let found = locate() else {
            // Not among the rows: hidden or gone. The folder decides, off the main thread.
            phase = .waiting
            selectionBeforeWait = field.currentEditor()?.selectedRange ?? NSRange(location: 0, length: 0)
            setEditable(false)
            let path = url(of: item).path
            let identity = item.fileID
            if detaching { detach(restoringFocus: restoringFocus) }
            DispatchQueue.global(qos: .userInitiated).async {
                let present = Self.isStillThere(path, identity: identity)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if present {
                            self.proceed(name: name, requested: requested, detaching: detaching)
                        } else {
                            self.reportGone()
                            if self.attached { self.finish(.gone) } else { self.ended() }
                        }
                    }
                }
            }
            return false
        }
        item = found.item
        return proceed(name: name, requested: requested, detaching: detaching, restoringFocus: restoringFocus)
    }

    /// The item is known to be there. Unchanged: done. Else the rename is sent.
    @discardableResult
    private func proceed(name: String, requested: Next, detaching: Bool, restoringFocus: Bool = true) -> Bool {
        var following = requested == .stay ? nil : neighbor?(item, requested)
        if detaching { following = nil }
        committed = item
        if Array(name.utf8) == Array(item.name.utf8) {
            advance = following
            let blocks = answerBlocks
            answerBlocks.removeAll()
            if attached {
                finish(.unchanged, restoringFocus: restoringFocus)
            } else {
                ended()
            }
            for block in blocks { block(nil) }
            return false
        }
        // The wish to select the new name goes before the rename, so that the load it causes is started after.
        // A Tab waits for the load that holds the name, shown or not. A search reads the hit's folder for its wish,
        // which is made when the answer is in.
        if !detaching, let model = list?.model, model.searchState == nil {
            let keys: Set<String> = [item.key(named: name)]
            model.select(whenShown: keys)
            wish = keys
        }
        if phase == .editing {
            phase = .waiting
            selectionBeforeWait = field.currentEditor()?.selectedRange ?? NSRange(location: 0, length: 0)
            setEditable(false)
        }
        if detaching { detach(restoringFocus: restoringFocus) }
        // An earlier reason does not hold for the new try.
        bubble.close()
        send(item, to: name, from: folder, following: following)
        return true
    }

    private func send(_ item: FileItem, to name: String, from startFolder: URL, following: FileItem?) {
        let source = item.url(in: startFolder)
        let operations = operations
        // The task keeps the session alive until the answer, also when the field is gone.
        Task { @MainActor in
            let result = await operations.rename(source, to: name)
            if case let .failure(failure) = result, failure.reason == .gone, !self.folder.isSamePlace(as: startFolder) {
                // The folder was renamed while the commit was on its way: the same, in the new place. Again as
                // often as the folder changed since the last try; that ends by itself.
                self.send(item, to: name, from: self.folder, following: following)
                return
            }
            self.answered(result, name: name, renamedItem: item, following: following)
        }
    }

    private func answered(_ result: Result<URL, FileFailure>, name: String, renamedItem: FileItem, following: FileItem?) {
        switch result {
        case .success:
            renamed?(name)
            let blocks = answerBlocks
            answerBlocks.removeAll()
            defer { for block in blocks { block(name) } }
            guard attached else {
                ended()
                return
            }
            // Searching: the hit's folder is read again now; its row is selected under the new key if it is still a
            // hit, and nothing is when it left the list. Tab waits for that read, never for the time limit.
            if let model = list?.model, model.searchState != nil, model.folder.isSamePlace(as: folder) {
                model.select(whenShown: [renamedItem.key(named: name)])
            }
            if let following {
                settled = (name, renamedItem.fileID, following)
                phase = .settling
                didSettle?()
                DispatchQueue.main.asyncAfter(deadline: .now() + settleLimitForTests) { [weak self] in
                    MainActor.assumeIsolated {
                        if self?.phase == .settling { self?.completeAdvance() }
                    }
                }
                listChanged()
            } else {
                finish(.renamed(to: name))
            }
        case let .failure(failure):
            answerBlocks.removeAll()
            let message = Strings.message(for: failure)
            guard attached else {
                report(message)
                ended()
                return
            }
            // Only the session's own wish: in a search none is made before the answer, and another one (undo's, for
            // example) may be waiting.
            if let wish { list?.model.withdrawSelectionWish(wish) }
            wish = nil
            if failure.reason == .gone {
                report(message)
                finish(.gone)
                return
            }
            phase = .editing
            setEditable(true)
            if let editor = field.currentEditor() {
                editor.selectedRange = selectionBeforeWait
                if list?.view.window?.firstResponder !== editor { list?.view.window?.makeFirstResponder(field) }
            }
            // The field stays open for another name: the reason is said there, not in the status bar.
            say(message)
        }
    }

    private func completeAdvance() {
        guard phase == .settling, let settled else { return }
        advance = settled.next
        finish(.renamed(to: settled.name))
    }

    /// The answer is final: nothing is stored that could still be called.
    private func ended() {
        phase = .ended
        answerBlocks.removeAll()
        let done = onDone
        let final = onFinal
        onDone = nil
        onFinal = nil
        done?()
        final?()
        let blocks = endBlocks
        endBlocks.removeAll()
        for block in blocks { block() }
    }

    // MARK: - Field

    /// Where the item is in the list now: the row with its key and identity, else the one with its identity
    /// (it was renamed from outside). An item of the same key but another identity is not it.
    private func locate() -> (row: Int, item: FileItem)? {
        guard let list else { return nil }
        let items = list.items
        let known = item.fileID != 0
        if let row = items.firstIndex(where: { $0.key == item.key && (!known || $0.fileID == item.fileID) }) {
            return (row, items[row])
        }
        // Renamed from outside: the same identity under a key the list did not have before. A key it had is
        // another link of the same file, not the item.
        guard known, let row = items.firstIndex(where: { $0.fileID == item.fileID && !knownKeys.contains($0.key) })
        else { return nil }
        return (row, items[row])
    }

    private func url(of item: FileItem) -> URL {
        item.url(in: folder)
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
    private func detach(restoringFocus: Bool) {
        guard attached else { return }
        attached = false
        removeField(restoringFocus: restoringFocus)
        onEnd?()
    }

    private func removeField(restoringFocus: Bool) {
        bubble.close()
        if let columnObserver {
            NotificationCenter.default.removeObserver(columnObserver)
            self.columnObserver = nil
        }
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        setEditable(true)
        if restoringFocus, let window = field.window, let editor = field.currentEditor(), window.firstResponder === editor,
            let table = list?.table {
            window.makeFirstResponder(table)
        }
        list?.table.topmost = nil
        field.removeFromSuperview()
    }

    private func finish(_ ending: Ending, restoringFocus: Bool = true) {
        self.ending = ending
        phase = .ended
        if attached {
            attached = false
            removeField(restoringFocus: restoringFocus)
            onEnd?()
        }
        ended()
    }

    /// The row of the field scrolled out of the visible part of the list.
    private func closeBubbleIfOutOfSight() {
        guard bubble.isShown, let table = list?.table else { return }
        if !table.visibleRect.intersects(field.frame) { bubble.close() }
    }

    // MARK: - NSTextFieldDelegate

    /// Typing on answers the bubble.
    func controlTextDidChange(_ notification: Notification) {
        bubble.close()
    }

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
        // The focus is on its way to another control and must end there.
        commitAndDetach(restoringFocus: false)
    }
}
