import AppKit
import FinderchenKit
import QuickLookUI

/// What the preview controller needs from the Quick Look panel; tests replace it.
@MainActor
protocol PreviewPanel: AnyObject {
    /// The panel is on screen and shows what this window gave it.
    var isOpen: Bool { get }
    func present()
    func dismiss()
    /// The items changed.
    func reload()
    /// Lets go of the data source and delegate if they are `owner`.
    func release(_ owner: AnyObject)
}

/// The shared Quick Look panel. It is not touched before something was shown, so the framework
/// does no work for windows that never preview anything.
@MainActor
final class SystemPreviewPanel: PreviewPanel {
    private var wasShown = false

    var isOpen: Bool {
        guard wasShown else { return false }
        return QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    func present() {
        wasShown = true
        QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        if wasShown, QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared().orderOut(nil) }
    }

    func reload() {
        if wasShown, QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared().reloadData() }
    }

    func release(_ owner: AnyObject) {
        guard wasShown, QLPreviewPanel.sharedPreviewPanelExists() else { return }
        let panel = QLPreviewPanel.shared()!
        if panel.dataSource === owner { panel.dataSource = nil }
        if panel.delegate === owner { panel.delegate = nil }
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
    var isOpen: Bool { panel.isOpen }
    /// The window takes the panel only while something is selected.
    var acceptsControl: Bool { !selection().items.isEmpty }

    // MARK: - Opening and following

    /// Space and ⌘Y: opens the panel, or closes it. Without a selection nothing happens.
    func toggle() {
        if panel.isOpen {
            panel.dismiss()
            return
        }
        guard rebuild(), !previewItems.isEmpty else { return }
        panel.present()
    }

    /// The selection or the folder of the window changed.
    func selectionChanged() {
        guard panel.isOpen else { return }
        guard rebuild() else { return }
        if previewItems.isEmpty { panel.dismiss() } else { panel.reload() }
    }

    /// The window goes away: the panel closes and keeps no reference to it.
    func windowWillClose() {
        panel.dismiss()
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
        if quickLook.dataSource === self { quickLook.dataSource = nil }
        if quickLook.delegate === self { quickLook.delegate = nil }
    }

    /// Rebuilds the items from the selection; false when they stayed the same.
    @discardableResult
    private func rebuild() -> Bool {
        let current = selection()
        let next = current.items.map { Item(file: $0, folder: current.folder) }
        if next.map(\.url) == previewItems.map(\.url), next.map(\.file) == previewItems.map(\.file) { return false }
        previewItems = next
        return true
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
