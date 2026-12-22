import AppKit
import FinderchenKit

/// The search in the window: the field in the title bar, the keys of the list that go to it, and every way a search
/// ends. The model holds the search itself (`FolderModel.search(for:)`); the window only starts it with the text of
/// the field and shows the field exactly as long as the user wants it.
extension BrowserWindowController {
    // MARK: - Wiring

    func wireSearch() {
        pathBar.onSearchButton = { [weak self] in self?.find(nil) }
        let field = pathBar.searchField
        field.onChange = { [weak self] text in self?.searchTextChanged(text) }
        field.onEnd = { [weak self] in self?.endSearchByUser() }
        field.onMoveToList = { [weak self] in self?.moveFromSearchFieldToList() }
        list.onSearchKey = { [weak self] key in self?.searchKey(key) ?? false }
    }

    // MARK: - Starting

    /// ⌘F and the ⌕: the field opens with the focus, its text selected.
    @objc func find(_ sender: Any?) {
        guard !pathBar.isEditing, renameSession == nil else { return }
        pathBar.showSearch()
        window?.makeFirstResponder(pathBar.searchField)
    }

    /// The text of the field changed: the search follows it; an empty text ends it and leaves the field open.
    func searchTextChanged(_ text: String) {
        userActed()
        keepsSearchField = text.isEmpty
        defer { keepsSearchField = false }
        model.search(for: text)
    }

    /// A key of the list while the field is open: typing goes to the field and the focus with it, the Rücktaste
    /// shortens its text, Esc ends the search. While the field is empty there is no search, and the Rücktaste and
    /// Esc are the list's own (they shorten and clear the filter); Esc with no filter left closes the field. True
    /// when the key was taken.
    func searchKey(_ key: FileListController.SearchKey) -> Bool {
        guard pathBar.isSearchShown else { return false }
        let field = pathBar.searchField
        let hasText = !field.stringValue.isEmpty
        switch key {
        case let .text(text):
            window?.makeFirstResponder(field)
            field.append(text)
        case .backspace:
            guard hasText else { return false }
            field.replace(with: String(field.stringValue.dropLast()))
        case .escape:
            if !hasText, !model.filter.isEmpty { return false }
            endSearchByUser()
        }
        return true
    }

    /// ↓ and Return in the field: the first hit is chosen and the list has the focus. Nothing opens.
    func moveFromSearchFieldToList() {
        userActed()
        if let first = list.items.first { list.showSelection([first.key]) }
        window?.makeFirstResponder(list.table)
    }

    // MARK: - Ending

    /// Esc, and what the user does that leaves the search in the same folder: the folder is shown with the selection
    /// and the order it had before, the field closes.
    func endSearchByUser() {
        closeSearchField()
        model.endSearch()
    }

    /// A change of folder: no read of the folder that is left, the next one is read by the change itself.
    func endSearchForNavigation() {
        closeSearchField()
        model.endSearch(readingFolder: false)
    }

    /// Closes the field and clears it without a search being started or ended by that; the focus goes to the list
    /// first when the field had it.
    func closeSearchField() {
        guard pathBar.isSearchShown else { return }
        if pathBar.searchField.currentEditor() != nil { window?.makeFirstResponder(list.table) }
        pathBar.hideSearch()
    }

    /// After every change of the model: what the window shows of a search follows what the model has.
    func searchModelChanged() {
        let searching = model.searchState != nil
        if searching != wasSearching {
            wasSearching = searching
            refreshSearchActions()
            if !searching {
                // The folder shows its own order again; one that another window set meanwhile is taken now.
                let stored = services.sorts.value.order(for: model.folder)
                if stored != model.sort {
                    model.sort = stored
                    list.refreshSortIndicator()
                }
                // A search that ended by itself (a change of folder) takes the field away; one that the user emptied
                // keeps it for the next text.
                if !keepsSearchField { closeSearchField() }
            }
        }
        shownFolder = model.folder
        if model.searchState?.text != titledSearch { updateTitle() }
    }

    /// The context menu has "Im Ordner zeigen" only while searching.
    private func refreshSearchActions() {
        list.contextActions.showInFolder = model.searchState == nil ? nil : { [weak self] folder, items in
            self?.showInFolder(items, in: folder)
        }
    }

    // MARK: - Showing a hit in its folder

    /// "Im Ordner zeigen" in the menu and ⌘↑: the folder of the chosen hit opens in this window with the hit selected,
    /// and the search ends. A hit directly in the start folder shows the start folder itself.
    @objc func showInFolder(_ sender: Any?) {
        guard model.searchState != nil, !pathBar.isEditing else { return }
        showInFolder(list.selectedItems, in: model.folder)
    }

    /// For `items` of `folder` as a menu was built for them: only exactly one hit, while this window still searches
    /// in that folder. A hit whose rename has not been answered is not shown (its name is not known yet).
    func showInFolder(_ items: [FileItem], in folder: URL) {
        guard items.count == 1, let item = items.first, model.searchState != nil, folder.isSamePlace(as: model.folder),
            let name = currentName(of: item, in: folder)
        else {
            beep()
            return
        }
        go(to: item.url(in: folder, named: name).deletingLastPathComponent(), select: [name])
    }
}
