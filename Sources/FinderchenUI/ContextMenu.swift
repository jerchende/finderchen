import AppKit
import FinderchenKit

/// The context menu of the file list. It only holds what works in this stage. Every entry is
/// bound to the folder and the items the menu was built for, so a list that changes while the
/// menu is open does not change what the entries do.
enum ContextMenu {
    struct Actions {
        var open: (URL, [FileItem]) -> Void = { _, _ in }
        var openInNewWindow: (URL, [FileItem]) -> Void = { _, _ in }
        var showPackage: (URL, [FileItem]) -> Void = { _, _ in }
        var preview: (URL, [FileItem]) -> Void = { _, _ in }
        var copyPath: (URL, [FileItem]) -> Void = { _, _ in }
        /// Without it the menu has no "Umbenennen".
        var rename: ((URL, [FileItem]) -> Void)?
    }

    /// No items stands for empty space: only the path of the shown folder can be copied.
    static func menu(
        for items: [FileItem], in folder: URL = URL(fileURLWithPath: "/", isDirectory: true), actions: Actions = Actions()
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ run: @escaping (URL, [FileItem]) -> Void) {
            menu.addItem(ActionItem(title) { run(folder, items) })
        }
        if !items.isEmpty {
            add(Strings.open, actions.open)
            if items.count == 1 {
                switch items[0].kind {
                case .folder: add(Strings.openInNewWindow, actions.openInNewWindow)
                case .package: add(Strings.showPackageContents, actions.showPackage)
                case .file: break
                }
            }
            menu.addItem(.separator())
            add(Strings.preview, actions.preview)
            if items.count == 1, let rename = actions.rename { add(Strings.rename, rename) }
        }
        add(Strings.copyPath, actions.copyPath)
        return menu
    }

    /// Absolute POSIX paths, one per line in list order, without a trailing newline or slash; the
    /// folder itself without items. Built from the names: no file access.
    static func pathText(for items: [FileItem], in folder: URL) -> String {
        let base = folder.standardizedFileURL.path
        guard !items.isEmpty else { return base }
        let prefix = base == "/" ? "/" : base + "/"
        return items.map { prefix + $0.name }.joined(separator: "\n")
    }
}

/// The question before many items open at once.
enum OpenConfirmation {
    static func alert(count: Int) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = Strings.confirmOpen(count)
        alert.addButton(withTitle: Strings.open)
        alert.addButton(withTitle: Strings.cancel)
        return alert
    }

    /// Without a window nothing opens, but the user hears that it did not.
    @MainActor static var beep: () -> Void = { NSSound.beep() }

    @MainActor
    static func ask(count: Int, on window: NSWindow?, proceed: @escaping () -> Void) {
        let alert = alert(count: count)
        guard let window else {
            beep()
            return
        }
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { proceed() }
        }
    }
}
