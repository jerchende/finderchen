import AppKit
import FinderchenKit

/// One row of the chain Tab goes through, as it was when the first field opened.
struct RenameStop: Equatable {
    var key: String
    var fileID: UInt64

    func matches(_ item: FileItem) -> Bool { item.key == key && item.fileID == fileID }
}

/// A rename that was answered, for the moment until the list shows it: a row the caller still holds under the old
/// key goes by the new name. Rows of a load committed after the answer show the folder as it is, so the entry goes
/// with the first such load; while searching, with the read of the hit's folder it asked for, whatever other reads
/// still wait. An entry left longer would send a later action to whatever has the new name by then.
struct AnsweredRename {
    /// The folder the rows are listed for (the start folder of a search).
    var folder: URL
    var fileID: UInt64
    /// The key of the row before the rename.
    var old: String
    /// The new name.
    var new: String
    /// `FolderModel.shownLoad` when the answer came.
    var shownLoad: Int
    /// While searching, the request that reads the hit's folder again (`FolderModel.showsRead(of:)`).
    var request: Int?

    func covers(_ item: FileItem, in itemFolder: URL) -> Bool {
        renameCovers(folder: folder, key: old, fileID: fileID, item: item, in: itemFolder)
    }
}

/// The one rule by which a rename, waiting or answered, stands for a row: the same folder and the same key, and
/// where both know their file identity, the same one. The key counts also with an identity, because two hard links
/// in one folder share it.
func renameCovers(folder: URL, key: String, fileID: UInt64, item: FileItem, in itemFolder: URL) -> Bool {
    guard item.key == key, folder.isSamePlace(as: itemFolder) else { return false }
    return fileID == 0 || item.fileID == 0 || fileID == item.fileID
}

extension RenameSession {
    /// Whether this rename, while not ended, stands for `item` of `itemFolder`.
    func covers(_ item: FileItem, in itemFolder: URL) -> Bool {
        phase != .ended && renameCovers(folder: folder, key: self.item.key, fileID: self.item.fileID, item: item, in: itemFolder)
    }
}

extension BrowserWindowController {
    // MARK: - Renaming

    /// Off in a text field, while more or fewer than one row is selected, and while another folder is opening.
    var canRename: Bool {
        guard !(window?.firstResponder is NSText), !pathBar.isEditing, renameSession == nil else { return false }
        return list.selectedItems.count == 1 && model.state == .loaded && model.requestedFolder.isSamePlace(as: model.folder)
    }

    @objc func renameSelection(_ sender: Any?) {
        guard canRename, let item = list.selectedItems.first else { return }
        beginRename(of: item, chain: nil)
    }

    /// Opens the field on `item`. `chain` is the order Tab goes through, kept from the first field of the chain.
    func beginRename(of item: FileItem, chain: [RenameStop]?, byUser: Bool = true) {
        guard !services.quitGate.isClosed else {
            if byUser { beep() }
            return
        }
        if let open = renameSession {
            // Only one field per window: starting another commits the first. One that waits for an answer holds
            // the focus, so nothing starts then.
            guard open.phase == .editing else { return }
            open.commitAndDetach()
        }
        userActed()
        renameChain = chain ?? list.items.map { RenameStop(key: $0.key, fileID: $0.fileID) }
        // Selecting also scrolls the row into view.
        list.showSelection([item.key])
        let session = RenameSession(list: list, item: item, operations: services.operations)
        session.report = renameReporter(for: session)
        session.bubble = services.renameBubble()
        session.renamed = { [weak self, weak session] name in
            guard let self else { return }
            if let session, let old = session.committed {
                // A search shows the rename once the hit's folder is read again; the entry goes with that read.
                var request: Int?
                if self.model.searchState != nil, self.model.folder.isSamePlace(as: session.folder) {
                    request = self.model.searchFoldersChanged([old.url(in: session.folder).deletingLastPathComponent()])
                }
                self.answeredRenames.append(AnsweredRename(
                    folder: session.folder, fileID: old.fileID, old: old.key, new: name, shownLoad: self.model.shownLoad,
                    request: request))
            }
            self.showWhereRenamedItemWent(name)
        }
        session.neighbor = { [weak self] item, next in self?.neighbor(of: item, next) }
        session.onEnd = { [weak self, weak session] in self?.renameEnded(session) }
        session.onDone = { [weak self, weak session] in
            guard let self, let session else { return }
            self.allRenames.removeAll { $0 === session }
        }
        allRenames.append(session)
        renameTracker?(session)
        renameSession = session
    }

    private func renameEnded(_ session: RenameSession?) {
        guard let session else { return }
        session.leftAtChange = changingFolder ? -1 : folderChanges
        if renameSession === session { renameSession = nil }
        if case let .renamed(name) = session.ending {
            let renamed = session.committed ?? session.item
            if let index = renameChain?.firstIndex(where: { $0.matches(renamed) }) {
                renameChain?[index].key = renamed.key(named: name)
            }
        }
        guard let target = session.advance, let row = currentRow(of: target) else {
            if renameSession == nil { renameChain = nil }
            return
        }
        beginRename(of: row, chain: renameChain)
    }

    /// The row as the list shows it now.
    private func currentRow(of item: FileItem) -> FileItem? {
        list.items.first { $0.key == item.key && $0.fileID == item.fileID }
    }

    /// The row Tab or ⇧Tab goes to from `item`: the next one of the chain that is still there.
    private func neighbor(of item: FileItem, _ next: Next) -> FileItem? {
        guard let chain = renameChain, let index = chain.firstIndex(where: { $0.matches(item) }) else { return nil }
        let candidates = next == .previous ? Array(chain[..<index].reversed()) : Array(chain[(index + 1)...])
        for stop in candidates {
            if let row = list.items.first(where: stop.matches) { return row }
        }
        return nil
    }

    /// A text for the status bar. A window that is gone has nothing to show it on: the front window does.
    private func renameReporter(for session: RenameSession) -> (String) -> Void {
        let elsewhere = showElsewhere
        return { [weak self, weak session] text in
            if let self, !self.isClosed {
                self.list.statusBar.showMessage(text)
                // Only what a commit by leaving says is kept through the change of folder that goes with it: not when
                // that change has happened already or is what let go of the field.
                let left = session?.leftAtChange
                let keep = session?.leaving == true && !self.changingFolder && (left == nil || left == self.folderChanges)
                self.keptMessage = keep ? text : nil
            } else {
                elsewhere?(text, false)
            }
        }
    }

    /// The new name does not show in the list: the filter hides it, or it begins with a dot. With both, the dot wins.
    private func showWhereRenamedItemWent(_ name: String) {
        guard !isClosed else { return }
        if name.hasPrefix("."), !model.showHidden {
            list.statusBar.showMessage(Strings.hiddenAsDotName(name))
        } else if !model.filter.isEmpty, matchRange(of: model.filter, in: name) == nil {
            list.statusBar.showMessage(Strings.hiddenByFilter(name))
        }
    }

    /// Before something else acts on rows of `folder`: a field that is open commits, and an action on the item that
    /// is being renamed waits for the answer and then acts on the item under its new name. If the rename fails, the
    /// action does not run and the failure is shown. An action on other rows runs at once.
    func afterRenames(of items: [FileItem], in folder: URL, _ action: @escaping ([FileItem]) -> Void) {
        let sessions = allRenames.filter { session in items.contains { session.covers($0, in: folder) } }
        let names = RenamedNames()
        var waiting = 0
        for session in sessions {
            if let name = session.settledName {
                // The answer is in: the item has its new name.
                names.byID[ObjectIdentifier(session)] = name
            } else {
                waiting += 1
            }
        }
        let remaining = Counter(waiting)
        // What the stored blocks need, as plain values: no session and no window is held while they wait.
        let targets = sessions.map { (id: ObjectIdentifier($0), folder: $0.folder, fileID: $0.item.fileID, key: $0.item.key) }
        let answered = answeredRenames
        func fire() {
            guard !remaining.fired else { return }
            remaining.fired = true
            action(items.map { item in
                if let target = targets.first(where: {
                    renameCovers(folder: $0.folder, key: $0.key, fileID: $0.fileID, item: item, in: folder)
                }), let name = names.byID[target.id] {
                    return item.renamed(to: name)
                }
                // Renamed a moment ago: the row the caller holds may still carry the old name.
                if let known = answered.last(where: { $0.covers(item, in: folder) }) { return item.renamed(to: known.new) }
                return item
            })
        }
        for session in sessions where session.settledName == nil {
            let id = ObjectIdentifier(session)
            // The blocks are emptied at every end and hold nothing but plain values and these two boxes.
            session.whenAnswered { name in
                if let name { names.byID[id] = name }
                remaining.count -= 1
                if remaining.count == 0 { fire() }
            }
        }
        // A field that only waits for the list to settle goes on to the next row.
        if renameSession?.phase != .settling { renameSession?.commitAndDetach() }
        if remaining.count == 0 { fire() }
    }

    /// The name a row of `folder` goes by now: `nil` while its rename is not answered, the new name when it was
    /// answered and the list does not show that yet.
    func currentName(of item: FileItem, in folder: URL) -> String? {
        if let session = allRenames.first(where: { $0.covers(item, in: folder) }) { return session.settledName }
        return answeredRenames.last { $0.covers(item, in: folder) }?.new ?? item.name
    }

    /// At every change of the list: answered renames go once a load committed after their answer is shown, or, while
    /// searching, once the hits show the read of their folder.
    func forgetShownRenames() {
        let shown = model.shownLoad
        answeredRenames.removeAll { entry in
            if entry.shownLoad != shown { return true }
            guard let request = entry.request, model.showsRead(of: request) else { return false }
            sayIfHitLeft(after: entry)
            return true
        }
    }

    /// The hits show the read of the renamed hit's folder: when the hit is not among them and its new name does not
    /// fit the search, the user is told why it went. Not when it is still there, and not when it went for another
    /// reason (a dot name, which has its own text, or a file that is gone).
    private func sayIfHitLeft(after entry: AnsweredRename) {
        guard !isClosed, let search = model.searchState, entry.folder.isSamePlace(as: model.folder) else { return }
        var parts = entry.old.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        parts[parts.count - 1] = entry.new
        let newKey = parts.joined(separator: "/")
        guard !model.rows.contains(where: { $0.key == newKey }), matchRange(of: search.text, in: entry.new) == nil,
            !(entry.new.hasPrefix(".") && !model.showHidden)
        else { return }
        list.statusBar.showMessage(Strings.hitLeftSearch(entry.new))
    }

    /// The list reported a change of the model.
    func renameSessionSees(_ change: FolderModel.Change) {
        guard let session = renameSession else { return }
        if change == .replaced, session.followsFolder {
            // The window follows the renamed folder of the field: the rows are the same ones in the new place.
            session.followsFolder = false
            session.listChanged()
        } else if change == .replaced {
            // The folder changed under the field without a request of the user (it vanished): what was typed
            // is sent to the folder it belonged to, which then answers.
            session.commitAndDetach()
        } else {
            session.listChanged()
        }
    }

    /// "Umbenennen" in the context menu, built for `items` of `folder`.
    func renameFromMenu(_ items: [FileItem], in folder: URL) {
        guard items.count == 1, folder.isSamePlace(as: model.folder), model.state == .loaded,
            model.requestedFolder.isSamePlace(as: model.folder), let item = currentRow(of: items[0])
        else { return }
        beginRename(of: item, chain: nil)
    }
}

/// State shared by the blocks of one `afterRenames` call.
private final class RenamedNames {
    var byID: [ObjectIdentifier: String] = [:]
}

private final class Counter {
    var count: Int
    var fired = false
    init(_ count: Int) { self.count = count }
}

extension FileItem {
    fileprivate func renamed(to name: String) -> FileItem {
        var copy = self
        copy.name = name
        copy.displayName = name
        return copy
    }
}

// MARK: - New folder, Trash, undo

extension BrowserWindowController {
    /// Commands that change files act on the folder on screen. They are off while another folder is opening, while
    /// the list shows an error, while the volume is being ejected, and once the app has decided to quit. The main
    /// menu and the context menu ask here.
    var canChangeFiles: Bool {
        guard !services.quitGate.isClosed, model.state == .loaded, model.requestedFolder.isSamePlace(as: model.folder) else { return false }
        return sidebarSource.ejectionRefusal(for: model.folder, device: model.folderDevice) == nil
    }

    /// The window the dialogs of a job started here go to; `nil` once it is closed.
    var dialogWindow: @MainActor () -> NSWindow? {
        { [weak self] in
            guard let self, !self.isClosed else { return nil }
            return self.window
        }
    }

    /// A text that has the focus (the field of a rename, the path field): ⌘⌫ and ⌘Z belong to it. `undo:` cannot
    /// be used for this, `NSWindow` takes it before the controller sees it.
    private var focusedText: NSTextView? { window?.firstResponder as? NSTextView }

    /// Not while searching: the folder would be made in the start folder, not where the hits are.
    var canCreateFolder: Bool { canChangeFiles && model.searchState == nil }

    @objc func newFolder(_ sender: Any?) {
        createFolder(in: model.folder)
    }

    @objc func moveToTrash(_ sender: Any?) {
        if let text = focusedText {
            text.deleteToBeginningOfLine(sender)
            return
        }
        trash(list.selectedItems, in: model.folder)
    }

    @objc func undoOperation(_ sender: Any?) {
        if let text = focusedText {
            if let manager = text.undoManager, manager.canUndo { manager.undo() } else { beep() }
            return
        }
        guard services.operations.undoAction != nil else {
            beep()
            return
        }
        // An undo may give a renamed item its old name back before the list shows either: from now on the rows
        // the list shows are taken as they are.
        answeredRenames = []
        userActed()
        let folder = model.folder
        run(.undo, requested: [], in: folder, start: { center, dialogs in await center.undo(decider: dialogs) })
    }

    /// The undo item follows the history whenever the menu is looked at; while a text is edited it is the text's.
    func validateUndo(_ item: NSMenuItem) -> Bool {
        if let text = focusedText {
            item.title = Strings.undo
            return text.undoManager?.canUndo ?? false
        }
        let action = services.operations.undoAction
        item.title = Strings.undoTitle(for: action)
        return action != nil
    }

    // MARK: New folder

    /// Creates a folder with the first free name of "Neuer Ordner", "Neuer Ordner 2", … and opens the field on it
    /// as soon as the list shows it. Creating and naming stay two steps for ⌘Z.
    func createFolder(in folder: URL) {
        guard canCreateFolder, folder.isSamePlace(as: model.folder) else {
            beep()
            return
        }
        if let open = renameSession {
            guard open.phase == .editing else {
                beep()
                return
            }
            open.commitAndDetach()
        }
        userActed()
        if pathBar.isEditing { pathBar.cancelEditing() }
        if !model.filter.isEmpty { list.clearFilter() }
        let names = Set(list.items.map(\.name))
        var first = Strings.newFolderName
        if names.contains(first) { first = FileNames.numberedName(of: first, isFolder: true, isTaken: names.contains) }
        let center = services.operations
        Task { @MainActor [weak self] in
            var name = first
            var lastFailure: FileFailure?
            // A name taken meanwhile tries the next; the limit only guards against a volume that says "taken" to all.
            for attempt in 0..<100 {
                // A later name follows the wish only while the user has not chosen something else meanwhile.
                if let self, self.isShowing(folder), attempt == 0 || self.model.hasSelectionWish {
                    self.model.select(whenShown: [name])
                }
                let result = await center.createFolder(named: name, in: folder)
                switch result {
                case let .success(url):
                    self?.newFolderCreated(url.lastPathComponent, in: folder)
                    return
                case let .failure(failure) where failure.reason == .taken:
                    lastFailure = failure
                    name = FileNames.numberedName(of: name, isFolder: true) { _ in false }
                case let .failure(failure):
                    if let self, self.isShowing(folder) { self.model.select(whenShown: []) }
                    self?.showEnd(JobEnd(.newFolder, requested: [], outcome: Self.failed(failure)))
                    return
                }
            }
            // Every name was taken: the last refusal says so.
            guard let lastFailure else { return }
            if let self, self.isShowing(folder) { self.model.select(whenShown: []) }
            self?.showEnd(JobEnd(.newFolder, requested: [], outcome: Self.failed(lastFailure)))
        }
    }

    static func failed(_ failure: FileFailure) -> OperationOutcome {
        var outcome = OperationOutcome()
        outcome.failure = failure
        return outcome
    }

    func isShowing(_ folder: URL) -> Bool {
        !isClosed && model.folder.isSamePlace(as: folder) && model.requestedFolder.isSamePlace(as: folder)
    }

    private func newFolderCreated(_ name: String, in folder: URL) {
        guard isShowing(folder) else { return }
        pendingNewFolder = (folder, name, true)
        openNewFolderField()
    }

    /// After every change of the list: the field opens on the new folder once its row is there. When the first
    /// load that holds the folder does not show its row (the filter hides it), the field is given up: the folder is
    /// only selected and shown once its row appears, never a field minutes later. A change of folder gives it up.
    func openNewFolderField() {
        guard var pending = pendingNewFolder else { return }
        guard isShowing(pending.folder) else {
            if !model.requestedFolder.isSamePlace(as: pending.folder) { pendingNewFolder = nil }
            return
        }
        guard model.state == .loaded else { return }
        // A new folder lies in the folder shown: its key is its name.
        guard let row = list.items.first(where: { $0.key == pending.name }) else {
            if pending.opensField, model.holds(pending.name), !model.rows.contains(where: { $0.key == pending.name }) {
                pending.opensField = false
                pendingNewFolder = pending
            }
            return
        }
        pendingNewFolder = nil
        guard pending.opensField else {
            list.showSelection([row.key])
            return
        }
        if let open = renameSession, open.phase != .editing { return }
        // The field opens by itself: refused without a beep while the app quits.
        beginRename(of: row, chain: nil, byUser: false)
    }

    // MARK: Trash

    /// Moves `items` of `folder` to the Trash without asking. The selection moves at once to the row after them (the
    /// one before when there is none), skipping rows whose trash is still on its way, so that ⌘⌫ can follow ⌘⌫;
    /// with nothing left it is empty. What the job leaves behind is selected again when it ends, unless the user
    /// selected something else meanwhile. A drag that ended on the Trash in the Dock (`fromDrag`) trashes its items
    /// whatever the window shows by then; only a volume that is being ejected stops it.
    func trash(_ items: [FileItem], in folder: URL, fromDrag: Bool = false) {
        let shown = folder.isSamePlace(as: model.folder)
        let device = shown ? model.folderDevice : nil
        let allowed = fromDrag
            ? !services.quitGate.isClosed && sidebarSource.ejectionRefusal(for: folder, device: device) == nil
            : canChangeFiles && shown
        guard allowed, !items.isEmpty else {
            beep()
            return
        }
        if shown { userActed() }
        let keys = Set(items.map(\.key))
        let paths = Set(items.map { $0.url(in: folder).path })
        var moved = Set(list.selectedItems.map(\.key))
        // The selection only moves off rows that go; a drag may have left it elsewhere.
        if shown, !moved.isDisjoint(with: keys) {
            let rows = list.items
            func leaving(_ row: FileItem) -> Bool {
                keys.contains(row.key) || trashing[row.url(in: folder).path] != nil
            }
            let positions = rows.indices.filter { keys.contains(rows[$0].key) }
            var next: String?
            if let last = positions.last { next = rows[(last + 1)...].first { !leaving($0) }?.key }
            if next == nil, let first = positions.first { next = rows[..<first].last { !leaving($0) }?.key }
            moved = Set(next.map { [$0] } ?? [])
            list.showSelection(moved)
        }
        for path in paths { trashing[path, default: 0] += 1 }
        let leavingRows = TrashingRows { [weak self] in
            guard let self else { return }
            for path in paths {
                self.trashing[path, default: 1] -= 1
                if self.trashing[path] == 0 { self.trashing[path] = nil }
            }
        }
        if fromDrag {
            // Promised to the Trash in the Dock: the window is held until the job starts.
            afterRenames(of: items, in: folder) { [self] items in
                startTrash(items, in: folder, rows: leavingRows, selected: moved, fromDrag: true)
            }
        } else {
            afterRenames(of: items, in: folder) { [weak self] items in
                self?.startTrash(items, in: folder, rows: leavingRows, selected: moved)
            }
        }
    }

    /// The sound of the end is the Finder's, played here once per job. Not for the Trash in the Dock (`fromDrag`),
    /// which plays its own when the drag lands.
    private func startTrash(_ items: [FileItem], in folder: URL, rows: TrashingRows, selected: Set<String>, fromDrag: Bool = false) {
        let urls = items.map { $0.url(in: folder) }
        run(.trash, requested: urls, in: folder, start: { center, dialogs in
            await center.trash(urls, decider: dialogs)
        }, ended: { [weak self] outcome, _ in
            rows.end()
            if !fromDrag, let effect = Sound.effect(afterTrashJob: outcome) { Sound.effect(effect) }
            guard let self else { return }
            let gone = Set((outcome.trashed + outcome.deletedForGood + outcome.vanished + (outcome.finder?.trashed ?? [])).map(\.path))
            let left = urls.filter { !gone.contains($0.path) }
            let unchanged = Set(self.list.selectedItems.map(\.key)) == selected
            guard !left.isEmpty, self.isShowing(folder), unchanged else { return }
            self.select(left, in: folder)
        })
    }

    /// "In den Papierkorb" and "Neuer Ordner" in the context menu, built for `items` of `folder`.
    func trashFromMenu(_ items: [FileItem], in folder: URL) { trash(items, in: folder) }
    func newFolderFromMenu(in folder: URL) { createFolder(in: folder) }

    // MARK: Jobs

    /// Starts a job whose questions show on this window, and says how it ended. `nil` from `start` means there
    /// was nothing to do. `ended` gets the outcome after the message, also when the window is closed.
    /// `note` is added to the message of the end.
    func run(
        _ kind: JobKind, requested: [URL], in folder: URL, note: String? = nil,
        start: @escaping @MainActor (OperationCenter, OperationDialogs) async -> OperationOutcome?,
        ended: @escaping @MainActor (OperationOutcome, OperationDialogs.GivenUp) -> Void = { _, _ in },
        endNote: (@MainActor (OperationOutcome) -> String?)? = nil,
        opening: (@MainActor (OperationOutcome) async -> ArchiveOpening)? = nil
    ) {
        // The app quits: nothing new starts. The hand-off of a reception is no new job: it places files that have
        // arrived already, which would be lost otherwise.
        guard kind == .transfer(.receive) || !services.quitGate.isClosed else {
            beep()
            return
        }
        let dialogs = OperationDialogs(window: dialogWindow, kind: kind, queue: services.dialogs)
        lastDialogs = dialogs
        let queue = services.dialogs
        let center = services.operations
        let elsewhere = showElsewhere
        queue.runStarted()
        // Immediate: the job exists in the turn of the key press, so a ⌘Z right after it finds it.
        Task.immediate { @MainActor [weak self] in
            defer { queue.endShown() }
            guard let outcome = await queue.run(dialogs, { await start(center, dialogs) }) else {
                // Nothing to take back: no message, the one on screen stays.
                self?.beep()
                return
            }
            // What goes to the default program is settled first: the message must say what really happens.
            let plan = await opening?(outcome)
            var end = JobEnd(kind, requested: requested, outcome: outcome, lies: endNote?(outcome), opening: plan)
            if let note {
                end.status = [end.status, note].compactMap { $0 }.joined(separator: " ")
                // A note names what did not arrive or where it lies.
                end.stays = true
            }
            guard let self else {
                if let status = end.status { elsewhere?(status, end.stays) }
                if let sheet = end.sheet { queue.show(sheet, window: { nil }) { _ in } }
                ended(outcome, dialogs.givenUp)
                return
            }
            self.showEnd(end)
            ended(outcome, dialogs.givenUp)
            if case .undo = kind {
                // What came back, here if this window shows its folder (or, searching, lies below it); other windows
                // only reload.
                let folder = self.model.folder
                let searching = self.model.searchState != nil
                let shown = outcome.placed.filter {
                    searching ? FileItem.key(of: $0, below: folder) != nil : $0.deletingLastPathComponent().isSamePlace(as: folder)
                }
                if !shown.isEmpty { self.select(shown, in: self.model.folder) }
            }
        }
    }

    /// The message on this window's status bar (another window's once this one is closed), the sheet on this one.
    func showEnd(_ end: JobEnd) {
        if let status = end.status {
            if isClosed {
                showElsewhere?(status, end.stays)
            } else {
                list.statusBar.showMessage(status, staysUntilSeen: end.stays)
            }
        }
        if let sheet = end.sheet { services.dialogs.show(sheet, window: dialogWindow) { _ in } }
    }

    /// Selects the items now when the list shows them all, else with the load that brings them. Items that stay
    /// out of the list (a dot name while hidden files are off) are left out, so no wish waits for them. While
    /// searching, `urls` may lie anywhere below the start folder and are selected by their keys.
    func select(_ urls: [URL], in folder: URL) {
        guard isShowing(folder) else { return }
        let keys: [String] = model.searchState == nil
            ? urls.map(\.lastPathComponent)
            : urls.compactMap { FileItem.key(of: $0, below: folder) }
        let shown = Set(keys.filter { key in
            model.showHidden || !key.split(separator: "/").contains { $0.hasPrefix(".") }
        })
        guard !shown.isEmpty else { return }
        if shown.isSubset(of: Set(list.items.map(\.key))) {
            list.showSelection(shown)
        } else {
            model.select(whenShown: shown)
        }
    }
}

/// The rows of one ⌘⌫ that count as leaving: until its job ends, or, when no job ever starts (a rename before it
/// failed), until nothing holds them any more.
final class TrashingRows: @unchecked Sendable {
    private var release: (@MainActor () -> Void)?

    init(_ release: @escaping @MainActor () -> Void) {
        self.release = release
    }

    @MainActor
    func end() {
        release?()
        release = nil
    }

    deinit {
        guard let release else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { release() } }
    }
}
