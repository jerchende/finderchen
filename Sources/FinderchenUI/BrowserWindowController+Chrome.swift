import AppKit
import FinderchenKit

extension BrowserWindowController {
    // MARK: - Chrome

    func refreshNavigationControls() {
        pathBar.canGoBack = history.canGoBack
        pathBar.canGoForward = history.canGoForward
    }

    func refreshPathBar(force: Bool = false) {
        sidebar.show(current: model.requestedFolder)
        let target = model.requestedFolder
        guard force || (pathBarFolder.map({ !$0.isSamePlace(as: target) }) ?? true) else { return }
        pathBarFolder = target
        let urls = PathSegments.folders(for: target)
        let known = services.names.names(for: urls, slot: nameSlots.bar) { [weak self] names in
            guard let self, let shown = self.pathBarFolder, shown.isSamePlace(as: target) else { return }
            self.pathBar.setSegments(Array(zip(urls, names)))
        }
        pathBar.setSegments(Array(zip(urls, known)))
    }

    /// The folder's name, and while searching the search with it.
    func updateTitle() {
        let shown = model.folder
        titleFolder = shown
        titledSearch = model.searchState?.text
        let known = services.names.names(for: [shown], slot: nameSlots.title) { [weak self] names in
            guard let self, let current = self.titleFolder, current.isSamePlace(as: shown) else { return }
            self.window?.title = self.titleText(for: names[0])
            self.list.startFolderName = names[0]
        }
        window?.title = titleText(for: known[0])
        // The "Ort" of a hit directly in the start folder names it as the title and the path bar do.
        list.startFolderName = known[0]
    }

    private func titleText(for folderName: String) -> String {
        model.searchState.map { Strings.searchTitle(text: $0.text, folder: folderName) } ?? folderName
    }

    func refreshFreeSpace() {
        freeSpaceToken += 1
        let token = freeSpaceToken
        let folder = model.folder
        let volume = folder.volumeKey
        cancelFreeSpace?()
        // The old value stays until the new one arrives, unless it belongs to another volume.
        if freeSpaceVolume != volume { list.freeBytes = nil }
        let read = services.freeSpace
        cancelFreeSpace = services.freeSpaceLookups.request("free:" + folder.standardizedFileURL.path, work: { read(folder) }) {
            [weak self] outcome in
            guard case let .value(bytes) = outcome else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, token == self.freeSpaceToken else { return }
                    self.freeSpaceVolume = volume
                    self.list.freeBytes = bytes
                }
            }
        }
    }

    /// Looks at the folder again, as ⌘R does.
    func reload() {
        reloadsRequested += 1
        model.reload()
        refreshFreeSpace()
        refreshPathBar(force: true)
        updateTitle()
    }

    // MARK: - Sidebar

    /// The width of the sidebar in points, remembered with the window.
    var sidebarWidth: Double {
        get {
            guard let item = split.splitViewItems.first, !item.isCollapsed else { return lastSidebarWidth ?? Self.standardSidebarWidth }
            return Double(item.viewController.view.frame.width.rounded())
        }
        set {
            let width = min(max(newValue, Self.sidebarWidths.lowerBound), Self.sidebarWidths.upperBound)
            split.splitView.setPosition(CGFloat(width), ofDividerAt: 0)
            // macOS 26 insets the sidebar from the divider. The width of the sidebar itself is what
            // is saved, so it is also what is set; otherwise it would shrink with every start.
            if let shown = split.splitViewItems.first?.viewController.view.frame.width, shown != CGFloat(width) {
                split.splitView.setPosition(2 * CGFloat(width) - shown, ofDividerAt: 0)
            }
            lastSidebarWidth = sidebarWidth
        }
    }

    func sidebarMayHaveChanged() {
        guard split.splitViewItems.first?.isCollapsed == false else { return }
        let width = sidebarWidth
        guard width != lastSidebarWidth else { return }
        lastSidebarWidth = width
        onStateChange?(self)
    }

    /// A new window, unless the folder lies on a volume that is being ejected.
    func requestNewWindow(_ url: URL) {
        guard !refusesBecauseEjecting(url) else { return }
        onOpenInNewWindow?(url)
    }

    /// Nothing opens on a volume while it is being ejected; the user is told in the status bar.
    func refusesBecauseEjecting(_ url: URL) -> Bool {
        guard let text = sidebarSource.ejectionRefusal(for: url) else { return false }
        list.statusBar.showMessage(text)
        return true
    }

    func openFromSidebar(_ url: URL, newWindow: Bool) {
        list.statusBar.clearMessage()
        if newWindow {
            requestNewWindow(url)
        } else if url.isSamePlace(as: model.requestedFolder), url.isSamePlace(as: model.folder), pending == nil {
            // Already shown: nothing to do, the filter and the selection stay. A search ends, the folder is shown.
            if model.searchState != nil { endSearchByUser() }
            return
        } else {
            go(to: url)
        }
    }
}
