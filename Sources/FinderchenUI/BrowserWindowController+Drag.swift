import AppKit
import FinderchenKit

extension BrowserWindowController {
    // MARK: - Drag and drop

    /// The list, the path bar and the sidebar ask the window's `DropCoordinator`; the list drags its rows out.
    func wireDragging() {
        let update: (NSDraggingInfo, URL) -> NSDragOperation = { [weak self] info, target in
            guard let self else { return [] }
            // The folder on screen takes nothing while another one opens or the list shows an error.
            guard self.canChangeFiles(in: target) else {
                self.drops.withdraw(info)
                return []
            }
            return self.drops.update(info, target: target)
        }
        let withdraw: (NSDraggingInfo) -> Void = { [weak self] info in self?.drops.withdraw(info) }
        let drop: (NSDraggingInfo, URL) -> Bool = { [weak self] info, target in
            guard let self else { return false }
            return self.drops.perform(info, target: target, from: self)
        }
        list.onDropUpdate = update
        list.onDropWithdraw = withdraw
        list.onDrop = drop
        pathBar.onDropUpdate = update
        pathBar.onDropWithdraw = withdraw
        pathBar.onDrop = drop
        sidebar.onDropUpdate = update
        sidebar.onDropWithdraw = withdraw
        sidebar.onDrop = drop
        list.dragURL = { [weak self] item, folder in self?.dragURL(of: item, in: folder) }
        list.trashAfterDrag = { [weak self] items, folder in
            guard let self else { return nil }
            // Holds the window until the drag ends: the Trash in the Dock gets the items also when the window closes
            // or shows another folder meanwhile.
            return { [self] in self.trash(items, in: folder, fromDrag: true) }
        }
    }

    /// The address a row is dragged with: nil while its rename is not answered, the new name when it was renamed a
    /// moment ago and the list does not show that yet.
    func dragURL(of item: FileItem, in folder: URL) -> URL? {
        func covers(_ session: RenameSession) -> Bool {
            guard session.phase != .ended, session.folder.isSamePlace(as: folder) else { return false }
            if item.fileID == 0 || session.item.fileID == 0 { return session.item.name == item.name }
            return session.item.fileID == item.fileID
        }
        var name = item.name
        if let session = allRenames.first(where: covers) {
            guard let settled = session.settledName else { return nil }
            name = settled
        } else if item.fileID != 0, let known = recentRenames[item.fileID], known.old == item.name {
            name = known.new
        }
        return folder.appendingPathComponent(name, isDirectory: item.kind != .file)
    }
}
