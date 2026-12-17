import AppKit
import FinderchenKit

extension BrowserWindowController {
    // MARK: - Opening

    /// One folder opens here (or in a new window), several in new windows; files go to the opener.
    /// More than `openLimit` items ask first. `folder` is the folder the items belong to, when
    /// that is not the one shown any more (a menu that was built earlier).
    func open(_ items: [FileItem], newWindow: Bool, in folder: URL? = nil) {
        guard settleRename(for: items) else { return }
        let base = folder ?? model.folder
        guard items.count > Self.openLimit else {
            perform(items, newWindow: newWindow, in: base)
            return
        }
        let proceed = { [weak self] in self?.perform(items, newWindow: newWindow, in: base) }
        if let confirmOpening {
            confirmOpening(items.count) { proceed() }
        } else {
            OpenConfirmation.ask(count: items.count, on: window) { proceed() }
        }
    }

    private func perform(_ items: [FileItem], newWindow: Bool, in base: URL) {
        func url(_ item: FileItem) -> URL { base.appendingPathComponent(item.name, isDirectory: item.kind == .folder) }
        let folders = items.filter { $0.kind == .folder }
        if folders.count == 1, items.count == 1, !newWindow {
            go(to: url(folders[0]))
            return
        }
        for folder in folders { requestNewWindow(url(folder)) }
        for item in items where item.kind != .folder { services.opener(url(item)) }
    }

    /// The entries of the context menu of the list.
    func contextActions() -> ContextMenu.Actions {
        var actions = ContextMenu.Actions()
        actions.open = { [weak self] folder, items in self?.open(items, newWindow: false, in: folder) }
        actions.openInNewWindow = { [weak self] folder, items in self?.open(items, newWindow: true, in: folder) }
        actions.showPackage = { [weak self] folder, items in
            guard let item = items.first else { return }
            self?.go(to: folder.appendingPathComponent(item.name, isDirectory: true))
        }
        // `actions.rename` is not set: two tests of stage 1 pin the exact entries of this menu. Turning on
        // "Umbenennen" there is `actions.rename = { [weak self] folder, items in self?.renameFromMenu(items, in: folder) }`.
        actions.preview = { [weak self] folder, items in
            guard self?.settleRename(for: items) != false else { return }
            // The window has to be key and main, or the system hands the panel to another window.
            if let self { (self.bringToFront ?? { self.window?.makeKeyAndOrderFront(nil) })() }
            self?.preview.show(items, in: folder)
        }
        actions.copyPath = { [weak self] folder, items in self?.copy(ContextMenu.pathText(for: items, in: folder)) }
        return actions
    }

    private func copy(_ text: String) {
        services.pasteboard.clearContents()
        services.pasteboard.setString(text, forType: .string)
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
        let folder = model.folder
        services.sorts.value.set(order, for: folder)
        model.sort = order
        list.refreshSortIndicator()
        onSortChange?(self, folder)
    }

    /// Another window changed the order of the folder shown here.
    func syncSort(of folder: URL) {
        guard model.requestedFolder.isSamePlace(as: folder), model.folder.isSamePlace(as: folder) else { return }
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
        copy(ContextMenu.pathText(for: list.selectedItems, in: model.folder))
    }

    @objc func togglePreview(_ sender: Any?) {
        guard settleRename(for: list.selectedItems) else { return }
        preview.toggle()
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
        let folder = model.folder
        guard folder.standardizedFileURL.path != "/" else { return }
        go(to: folder.deletingLastPathComponent(), select: [folder.lastPathComponent])
    }

    @objc func enterPath(_ sender: Any?) {
        pathBar.beginEditing(text: model.requestedFolder.standardizedFileURL.path)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(BrowserActions.goBack(_:)): return history.canGoBack
        case #selector(BrowserActions.goForward(_:)): return history.canGoForward
        // In the path field Command+Up and Command+Down move the cursor.
        case #selector(BrowserActions.goToEnclosingFolder(_:)): return !pathBar.isEditing && model.folder.standardizedFileURL.path != "/"
        case #selector(BrowserActions.openSelection(_:)): return !pathBar.isEditing && !list.selectedItems.isEmpty
        case #selector(BrowserActions.renameSelection(_:)): return canRename
        case #selector(BrowserActions.togglePreview(_:)): return preview.isOpen || !list.selectedItems.isEmpty
        case #selector(BrowserActions.ejectVolume(_:)):
            // Only the volumes the sidebar already knows are looked at: no file access here.
            let volume = ejectableVolume
            item.title = volume.map { Strings.ejectNamed($0.name) } ?? Strings.eject
            return volume != nil
        case #selector(BrowserActions.toggleHiddenFiles(_:)):
            item.state = services.view.value.showHidden ? .on : .off
            return true
        default: return true
        }
    }
}
