import AppKit
import FinderchenKit

/// One row of the chain Tab goes through, as it was when the first field opened.
struct RenameStop: Equatable {
    var name: String
    var fileID: UInt64

    func matches(_ item: FileItem) -> Bool { item.name == name && item.fileID == fileID }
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
    func beginRename(of item: FileItem, chain: [RenameStop]?) {
        if let open = renameSession {
            // Only one field per window: starting another commits the first. One that waits for an answer holds
            // the focus, so nothing starts then.
            guard open.phase == .editing else { return }
            open.commitAndDetach()
        }
        renameChain = chain ?? list.items.map { RenameStop(name: $0.name, fileID: $0.fileID) }
        // Selecting also scrolls the row into view.
        list.showSelection([item.name])
        let session = RenameSession(list: list, item: item, operations: services.operations)
        session.report = renameReporter(for: session)
        session.renamed = { [weak self, weak session] name in
            if let old = session?.committed { self?.recentRenames[old.fileID] = (old.name, name) }
            self?.showWhereRenamedItemWent(name)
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
        if case let .renamed(name) = session.ending,
            let index = renameChain?.firstIndex(where: { $0.matches(session.committed ?? session.item) }) {
            renameChain?[index].name = name
        }
        guard let target = session.advance, let row = currentRow(of: target) else {
            if renameSession == nil { renameChain = nil }
            return
        }
        beginRename(of: row, chain: renameChain)
    }

    /// The row as the list shows it now.
    private func currentRow(of item: FileItem) -> FileItem? {
        list.items.first { $0.name == item.name && $0.fileID == item.fileID }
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
                elsewhere?(text)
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

    /// Before something else acts on rows: a field that is open commits, and an action on the item that is being
    /// renamed waits for the answer and then acts on the item under its new name. If the rename fails, the action
    /// does not run and the failure is shown. An action on other rows runs at once.
    func afterRenames(of items: [FileItem], _ action: @escaping ([FileItem]) -> Void) {
        func covers(_ target: (fileID: UInt64, name: String), _ item: FileItem) -> Bool {
            if item.fileID == 0 || target.fileID == 0 { return item.name == target.name }
            return item.fileID == target.fileID
        }
        let sessions = allRenames.filter { session in
            session.phase != .ended && items.contains { covers((session.item.fileID, session.item.name), $0) }
        }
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
        let targets = sessions.map { (id: ObjectIdentifier($0), fileID: $0.item.fileID, name: $0.item.name) }
        let recent = recentRenames
        func fire() {
            guard !remaining.fired else { return }
            remaining.fired = true
            action(items.map { item in
                if let target = targets.first(where: { covers(($0.fileID, $0.name), item) }),
                    let name = names.byID[target.id] {
                    return item.renamed(to: name)
                }
                // Renamed a moment ago: the row the caller holds may still carry the old name.
                if item.fileID != 0, let known = recent[item.fileID], known.old == item.name {
                    return item.renamed(to: known.new)
                }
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

private extension FileItem {
    func renamed(to name: String) -> FileItem {
        var copy = self
        copy.name = name
        copy.displayName = name
        return copy
    }
}
