import AppKit
import FinderchenKit

extension FileItem {
    /// A file whose name ends in ".zip", in any case: decided by the row alone, so that no file is read while a menu
    /// opens. A folder, a package and a link are none, whatever they are called.
    var isZipFile: Bool {
        kind == .file && !isSymlink && String(decoding: name.utf8.suffix(4), as: UTF8.self).lowercased() == ".zip"
    }
}

/// What the user had in front of them at the click: the chosen rows, the filter, and the folder it all was in.
private struct Click {
    var selected: Set<String>
    var filter: String
    var searching: Bool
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

    private func click() -> Click {
        Click(selected: Set(list.selectedItems.map(\.key)), filter: model.filter, searching: model.searchState != nil)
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
        let click = click()
        afterRenames(of: items, in: folder) { [weak self] renamed in
            self?.startPack(renamed, from: items, in: folder, click: click)
        }
    }

    private func startPack(_ items: [FileItem], from old: [FileItem], in folder: URL, click: Click) {
        let urls = items.map { $0.url(in: folder) }
        guard let first = urls.first else { return }
        let target = first.deletingLastPathComponent()
        let before = Self.selection(click.selected, after: old, became: items)
        run(.pack, requested: urls, in: folder, start: { center, dialogs in
            await center.pack(urls, severalName: Strings.archiveName, decider: dialogs)
        }, ended: { [weak self] outcome, _ in
            guard !click.searching else { return }
            self?.showResult(outcome.placed, in: folder, click: click, selected: before)
        }, endNote: { outcome in
            click.searching && !outcome.placed.isEmpty ? Strings.packedLies(in: target) : nil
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
        let click = click()
        afterRenames(of: items, in: folder) { [weak self] renamed in
            self?.startUnpack(renamed, from: items, in: folder, click: click)
        }
    }

    private func startUnpack(_ items: [FileItem], from old: [FileItem], in folder: URL, click: Click) {
        let urls = items.map { $0.url(in: folder) }
        let before = Self.selection(click.selected, after: old, became: items)
        // The archives as the list showed them: the default program only gets one that still is that file.
        let ids = Dictionary(items.map { ($0.url(in: folder).path, $0.fileID) }, uniquingKeysWith: { first, _ in first })
        let opener = services.opener
        let plan = OpeningPlan()
        run(.unpack, requested: urls, in: folder, start: { center, dialogs in
            await center.unpack(urls, decider: dialogs)
        }, ended: { [weak self] outcome, _ in
            // Also when the window is gone: the archive was said to be opened.
            for archive in plan.open { opener(archive) }
            guard !click.searching else { return }
            self?.showResult(outcome.placed, in: folder, click: click, selected: before)
        }, endNote: { outcome in
            click.searching && !outcome.placed.isEmpty ? Strings.unpackedLie(count: outcome.placed.count) : nil
        }, opening: { [weak self] outcome in
            let decided = await Self.decideOpening(JobEnd.opened(by: outcome), ids: ids, window: self)
            plan.open = decided.open
            return decided
        })
    }

    private final class OpeningPlan {
        var open: [URL] = []
    }

    /// Which of the archives for the default program are still the files that were looked at, and whether the user
    /// wants so many opened (the question for many files, from the same number on).
    private static func decideOpening(_ wanted: [URL], ids: [String: UInt64], window: BrowserWindowController?) async
        -> ArchiveOpening
    {
        var plan = ArchiveOpening()
        var same: [URL] = []
        for archive in wanted {
            var info = stat()
            if lstat(archive.path, &info) == 0, ids[archive.path] == UInt64(info.st_ino) {
                same.append(archive)
            } else {
                plan.changed.append(archive)
            }
        }
        guard same.count > openLimit else {
            plan.open = same
            return plan
        }
        let yes = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            guard let window else {
                continuation.resume(returning: false)
                return
            }
            if let confirm = window.confirmOpeningArchives {
                confirm(same.count) { continuation.resume(returning: $0) }
            } else {
                OpenConfirmation.ask(count: same.count, on: window.window) { continuation.resume(returning: $0) }
            }
        }
        if yes { plan.open = same } else { plan.declined = same }
        return plan
    }

    // MARK: - The result

    /// The selection at the click, where an item that was being renamed goes by its new name.
    private static func selection(_ selected: Set<String>, after old: [FileItem], became new: [FileItem]) -> Set<String> {
        var result = selected
        for (before, after) in zip(old, new) where before.key != after.key && result.remove(before.key) != nil {
            result.insert(after.key)
        }
        return result
    }

    /// Selects what a job made, like a paste: only where the window still shows `folder`, the user chose nothing else
    /// meanwhile and typed no other filter. The filter of the click would hide the new item, so it gives way.
    private func showResult(_ placed: [URL], in folder: URL, click: Click, selected: Set<String>) {
        guard !placed.isEmpty, isShowing(folder), Set(list.selectedItems.map(\.key)) == selected, model.filter == click.filter
        else { return }
        if !model.filter.isEmpty { list.clearFilter() }
        select(placed, in: folder)
    }
}
