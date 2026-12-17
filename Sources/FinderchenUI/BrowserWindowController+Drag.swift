import AppKit
import FinderchenKit

extension BrowserWindowController {
    // MARK: - Drag and drop

    /// The list, the path bar and the sidebar ask the window's `DropCoordinator`.
    func wireDragging() {
        let update: (NSDraggingInfo, URL) -> NSDragOperation = { [weak self] info, target in
            self?.drops.update(info, target: target) ?? []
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
    }
}
