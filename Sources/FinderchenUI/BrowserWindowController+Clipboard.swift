import AppKit
import FinderchenKit

extension BrowserWindowController {
    // MARK: - Copy and cut

    /// Whether `action` is one of the four commands on files that a text must keep to itself.
    func isFileCommand(_ action: Selector?) -> Bool {
        action == #selector(NSText.copy(_:)) || action == #selector(NSText.cut(_:)) || action == #selector(NSText.paste(_:))
            || action == #selector(BrowserActions.moveItemsHere(_:))
            || action == #selector(BrowserActions.packSelection(_:)) || action == #selector(BrowserActions.unpackSelection(_:))
    }

    /// ⌘C, ⌘X and ⌘V reach the window through the responder chain, so a text that has the focus takes them first.
    @objc func copy(_ sender: Any?) { if !textHasFocus { copyToClipboard(list.selectedItems, in: model.folder, cut: false) } }
    @objc func cut(_ sender: Any?) { if !textHasFocus { copyToClipboard(list.selectedItems, in: model.folder, cut: true) } }
    @objc func paste(_ sender: Any?) { if !textHasFocus { pasteFiles(moving: false) } }
    @objc func moveItemsHere(_ sender: Any?) { if !textHasFocus { pasteFiles(moving: true) } }

    /// A text (the field of a rename, the path field) has the focus: its commands are not ours, however they come.
    var textHasFocus: Bool { window?.firstResponder is NSText || pathBar.isEditing }

    /// Puts `items` of `folder` on the pasteboard. They change no file, so they work on a folder that is
    /// being left, too. What is being renamed goes by its new name.
    func copyToClipboard(_ items: [FileItem], in folder: URL, cut: Bool) {
        guard !items.isEmpty else {
            beep()
            return
        }
        afterRenames(of: items, in: folder) { [weak self] items in
            guard let clipboard = self?.services.clipboard else { return }
            let urls = items.map { $0.url(in: folder) }
            if cut { clipboard.cut(urls) } else { clipboard.copy(urls) }
        }
    }

    /// Files can change in `folder`. For the folder on screen that is `canChangeFiles`; another folder, the target of
    /// a drop, only must not lie on a volume that is being ejected, and the app must not be quitting.
    func canChangeFiles(in folder: URL) -> Bool {
        if folder.isSamePlace(as: model.folder) { return canChangeFiles }
        return !services.quitGate.isClosed && sidebarSource.ejectionRefusal(for: folder) == nil
    }

    /// The same rule in the main menu and the context menu: files can change here, and there are files to paste.
    /// Never while searching: a list of hits is not a folder.
    var canPasteFiles: Bool { canChangeFiles && model.searchState == nil && services.clipboard.hasFiles }

    /// The cut rows of the folder on screen, hits below it included: once per change of folder or clipboard.
    func clipboardChanged() {
        list.cutKeys = services.clipboard.cutKeys(below: model.folder)
    }

    // MARK: - Paste

    /// ⌘V puts cut items here and copies the others; ⌥⌘V moves whatever is on the pasteboard. The target is the folder
    /// on screen now. Contents that are being moved are reserved from this key press on, so that no second press, in
    /// any window, moves them again.
    func pasteFiles(moving: Bool) {
        let clipboard = services.clipboard
        guard canChangeFiles, model.searchState == nil, !clipboard.isReserved else {
            beep()
            return
        }
        let urls = clipboard.read()
        guard !urls.isEmpty else {
            beep()
            return
        }
        let folder = model.folder
        let move = moving || clipboard.lastReadIsCut
        guard move else {
            transfer(urls, kind: .copy, into: folder)
            return
        }
        // What lies in the folder already does not move.
        let sources = urls.filter { !$0.deletingLastPathComponent().isSamePlace(as: folder) }
        guard !sources.isEmpty else {
            // Cut items are where they were meant to go; copied ones stay on the pasteboard, nothing happens.
            if clipboard.lastReadIsCut { clipboard.takeCut() } else { beep() }
            return
        }
        guard let reservation = clipboard.reserve() else {
            beep()
            return
        }
        let started = transfer(
            sources, kind: .move, into: folder, prepared: { clipboard.takeCut(reservation) },
            ended: { _, _ in clipboard.release(reservation) })
        if !started { clipboard.release(reservation) }
    }

    /// Starts a transfer of `urls` into `folder`: the folder on screen for a paste, any folder for a drop. Its
    /// questions and its message belong to this window. `prepared` runs when the questions are answered, before the
    /// first change; `ended` runs when the job is over, however it ends. Only where this window shows the folder,
    /// the filter goes at `prepared` and what was placed is selected at the end, unless the user selected something
    /// else meanwhile. Returns whether a job was started.
    /// Received files are on the target's volume already: they go whatever the window does by then, so that none
    /// is lost. `note` is added to the message at the end.
    @discardableResult
    func transfer(
        _ urls: [URL], kind: TransferRequest.Kind, into folder: URL, note: String? = nil,
        prepared: @escaping () -> Void = {},
        ended: @escaping (OperationOutcome, OperationDialogs.GivenUp) -> Void = { _, _ in }
    ) -> Bool {
        guard kind == .receive || canChangeFiles(in: folder), !urls.isEmpty else {
            beep()
            return false
        }
        let request = TransferRequest(kind: kind, sources: urls, folder: folder)
        // Received files come long after their drop, which was the act of the user.
        if kind != .receive, folder.isSamePlace(as: model.folder) { userActed() }
        let before = Set(list.selectedItems.map(\.key))
        run(.transfer(kind), requested: urls, in: folder, note: note, start: { [weak self] center, dialogs in
            await center.transfer(request, decider: dialogs) {
                if let self, self.isShowing(folder), !self.model.filter.isEmpty { self.list.clearFilter() }
                prepared()
            }
        }, ended: { [weak self] outcome, given in
            ended(outcome, given)
            guard let self, !outcome.placed.isEmpty, self.isShowing(folder) else { return }
            guard Set(self.list.selectedItems.map(\.key)) == before else { return }
            self.select(outcome.placed, in: folder)
        })
        return true
    }
}
