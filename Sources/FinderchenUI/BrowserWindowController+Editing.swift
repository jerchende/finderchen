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
        session.report = renameReporter()
        session.renamed = { [weak self] name in self?.showWhereRenamedItemWent(name) }
        session.neighbor = { [weak self] item, next in self?.neighbor(of: item, next) }
        session.onEnd = { [weak self, weak session] in self?.renameEnded(session) }
        session.onDone = { [weak self, weak session] in
            guard let self, let session else { return }
            self.allRenames.removeAll { $0 === session }
        }
        allRenames.append(session)
        renameSession = session
    }

    private func renameEnded(_ session: RenameSession?) {
        guard let session else { return }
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
    private func renameReporter() -> (String) -> Void {
        let elsewhere = showElsewhere
        return { [weak self] text in
            if let self, !self.isClosed {
                self.list.statusBar.showMessage(text)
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
        let sessions = allRenames.filter { session in
            session.phase != .ended && items.contains { item in
                item.fileID == session.item.fileID && (item.fileID != 0 || item.name == session.item.name)
            }
        }
        var names: [UInt64: String] = [:]
        var waiting = sessions.count
        for session in sessions {
            session.whenAnswered { [weak self] name in
                if let name { names[session.item.fileID] = name }
                waiting -= 1
                guard waiting == 0 else { return }
                _ = self
                action(items.map { item in
                    guard let name = names[item.fileID], item.fileID != 0 else { return item }
                    var renamed = item
                    renamed.name = name
                    renamed.displayName = name
                    return renamed
                })
            }
        }
        renameSession?.commitAndDetach()
        if sessions.isEmpty { action(items) }
    }

    /// A folder was renamed or moved: the field of a window that follows goes with it.
    func renameFollows(from old: URL, to new: URL) {
        for session in allRenames where session.phase != .ended { session.folderMoved(from: old, to: new) }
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
