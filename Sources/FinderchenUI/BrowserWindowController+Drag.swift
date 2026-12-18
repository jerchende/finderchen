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
        drops.reachableTargets = { [weak self] in
            guard let self else { return [] }
            // The folder shown, then the few rows of the sidebar and the path bar, then the rows in sight from
            // the pointer outwards: in a tall window the rows alone would use up the cap.
            return (self.list.shownDropTarget.map { [$0] } ?? []) + self.sidebar.dropTargets + self.pathBar.dropTargets
                + self.list.rowDropTargets
        }
        list.onVisibleRowsChange = { [weak self] in self?.drops.targetsChanged() }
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
        guard let name = currentName(of: item, in: folder) else { return nil }
        return folder.appendingPathComponent(name, isDirectory: item.kind != .file)
    }
}
