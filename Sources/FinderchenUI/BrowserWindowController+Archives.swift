import AppKit
import FinderchenKit

extension FileItem {
    /// A file whose name ends in ".zip", in any case: decided by the row alone, so that no file is read while a menu
    /// opens. A folder, a package and a link are none, whatever they are called.
    var isZipFile: Bool {
        kind == .file && !isSymlink && String(decoding: name.utf8.suffix(4), as: UTF8.self).lowercased() == ".zip"
    }
}

/// "Als ZIP packen" and "Entpacken": the two commands of the menu "Ablage" and of the context menu. Both act on the rows the
/// user chose, as they were at the click (`FileItem`s, which a rename in progress is asked about first), and both start one
/// job of the queue. What a job did is said by `JobEnd`, in one report.
extension BrowserWindowController {
    // MARK: - Whether

    /// Every chosen row can be packed, also in a search; there the archive lies in the folder of the hits, so they must
    /// all lie in one.
    func canPack(_ items: [FileItem]) -> Bool {
        canChangeFiles && !items.isEmpty && lieInOneFolder(items)
    }

    /// The same rule for the context menu, which asks `canChangeFiles` itself.
    func lieInOneFolder(_ items: [FileItem]) -> Bool {
        model.searchState == nil || Set(items.map(\.location)).count == 1
    }

    /// Only archives, by name and kind; each result lies beside its archive, so hits from several folders are fine.
    func canUnpack(_ items: [FileItem]) -> Bool {
        canChangeFiles && !items.isEmpty && items.allSatisfy(\.isZipFile)
    }

    // MARK: - The menu

    @objc func packSelection(_ sender: Any?) {
        guard !textHasFocus else { return }
        pack(list.selectedItems, in: model.folder)
    }

    @objc func unpackSelection(_ sender: Any?) {
        guard !textHasFocus else { return }
        unpack(list.selectedItems, in: model.folder)
    }

    // MARK: - Packing

    /// Packs `items` of `folder` (the folder on screen, or the start folder of a search) into one archive in the folder of
    /// the first. The archive is selected when it ends, unless the user chose something else meanwhile; in a search it
    /// is not (a copy does not select there either), and the message says where it lies.
    func pack(_ items: [FileItem], in folder: URL) {
        guard folder.isSamePlace(as: model.folder), canPack(items) else {
            beep()
            return
        }
        let before = Set(list.selectedItems.map(\.key))
        let searching = model.searchState != nil
        afterRenames(of: items, in: folder) { [weak self] items in
            self?.startPack(items, in: folder, selected: before, searching: searching)
        }
    }

    private func startPack(_ items: [FileItem], in folder: URL, selected before: Set<String>, searching: Bool) {
        let urls = items.map { $0.url(in: folder) }
        guard let first = urls.first else { return }
        let target = first.deletingLastPathComponent()
        run(.pack, requested: urls, in: folder, start: { center, dialogs in
            await center.pack(urls, severalName: Strings.archiveName, decider: dialogs)
        }, ended: { [weak self] outcome, _ in
            guard !searching else { return }
            self?.showResult(outcome.placed, in: folder, selected: before)
        }, endNote: { outcome in
            searching && !outcome.placed.isEmpty ? Strings.packedLies(in: target) : nil
        })
    }

    // MARK: - Unpacking

    /// Unpacks each archive of `items` beside itself. What was made is selected when the job ends, as after a paste; in a
    /// search it is not, and the message says where it lies. An archive that is encrypted or packed another way goes to
    /// the default program, once, and nothing is written for it.
    func unpack(_ items: [FileItem], in folder: URL) {
        guard folder.isSamePlace(as: model.folder), canUnpack(items) else {
            beep()
            return
        }
        let before = Set(list.selectedItems.map(\.key))
        let searching = model.searchState != nil
        afterRenames(of: items, in: folder) { [weak self] items in
            self?.startUnpack(items, in: folder, selected: before, searching: searching)
        }
    }

    private func startUnpack(_ items: [FileItem], in folder: URL, selected before: Set<String>, searching: Bool) {
        let urls = items.map { $0.url(in: folder) }
        let opener = services.opener
        run(.unpack, requested: urls, in: folder, start: { center, dialogs in
            await center.unpack(urls, decider: dialogs)
        }, ended: { [weak self] outcome, _ in
            // Also when the window is gone: the archive was said to be opened.
            for archive in JobEnd.opened(by: outcome) { opener(archive) }
            guard !searching else { return }
            self?.showResult(outcome.placed, in: folder, selected: before)
        }, endNote: { outcome in
            searching && !outcome.placed.isEmpty ? Strings.unpackedLie(count: outcome.placed.count) : nil
        })
    }

    // MARK: - The result

    /// Selects what a job made, like a paste: only where the window still shows `folder` and the user did not choose
    /// something else meanwhile. A filter would hide the new item, so it gives way.
    private func showResult(_ placed: [URL], in folder: URL, selected before: Set<String>) {
        guard !placed.isEmpty, isShowing(folder), Set(list.selectedItems.map(\.key)) == before else { return }
        if !model.filter.isEmpty { list.clearFilter() }
        select(placed, in: folder)
    }
}
