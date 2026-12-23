import AppKit
import FinderchenKit

extension BrowserWindowController {
    // MARK: - Opening

    /// One folder opens here (or in a new window), several in new windows; files go to the opener.
    /// More than `openLimit` items ask first. `folder` is the folder the items belong to, when
    /// that is not the one shown any more (a menu that was built earlier).
    func open(_ items: [FileItem], newWindow: Bool, in folder: URL? = nil) {
        // Something that is being renamed opens once the rename is answered, under the name it then has.
        afterRenames(of: items, in: folder ?? model.folder) { [weak self] items in self?.openNow(items, newWindow: newWindow, in: folder) }
    }

    private func openNow(_ items: [FileItem], newWindow: Bool, in folder: URL?) {
        let base = folder ?? model.folder
        confirmingMany(items.count) { [weak self] in self?.perform(items, newWindow: newWindow, in: base) }
    }

    /// Runs `proceed` at once, or for more than `openLimit` items once the user has said yes.
    func confirmingMany(_ count: Int, proceed: @escaping () -> Void) {
        guard count > Self.openLimit else {
            proceed()
            return
        }
        if let confirmOpening {
            confirmOpening(count, proceed)
        } else {
            OpenConfirmation.ask(count: count, on: window, proceed: proceed)
        }
    }

    private func perform(_ items: [FileItem], newWindow: Bool, in base: URL) {
        // A folder is shown, also through a link: the slash makes the window show what the link leads to. It only
        // reads there. Everything else goes to its app by its own address.
        func shown(_ folder: FileItem) -> URL { folder.url(in: base, followingLink: true) }
        let folders = items.filter { $0.kind == .folder }
        if folders.count == 1, items.count == 1, !newWindow {
            go(to: shown(folders[0]))
            return
        }
        for folder in folders { requestNewWindow(shown(folder)) }
        openFiles(items.filter { $0.kind != .folder }.map { $0.url(in: base) })
    }

    /// Opens files and packages; asks first about those that would start code their rows do not show. The others do not
    /// wait for the answer, and open also when the window is closed meanwhile.
    private func openFiles(_ files: [URL]) {
        guard !files.isEmpty else { return }
        services.launchCheck(files) { [weak self, services] found in
            var disguised: [DisguisedItem] = []
            for (file, disguise) in zip(files, found) {
                if let disguise { disguised.append(DisguisedItem(url: file, disguise: disguise)) } else { services.opener(file) }
            }
            guard !disguised.isEmpty else { return }
            let proceed = { for item in disguised { services.opener(item.url) } }
            if let confirm = self?.confirmDisguised {
                confirm(disguised, proceed)
            } else {
                DisguiseConfirmation.ask(disguised, on: self?.window, proceed: proceed)
            }
        }
    }

    /// The entries of the context menu of the list.
    func contextActions() -> ContextMenu.Actions {
        var actions = ContextMenu.Actions()
        actions.open = { [weak self] folder, items in self?.open(items, newWindow: false, in: folder) }
        addOpenWith(to: &actions)
        actions.openInNewWindow = { [weak self] folder, items in self?.open(items, newWindow: true, in: folder) }
        actions.showPackage = { [weak self] folder, items in
            guard let item = items.first else { return }
            self?.go(to: item.url(in: folder, followingLink: true))
        }
        actions.rename = { [weak self] folder, items in self?.renameFromMenu(items, in: folder) }
        actions.preview = { [weak self] folder, items in
            self?.userActed()
            self?.afterRenames(of: items, in: folder) { items in
                // The window has to be key and main, or the system hands the panel to another window.
                if let self { (self.bringToFront ?? { self.window?.makeKeyAndOrderFront(nil) })() }
                self?.preview.show(items, in: folder)
            }
        }
        actions.copyPath = { [weak self] folder, items in self?.copyText(ContextMenu.pathText(for: items, in: folder)) }
        actions.copy = { [weak self] folder, items in self?.copyToClipboard(items, in: folder, cut: false) }
        actions.cut = { [weak self] folder, items in self?.copyToClipboard(items, in: folder, cut: true) }
        actions.paste = { [weak self] _, _ in self?.pasteFiles(moving: false) }
        actions.canPaste = { [weak self] in self?.canPasteFiles ?? false }
        actions.trash = { [weak self] folder, items in self?.trashFromMenu(items, in: folder) }
        actions.newFolder = { [weak self] folder, _ in self?.newFolderFromMenu(in: folder) }
        actions.canNewFolder = { [weak self] in self?.canCreateFolder ?? false }
        actions.canChangeFiles = { [weak self] in self?.canChangeFiles ?? false }
        actions.pack = { [weak self] folder, items in self?.pack(items, in: folder) }
        actions.unpack = { [weak self] folder, items in self?.unpack(items, in: folder) }
        actions.canPack = { [weak self] items in self?.lieInOneFolder(items) ?? false }
        return actions
    }

    /// "Pfad kopieren" of a path bar segment: the path of that folder.
    func copyPathText(of folder: URL) {
        copyText(ContextMenu.pathText(for: [], in: folder))
    }

    private func copyText(_ text: String) {
        services.clipboard.copyText(text)
    }

    // MARK: - Eject

    /// The ejectable volume the shown folder lies on.
    private var ejectableVolume: Volume? {
        sidebarSource.volume(containing: model.folder).flatMap { $0.isEjectable && !sidebarSource.isEjecting($0) ? $0 : nil }
    }

    func eject(_ volume: Volume) {
        guard !sidebarSource.isEjecting(volume) else { return }
        list.statusBar.clearMessage()
        let source = sidebarSource
        Task { @MainActor [weak self] in
            guard let outcome = await source.eject(volume), let self, !self.isClosed else { return }
            self.finishEject(outcome, volume: volume)
        }
    }

    private func finishEject(_ outcome: SidebarSource.EjectOutcome, volume: Volume) {
        switch outcome {
        case let .ejected(names, isNetwork, isDiskImage):
            list.statusBar.showMessage(Strings.ejected(names, isNetwork: isNetwork, isDiskImage: isDiskImage))
        case let .failed(error):
            let text = Strings.ejectFailure(error)
            presentFailure(title: text.title, detail: text.detail)
        case .stillInUse:
            presentFailure(title: Strings.ejectBlockedByWindow(volume.name), detail: nil)
        case let .busy(name, use):
            presentFailure(title: Strings.volumeInUse(name, by: use), detail: nil)
        }
    }

    private func presentFailure(title: String, detail: String?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        if let detail { alert.informativeText = detail }
        alert.addButton(withTitle: Strings.ok)
        if let presentSheet {
            presentSheet(alert)
        } else if let window {
            alert.beginSheetModal(for: window)
        }
    }

    // MARK: - Sorting and view settings

    func headerClicked(_ key: FinderchenKit.SortOrder.Key) {
        // While another folder is opening, the header belongs to rows that are about to go.
        guard model.requestedFolder.isSamePlace(as: model.folder) else { return }
        let order = model.sort.toggled(key)
        if model.searchState != nil {
            // The order of the hits: neither remembered for the start folder nor told to other windows. The folder
            // shows its own order again when the search ends.
            model.sort = order
            list.refreshSortIndicator()
            return
        }
        let folder = model.folder
        services.sorts.value.set(order, for: folder)
        model.sort = order
        list.refreshSortIndicator()
        onSortChange?(self, folder)
    }

    /// Another window changed the order of the folder shown here.
    func syncSort(of folder: URL) {
        guard model.requestedFolder.isSamePlace(as: folder), model.folder.isSamePlace(as: folder) else { return }
        // The hits have their own order; the folder takes the stored one when the search ends.
        guard model.searchState == nil else { return }
        let order = services.sorts.value.order(for: folder)
        guard order != model.sort else { return }
        model.sort = order
        list.refreshSortIndicator()
    }

    func applyViewSettings() {
        model.showHidden = services.view.value.showHidden
    }

    // MARK: - Menu actions

    @objc func newBrowserWindow(_ sender: Any?) {
        requestNewWindow(model.folder)
    }

    @objc func openSelection(_ sender: Any?) {
        let items = list.selectedItems
        if !items.isEmpty { open(items, newWindow: false) }
    }

    @objc func copyPath(_ sender: Any?) {
        copyText(ContextMenu.pathText(for: list.selectedItems, in: model.folder))
    }

    @objc func togglePreview(_ sender: Any?) {
        let selected = list.selectedItems
        userActed()
        afterRenames(of: selected, in: model.folder) { [weak self] _ in self?.preview.toggle() }
    }

    @objc func toggleHiddenFiles(_ sender: Any?) {
        services.view.value.showHidden.toggle()
        applyViewSettings()
        onViewSettingsChange?()
    }

    @objc func ejectVolume(_ sender: Any?) {
        if let volume = ejectableVolume { eject(volume) }
    }

    @objc func reloadFolder(_ sender: Any?) {
        reload()
    }

    @objc func goBack(_ sender: Any?) { step(.back) }
    @objc func goForward(_ sender: Any?) { step(.forward) }

    @objc func goToEnclosingFolder(_ sender: Any?) {
        // One hit chosen: ⌘↑ shows its folder ("Im Ordner zeigen" has no key of its own, so the key is not taken twice).
        if model.searchState != nil, list.selectedItems.count == 1 {
            showInFolder(sender)
            return
        }
        let folder = model.folder
        guard folder.standardizedFileURL.path != "/" else { return }
        go(to: folder.deletingLastPathComponent(), select: [folder.lastPathComponent])
    }

    @objc func enterPath(_ sender: Any?) {
        guard renameSession?.phase ?? .editing == .editing else { return }
        pathBar.beginEditing(text: model.requestedFolder.standardizedFileURL.path)
    }

    /// Keys that move or edit in a text keep to the text while a text has the focus (the field of a rename, the path
    /// field, the filter): the arrows with Command or Option. One check for the whole menu; the keys of the
    /// other commands (⌘[, ⌘], ⌘R, ⇧⌘., ⌘N, ⌘W, ⌘Q) do not collide with anything in a text.
    private func belongsToText(_ item: NSMenuItem) -> Bool {
        // The commands on files never take what a text has: copy, cut and paste go to the text before they get here,
        // the move command has no meaning in it.
        if isFileCommand(item.action), textHasFocus { return true }
        guard window?.firstResponder is NSText, let key = item.keyEquivalent.unicodeScalars.first else { return false }
        // The search field is the one text that gives ⌘↑ up: it acts as in the list (up, or a chosen hit's folder).
        if item.action == #selector(BrowserActions.goToEnclosingFolder(_:)), let editor = pathBar.searchField.currentEditor(),
            window?.firstResponder === editor
        {
            return false
        }
        let arrows = [NSUpArrowFunctionKey, NSDownArrowFunctionKey, NSLeftArrowFunctionKey, NSRightArrowFunctionKey]
        return arrows.contains { Int(key.value) == $0 }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if belongsToText(item) { return false }
        switch item.action {
        case #selector(BrowserActions.goBack(_:)): return history.canGoBack
        case #selector(BrowserActions.goForward(_:)): return history.canGoForward
        // In the path field Command+Up and Command+Down move the cursor.
        case #selector(BrowserActions.goToEnclosingFolder(_:)): return !pathBar.isEditing && model.folder.standardizedFileURL.path != "/"
        case #selector(BrowserActions.openSelection(_:)): return !pathBar.isEditing && !list.selectedItems.isEmpty
        case #selector(BrowserActions.renameSelection(_:)): return canRename
        case #selector(BrowserActions.enterPath(_:)): return renameSession?.phase ?? .editing == .editing
        case #selector(BrowserActions.togglePreview(_:)): return preview.isOpen || !list.selectedItems.isEmpty
        case #selector(BrowserActions.ejectVolume(_:)):
            // Only the volumes the sidebar already knows are looked at: no file access here.
            let volume = ejectableVolume
            item.title = volume.map { Strings.ejectNamed($0.name) } ?? Strings.eject
            return volume != nil
        case #selector(BrowserActions.newFolder(_:)): return canCreateFolder
        case #selector(BrowserActions.find(_:)): return !pathBar.isEditing && renameSession == nil
        case #selector(BrowserActions.showInFolder(_:)):
            return model.searchState != nil && list.selectedItems.count == 1 && !pathBar.isEditing
        // In a text ⌘⌫ and ⌘Z belong to the text; the actions hand them on.
        case #selector(BrowserActions.moveToTrash(_:)):
            return window?.firstResponder is NSTextView || (canChangeFiles && !list.selectedItems.isEmpty)
        case #selector(BrowserActions.packSelection(_:)): return canPack(list.selectedItems)
        case #selector(BrowserActions.unpackSelection(_:)): return canUnpack(list.selectedItems)
        case #selector(BrowserActions.undoOperation(_:)): return validateUndo(item)
        // They change no file and need no folder: they act on what is on screen, while another folder opens too.
        case #selector(NSText.copy(_:)), #selector(NSText.cut(_:)): return !list.selectedItems.isEmpty
        case #selector(NSText.paste(_:)), #selector(BrowserActions.moveItemsHere(_:)): return canPasteFiles
        case #selector(BrowserActions.toggleHiddenFiles(_:)):
            item.state = services.view.value.showHidden ? .on : .off
            return true
        default: return true
        }
    }
}
