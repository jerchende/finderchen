import AppKit
import FinderchenKit
import QuickLookUI

/// What the preview controller needs from the Quick Look panel; tests replace it. The panel is
/// shared by all windows, so who controls it is read from the panel itself, never remembered.
@MainActor
protocol PreviewPanel: AnyObject {
    var isVisible: Bool { get }
    /// The data source of the panel is `owner`.
    func isControlled(by owner: AnyObject) -> Bool
    /// Gives `owner` control of the panel and shows it.
    func present(for owner: PreviewController)
    func dismiss()
    /// The items changed.
    func reload()
    /// Clears data source and delegate wherever they are `owner` (and closes the panel if
    /// something was cleared). Never touches those of another window.
    func release(_ owner: AnyObject)
}

/// The shared Quick Look panel.
@MainActor
final class SystemPreviewPanel: PreviewPanel {
    private var existing: QLPreviewPanel? {
        QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil
    }

    var isVisible: Bool { existing?.isVisible ?? false }

    func isControlled(by owner: AnyObject) -> Bool {
        existing.map { $0.dataSource === owner } ?? false
    }

    func present(for owner: PreviewController) {
        let panel = QLPreviewPanel.shared()!
        // The responder chain would hand the panel over as well; doing it here covers a panel
        // that is already on screen for another window.
        panel.dataSource = owner
        panel.delegate = owner
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() { existing?.orderOut(nil) }
    func reload() { existing?.reloadData() }

    func release(_ owner: AnyObject) {
        guard let panel = existing else { return }
        var cleared = false
        if panel.dataSource === owner { panel.dataSource = nil; cleared = true }
        if panel.delegate === owner { panel.delegate = nil; cleared = true }
        if cleared { panel.orderOut(nil) }
    }
}

/// Quick Look for one browser window. The panel follows the selection of the list; the window
/// hands the panel over through the responder chain. Files are never touched here: the items only
/// hold paths, and a file that vanished is Quick Look's business.
@MainActor
final class PreviewController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    final class Item: NSObject, QLPreviewItem {
        let file: FileItem
        let url: URL

        init(file: FileItem, folder: URL) {
            self.file = file
            url = folder.appendingPathComponent(file.name, isDirectory: file.kind != .file)
        }

        var previewItemURL: URL! { url }
        var previewItemTitle: String! { file.displayName }
    }

    var panel: PreviewPanel
    /// The shown folder and the selected items.
    var selection: () -> (folder: URL, items: [FileItem]) = { (URL(fileURLWithPath: "/"), []) }
    /// The single selected item moves up (-1) or down (+1) in the list.
    var moveSelection: (Int) -> Void = { _ in }
    /// The icon of a row on screen, nil when the row is not visible.
    var iconFrame: (FileItem) -> NSRect? = { _ in nil }
    var iconImage: (FileItem) -> NSImage? = { _ in nil }

    private(set) var previewItems: [Item] = []

    init(panel: PreviewPanel? = nil) {
        self.panel = panel ?? SystemPreviewPanel()
        super.init()
    }

    var previewItemURLs: [URL] { previewItems.map(\.url) }
    /// The panel is on screen and this window controls it.
    var isOpen: Bool { panel.isVisible && panel.isControlled(by: self) }
    /// The window takes the panel only while something is selected.
    var acceptsControl: Bool { !selection().items.isEmpty }

    // MARK: - Opening and following

    /// Space and ⌘Y: opens the panel for the selection, or closes it. Without a selection nothing
    /// happens.
    func toggle() {
        if isOpen {
            panel.dismiss()
            return
        }
        rebuild()
        if !previewItems.isEmpty { panel.present(for: self) }
    }

    /// Shows exactly these items (a context menu's). Later changes of the selection are followed
    /// again.
    func show(_ items: [FileItem], in folder: URL) {
        guard !items.isEmpty else { return }
        previewItems = items.map { Item(file: $0, folder: folder) }
        if isOpen { panel.reload() } else { panel.present(for: self) }
    }

    /// The selection or the folder of the window changed. Only the window that controls the
    /// panel reloads or closes it.
    func selectionChanged() {
        guard isOpen else { return }
        guard rebuild() else { return }
        if previewItems.isEmpty { panel.dismiss() } else { panel.reload() }
    }

    /// The window goes away: the panel lets go of it, and closes if it was this window's.
    func windowWillClose() {
        panel.release(self)
        previewItems = []
    }

    /// The panel takes this window as its controller.
    func begin(_ quickLook: QLPreviewPanel) {
        _ = rebuild()
        quickLook.dataSource = self
        quickLook.delegate = self
    }

    func end(_ quickLook: QLPreviewPanel) {
        panel.release(self)
    }

    /// Rebuilds the items from the selection; false when they stayed the same.
    @discardableResult
    private func rebuild() -> Bool {
        let current = selection()
        let next = current.items.map { Item(file: $0, folder: current.folder) }
        let same = next.map(\.url) == previewItems.map(\.url) && next.map(\.file) == previewItems.map(\.file)
        if !same { previewItems = next }
        return !same
    }

    // MARK: - Data source

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewItems.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewItems.indices.contains(index) ? previewItems[index] : nil }
    }

    // MARK: - Delegate

    /// Space and ⌘Y close the panel while it is the key window. With one selected item the arrows
    /// move the selection of the list and the preview follows; with several the panel pages.
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        MainActor.assumeIsolated { handle(event) }
    }

    func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.keyCode {
        case 49 where modifiers.isEmpty:
            panel.dismiss()
            return true
        case 16 where modifiers == .command:
            panel.dismiss()
            return true
        case 125 where modifiers.isEmpty && previewItems.count == 1:
            moveSelection(1)
            return true
        case 126 where modifiers.isEmpty && previewItems.count == 1:
            moveSelection(-1)
            return true
        default:
            return false
        }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        MainActor.assumeIsolated { (item as? Item).map(sourceFrame(for:)) ?? .zero }
    }

    func sourceFrame(for item: Item) -> NSRect {
        iconFrame(item.file) ?? .zero
    }

    nonisolated func previewPanel(
        _ panel: QLPreviewPanel!, transitionImageFor item: (any QLPreviewItem)!, contentRect: UnsafeMutablePointer<NSRect>!
    ) -> Any! {
        MainActor.assumeIsolated { (item as? Item).flatMap { iconImage($0.file) } }
    }
}
