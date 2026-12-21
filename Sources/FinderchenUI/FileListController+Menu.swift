import AppKit
import FinderchenKit

/// The context menu and what Quick Look needs to know about the rows.
extension FileListController {
    /// The menu for a right click on `row` (-1 for empty space). A row outside the selection is
    /// selected first; a row inside leaves the selection alone, and the menu acts on all of it.
    func contextMenu(forRow row: Int) -> NSMenu {
        if row >= 0, row < items.count {
            if !table.isRowSelected(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
            return ContextMenu.menu(for: selectedItems, in: model.folder, actions: contextActions)
        }
        return ContextMenu.menu(for: [], in: model.folder, actions: contextActions)
    }

    /// The single selected item moves by `delta` rows, within the list.
    func moveSelection(by delta: Int) {
        guard table.selectedRowIndexes.count == 1, let row = table.selectedRowIndexes.first else { return }
        let target = min(max(row + delta, 0), items.count - 1)
        guard target != row, target >= 0 else { return }
        table.selectRowIndexes([target], byExtendingSelection: false)
        table.scrollRowToVisible(target)
    }

    /// The icon of the row of `key` on screen, or nil when that row is not visible.
    func iconFrameOnScreen(of key: String) -> NSRect? {
        guard let window = view.window, let row = items.firstIndex(where: { $0.key == key }) else { return nil }
        let visible = table.rows(in: table.visibleRect)
        guard NSLocationInRange(row, visible),
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NameCellView
        else { return nil }
        return window.convertToScreen(cell.convert(cell.iconRect, to: nil))
    }

    /// The icon from the cache, for the zoom of the panel; it never reads a file here.
    func iconImage(of item: FileItem) -> NSImage {
        icons.icon(for: item, in: model.folder, appearance: table.effectiveAppearance) { _ in }
    }
}
