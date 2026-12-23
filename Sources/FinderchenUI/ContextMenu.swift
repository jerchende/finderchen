import AppKit
import FinderchenKit
import UniformTypeIdentifiers

/// The context menu of the file list. It only holds what works in this stage. Every entry is
/// bound to the folder and the items the menu was built for, so a list that changes while the
/// menu is open does not change what the entries do.
enum ContextMenu {
    struct Actions {
        var open: (URL, [FileItem]) -> Void = { _, _ in }
        /// Without them the menu has no "Öffnen mit" and no "Immer öffnen mit".
        var openWith: ((URL, [FileItem], OpenWithMenu.Choice) -> Void)?
        /// Looks up the applications for the types in the background and delivers them on the main thread.
        var loadApps: (([UTType], @escaping @MainActor (AppChoices) -> Void) -> Void)?
        /// The icons of these applications, in their order, read in the background and delivered on the main thread.
        var loadIcons: (([URL], @escaping @MainActor ([NSImage]) -> Void) -> Void)?
        var openInNewWindow: (URL, [FileItem]) -> Void = { _, _ in }
        var showPackage: (URL, [FileItem]) -> Void = { _, _ in }
        /// Without it the menu has no "Im Ordner zeigen"; the window has it only while searching.
        var showInFolder: ((URL, [FileItem]) -> Void)?
        var preview: (URL, [FileItem]) -> Void = { _, _ in }
        var copyPath: (URL, [FileItem]) -> Void = { _, _ in }
        /// Without it the menu has no "Umbenennen".
        var rename: ((URL, [FileItem]) -> Void)?
        /// Without them the menu has no "In den Papierkorb" and no "Neuer Ordner".
        var trash: ((URL, [FileItem]) -> Void)?
        var newFolder: ((URL, [FileItem]) -> Void)?
        /// Without them the menu has no "Kopieren", "Ausschneiden" and "Einfügen".
        var copy: ((URL, [FileItem]) -> Void)?
        var cut: ((URL, [FileItem]) -> Void)?
        /// Pastes into the folder the window shows, whatever the menu was built for.
        var paste: ((URL, [FileItem]) -> Void)?
        /// Without them the menu has no "Als ZIP packen" and no "Entpacken".
        var pack: ((URL, [FileItem]) -> Void)?
        var unpack: ((URL, [FileItem]) -> Void)?
        /// Whether the chosen items can go into one archive (while searching: they lie in one folder).
        var canPack: ([FileItem]) -> Bool = { _ in true }
        /// The same rule as in the main menu: whether commands that change files are on.
        var canChangeFiles: () -> Bool = { true }
        /// The same rule as in the main menu: whether "Neuer Ordner" is on.
        var canNewFolder: () -> Bool = { true }
        /// The same rule as in the main menu: whether "Einfügen" is on.
        var canPaste: () -> Bool = { true }
    }

    /// No items stands for empty space: only the path of the shown folder can be copied.
    @MainActor
    static func menu(
        for items: [FileItem], in folder: URL = URL(fileURLWithPath: "/", isDirectory: true), actions: Actions = Actions()
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        @discardableResult
        func add(_ title: String, _ run: @escaping (URL, [FileItem]) -> Void) -> NSMenuItem {
            let item = ActionItem(title) { run(folder, items) }
            menu.addItem(item)
            return item
        }
        let canChange = actions.canChangeFiles()
        let hasClipboard = actions.copy != nil && actions.cut != nil && actions.paste != nil
        func addPaste() {
            if let paste = actions.paste { add(Strings.paste, paste).isEnabled = actions.canPaste() }
        }
        if !items.isEmpty {
            add(Strings.open, actions.open)
            OpenWithMenu.add(to: menu, for: items, in: folder, actions: actions)
            if items.count == 1 {
                switch items[0].kind {
                case .folder: add(Strings.openInNewWindow, actions.openInNewWindow)
                case .package: add(Strings.showPackageContents, actions.showPackage)
                case .file: break
                }
                if let showInFolder = actions.showInFolder { add(Strings.showInFolder, showInFolder) }
            }
            menu.addItem(.separator())
            add(Strings.preview, actions.preview)
            if items.count == 1, let rename = actions.rename { add(Strings.rename, rename) }
        }
        guard !items.isEmpty else {
            addPaste()
            if let newFolder = actions.newFolder { add(Strings.newFolder, newFolder).isEnabled = canChange && actions.canNewFolder() }
            add(Strings.copyPath, actions.copyPath)
            return menu
        }
        if hasClipboard, let copy = actions.copy, let cut = actions.cut {
            menu.addItem(.separator())
            add(Strings.copy, copy)
            add(Strings.cut, cut)
            addPaste()
        }
        add(Strings.copyPath, actions.copyPath)
        // Decided by the rows alone: no file is looked at while the menu opens.
        if let pack = actions.pack { add(Strings.packAsZip, pack).isEnabled = canChange && actions.canPack(items) }
        if let unpack = actions.unpack, items.allSatisfy(\.isZipFile) {
            add(Strings.unpack, unpack).isEnabled = canChange
        }
        if let trash = actions.trash {
            menu.addItem(.separator())
            add(Strings.moveToTrash, trash).isEnabled = canChange
        }
        if let newFolder = actions.newFolder {
            menu.addItem(.separator())
            add(Strings.newFolder, newFolder).isEnabled = canChange && actions.canNewFolder()
        }
        return menu
    }

    /// Absolute POSIX paths, one per line in list order, without a trailing newline or slash; the
    /// folder itself without items. Built from the keys (a hit lies below `folder`): no file access.
    static func pathText(for items: [FileItem], in folder: URL) -> String {
        guard !items.isEmpty else { return folder.standardizedFileURL.path }
        return items.map { $0.path(in: folder) }.joined(separator: "\n")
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
    @MainActor static var beep: () -> Void = { Sound.beep() }

    @MainActor
    static func ask(count: Int, on window: NSWindow?, proceed: @escaping () -> Void) {
        ask(count: count, on: window) { yes in if yes { proceed() } }
    }

    /// The same question, answered with yes or no; without a window the answer is no, and the user hears it.
    @MainActor
    static func ask(count: Int, on window: NSWindow?, answer: @escaping (Bool) -> Void) {
        let alert = alert(count: count)
        guard let window else {
            beep()
            answer(false)
            return
        }
        alert.beginSheetModal(for: window) { response in answer(response == .alertFirstButtonReturn) }
    }
}

/// Something that would start code its row does not show.
struct DisguisedItem: Equatable {
    let url: URL
    let disguise: LaunchCheck.Disguise
}

enum DisguiseConfirmation {
    /// "Abbrechen" comes first and gets Escape from the system; Return does not start anything.
    static func alert(_ items: [DisguisedItem]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Strings.disguisedTitle(items)
        alert.informativeText = Strings.disguisedText(items)
        alert.addButton(withTitle: Strings.cancel)
        alert.addButton(withTitle: Strings.openAnyway)
        return alert
    }

    /// Without a window nothing opens, but the user hears that it did not.
    @MainActor
    static func ask(_ items: [DisguisedItem], on window: NSWindow?, proceed: @escaping () -> Void) {
        guard let window else { return OpenConfirmation.beep() }
        alert(items).beginSheetModal(for: window) { if $0 == .alertSecondButtonReturn { proceed() } }
    }
}
