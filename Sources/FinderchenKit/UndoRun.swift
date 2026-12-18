import Darwin
import Foundation

/// One run of `UndoRunner`. Every step looks at the disk again directly before it acts, because the steps
/// before it, a copy or a question take time.
final class UndoRun {
    private let runner: UndoRunner
    private var outcome = OperationOutcome()
    private var progress = TransferProgress(items: 0, totalItems: 0, bytes: 0, totalBytes: 0)
    /// Items copied back from another volume whose item there waits for the next sync.
    private var pending: [PendingRemoval] = []
    private var lastSync = Date()
    /// Why a copier stopped: it reports only that it was cancelled.
    private var copyFailure: FileFailure?
    /// The item of the step that runs, for a failure that names none.
    private var current = URL(fileURLWithPath: "/")
    private var steps: [UndoStep] = []
    /// See `UndoEntry.folderTrees`.
    private var folderTrees: [String: [String: FolderLine]] = [:]
    /// Steps whose item the user agreed to delete for good, all asked in one question.
    private var agreedDeletions: Set<Int> = []

    private var environment: OperationEnvironment { runner.environment }

    init(_ runner: UndoRunner) {
        self.runner = runner
    }

    /// The user said no to deleting for good: the step stays.
    private struct Declined: Error {
        let failure: FileFailure
    }

    func run(_ entry: UndoEntry) -> (remaining: UndoEntry?, outcome: OperationOutcome) {
        steps = entry.steps
        folderTrees = entry.folderTrees
        guard !steps.isEmpty else { return (nil, outcome) }
        do {
            var check = UndoCheck(environment: environment, control: runner.control)
            progress.totalBytes = try check.check(steps)
        } catch {
            record(error)
            return (entry, outcome)
        }
        progress.totalItems = steps.count
        runner.progress(progress)
        lastSync = runner.now()

        // Steps before `next` are not undone yet.
        var next = steps.count
        do {
            while next > 0 {
                try perform(steps[next - 1], group: next - 1)
                next -= 1
                progress.items += 1
                runner.progress(progress)
            }
            if let failure = flush() { throw failure }
        } catch {
            record(error)
            // What went back keeps its place; its item on the other volume goes after the sync as well.
            if let failure = flush(), outcome.failure == nil { outcome.failure = failure }
        }
        let remaining =
            next == 0 ? nil : UndoEntry(action: entry.action, steps: Array(steps[..<next]), folderTrees: folderTrees)
        return (remaining, outcome)
    }

    private func record(_ error: Error) {
        switch error {
        case let declined as Declined:
            outcome.isCancelled = true
            outcome.failure = declined.failure
        case is Cancelled:
            if let copyFailure { outcome.failure = copyFailure } else { outcome.isCancelled = true }
        case let failure as FileFailure:
            outcome.failure = failure
        default:
            // `SourceChanged` from a copier: another item lies where the step's item was.
            outcome.failure = FileFailure(url: current, reason: .changed)
        }
    }

    private func perform(_ step: UndoStep, group: Int) throws {
        runner.beforeStep?(step)
        try runner.control.checkpoint()
        switch step {
        case .moveBack(let now, let original, let originalPath, let stamp, let folder):
            current = now
            let folderURL = original.deletingLastPathComponent()
            let isRename = environment.isSameVolume(now, folderURL)
            if needsFlush(before: [now.path, originalPath], isCopy: !isRename), let failure = flush() { throw failure }
            try moveBack(
                now: now, original: original, originalPath: originalPath, stamp: stamp, folder: folder, isRename: isRename,
                group: group)
        case .trashCreated(let url, let stamp):
            current = url
            if needsFlush(before: [url.path], isCopy: false), let failure = flush() { throw failure }
            try trash(url, stamp: stamp, index: group)
        case .recreateFolder(let url, let path):
            current = url
            if needsFlush(before: [path], isCopy: false), let failure = flush() { throw failure }
            try recreate(url, path: path)
            rebind(below: path, before: group)
        }
    }

    // MARK: - Steps

    private func moveBack(
        now: URL, original: URL, originalPath: String, stamp: FileStamp, folder: FolderIdentity?, isRename: Bool,
        group: Int
    ) throws {
        guard let info = FileChecks.info(now.path) else { throw FileFailure(url: now, reason: .gone) }
        guard stamp.isSameItem(info) else { throw FileFailure(url: now, reason: .changed) }
        // From here on bound to the item this look found: the rename, the copy back and its removals.
        let expected = Identity(info)
        let folderPath = UndoCheck.folder(of: originalPath)
        var folderInfo = stat()
        guard stat(folderPath, &folderInfo) == 0, FileChecks.isFolder(folderInfo) else {
            throw FileFailure(url: original.deletingLastPathComponent(), reason: .gone)
        }
        try UndoCheck.requireOrigin(
            folder, now: environment.folderIdentity(folderPath), naming: original.deletingLastPathComponent())
        if let there = FileChecks.info(originalPath), Identity(there) != expected {
            throw FileFailure(url: original, reason: .taken)
        }
        if isRename {
            do {
                try move(now.path, expected: expected, to: originalPath, naming: now, original)
                outcome.moved.append((from: now, to: original))
                outcome.placed.append(original)
                return
            } catch let failure as FileFailure where failure.reason == .other(EXDEV) {
                // Another volume after all: copied back instead.
            }
        }
        try copyBack(now: now, expected: expected, original: original, originalPath: originalPath, group: group)
    }

    /// The only rename of an item in undo, bound to the item it must be, looked at directly before. A taken
    /// target is reported as the step's old place, any other failure as `item`, also when `path` is our partial.
    /// Our partial's rename (`isOwnPartial`) is tried again when refused for a moment (R46).
    private func move(
        _ path: String, expected: Identity, to target: String, naming item: URL, _ original: URL, isOwnPartial: Bool = false
    ) throws {
        guard let info = FileChecks.info(path) else { throw FileFailure(url: item, reason: .gone) }
        guard Identity(info) == expected else { throw FileFailure(url: item, reason: .changed) }
        do {
            if isOwnPartial {
                try FileMover.moveOwnPartial(path: path, to: target, retry: environment.ownStepRetry(runner.control))
            } else {
                try FileMover.move(path: path, to: target)
            }
        } catch var failure as FileFailure {
            if failure.reason == .taken {
                failure.url = original
            } else if failure.url.path == path {
                failure.url = item
            }
            throw failure
        }
    }

    /// Like a move across volumes: copied completely under a partial name, renamed, and the item on the other
    /// volume removed entry by entry after the sync, only what is unchanged since it was copied.
    private func copyBack(now: URL, expected: Identity, original: URL, originalPath: String, group: Int) throws {
        let folder = ItemPath(path: UndoCheck.folder(of: originalPath), url: original.deletingLastPathComponent())
        var bytes: Int64 = 0
        let copier = TreeCopier(
            control: runner.control,
            onBytes: { amount in
                bytes += amount
                self.addBytes(amount)
            },
            onFailure: { failure in
                self.copyFailure = failure
                return .cancel
            })
        let staging = try StagedCopy.make(
            now.path, shown: now, expected: expected, into: folder, partials: environment.partials, copier: copier,
            retry: environment.ownStepRetry(runner.control))
        guard case .staged(let staged) = staging else { throw FileFailure(url: now, reason: .changed) }
        runner.afterStaging?(staged.item.url)
        let tree = folderTrees[Transfer.pathKey(originalPath)]
        let walk = tree.map { _ in copiedFolders(staged.result, from: now.path) }
        do {
            try runner.control.checkpoint()  // a cancel before the final name leaves nothing behind
            try move(
                staged.item.path, expected: staged.identity, to: originalPath, naming: now, original, isOwnPartial: true)
        } catch {
            staged.discard(environment.partials)
            addBytes(-bytes)
            throw error
        }
        staged.finish(at: originalPath, environment.partials)
        outcome.placed.append(original)
        // Copied back, a folder and the folders in it have new identities: older entries bound to the old ones
        // follow them (R44), by the folder's line, not by its place.
        if let tree, let walk {
            folderTrees.removeValue(forKey: Transfer.pathKey(originalPath))
            putBack(tree: tree, walk: walk, at: originalPath)
        }
        let copy = ItemPath(path: originalPath, url: original)
        let device = FileChecks.info(originalPath)?.st_dev ?? FileChecks.folderDevice(folder.path) ?? -1
        pending.append(
            .original(
                result: staged.result, source: ItemPath(now), copy: copy, identity: Identity(path: originalPath),
                stamp: nil, group: group, volume: PendingRemoval.Volume(device: device, folder: folder)))
    }

    /// Into the Trash while it is unchanged. Without a Trash only with the user's consent, and only while it
    /// is still what was agreed to. One question covers every created item of the entry still to come on the
    /// same volume.
    private func trash(_ url: URL, stamp: TreeStamp, index: Int) throws {
        try requireUnchanged(url, stamp: stamp)
        do {
            _ = try environment.trasher.trash(url)
        } catch let failure as FileFailure where failure.reason == .noTrash {
            if !agreedDeletions.contains(index) {
                let asked = createdItems(upTo: index, device: FileChecks.info(url)?.st_dev)
                guard runner.decider.confirmPermanentDeletion(of: asked.map(\.url)) else {
                    throw Declined(failure: failure)
                }
                agreedDeletions = Set(asked.map(\.index))
            }
            // The question took its time: only what was shown may go.
            try requireUnchanged(url, stamp: stamp)
            guard let identity = Identity(path: url.path), identity.inode == stamp.rootInode else {
                throw FileFailure(url: url, reason: .changed)
            }
            // The same rule as ⌘⌫ without a Trash: a lock set on the copy since stops it.
            if let locked = FileChecks.firstLocked(in: url.path) {
                throw FileFailure(url: URL(fileURLWithPath: locked), reason: .locked)
            }
            guard FileChecks.removeAgreed(url.path, identity: identity) else {
                throw FileFailure(url: url, reason: .noPermission)
            }
        }
    }

    /// The created items of the steps still to come, from `index` on in the order they run, on `device`.
    private func createdItems(upTo index: Int, device: Int32?) -> [(index: Int, url: URL)] {
        (0...index).reversed().compactMap { position in
            guard case .trashCreated(let url, _) = steps[position], let info = FileChecks.info(url),
                position == index || info.st_dev == device
            else { return nil }
            return (position, url)
        }
    }

    private func requireUnchanged(_ url: URL, stamp: TreeStamp) throws {
        guard FileChecks.info(url) != nil else { throw FileFailure(url: url, reason: .gone) }
        guard (try? TreeStamp.read(url)) == stamp else { throw FileFailure(url: url, reason: .changed) }
    }

    /// `mkdir` never takes an existing name.
    private func recreate(_ url: URL, path: String) throws {
        var info = stat()
        let parent = UndoCheck.folder(of: path)
        guard stat(parent, &info) == 0, FileChecks.isFolder(info) else {
            throw FileFailure(url: url.deletingLastPathComponent(), reason: .gone)
        }
        guard mkdir(path, 0o777) == 0 else {
            let code = errno
            throw code == EEXIST ? FileFailure(url: url, reason: .taken) : FileFailure(url: url, errno: code)
        }
        outcome.placed.append(url)
    }

    /// A folder created again is the folder of the steps that go back into it, not the one that was removed:
    /// the steps not undone yet are bound to it, also in an entry that stays after a failure.
    private func rebind(below path: String, before group: Int) {
        guard let folder = environment.folderIdentity(path) else { return }
        let key = Transfer.pathKey(path)
        for index in 0..<group {
            guard case .moveBack(let now, let original, let originalPath, let stamp, _) = steps[index],
                Transfer.pathKey(UndoCheck.folder(of: originalPath)) == key
            else { continue }
            steps[index] = .moveBack(now: now, original: original, originalPath: originalPath, stamp: stamp, folder: folder)
        }
    }

    /// The folders of a tree being copied back, as they are on the other volume: by identity, their place in the
    /// tree now. `hasUnreadable` when any identity could not be read: then a line not found may be that folder.
    struct CopiedFolders {
        var places: [FolderIdentity: String] = [:]
        var hasUnreadable = false
    }

    /// Read where the tree still lies on the other volume, right after it was copied (one look per folder).
    private func copiedFolders(_ result: CopyResult, from root: String) -> CopiedFolders {
        var walk = CopiedFolders()
        let prefix = Array(root.utf8)
        for entry in result.entries where entry.isFolder {
            let path = Array(entry.source.path.utf8)
            guard path.starts(with: prefix) else { continue }
            if let identity = environment.folderIdentity(entry.source.path) {
                walk.places[identity] = String(decoding: path[prefix.count...], as: UTF8.self)
            } else {
                walk.hasUnreadable = true
            }
        }
        return walk
    }

    /// Follows each folder of `tree` by its line: the folder copied back that still had the identity its copy got
    /// at the move is the one that came from here, wherever it lies under `path` now. Its old identity maps to the
    /// identity of the new copy (none where that cannot be read, lstat: never through a link). A line that cannot
    /// be followed because an identity could not be read goes by path (R44). A line that did not come back (the
    /// folder was replaced or removed there) maps nothing: the steps bound to it stay bound and are refused.
    private func putBack(tree: [String: FolderLine], walk: CopiedFolders, at path: String) {
        for (place, line) in tree {
            let followed: FolderIdentity??
            if let copy = line.copy, let now = walk.places[copy] {
                let isFolder = FileChecks.info(path + now).map(FileChecks.isFolder) ?? false
                followed = .some(isFolder ? environment.folderIdentity(path + now) : nil)
            } else if line.copy == nil || walk.hasUnreadable {
                followed = .some(nil)
            } else {
                followed = nil
            }
            guard let followed else { continue }
            if let old = line.old {
                outcome.foldersPutBack.identities[old] = followed
            } else {
                outcome.foldersPutBack.unboundPaths.insert(Transfer.pathKey(path + place))
            }
        }
    }

    // MARK: - Items on the other volume

    /// Before a step: what waits is synced and removed when a second has passed, or when the step touches a
    /// place where an item waits. Copies back that touch none of them wait together.
    private func needsFlush(before paths: [String], isCopy: Bool) -> Bool {
        guard !pending.isEmpty else { return false }
        if !isCopy || runner.now().timeIntervalSince(lastSync) >= runner.syncInterval { return true }
        let keys = paths.map(Transfer.pathKey)
        for case .original(_, let source, _, _, _, _, _) in pending {
            let waiting = Transfer.pathKey(source.path)
            if keys.contains(where: { $0 == waiting || $0.hasPrefix(waiting + "/") || waiting.hasPrefix($0 + "/") }) {
                return true
            }
        }
        return false
    }

    /// Syncs every volume an item was copied back to, once, and removes the items on the other volume that are
    /// unchanged since they were copied, by the same rules as a move. What stays is in `keptOriginals`.
    /// Answers the failure of a sync; its items stay.
    private func flush() -> FileFailure? {
        guard !pending.isEmpty else { return nil }
        var synced: Set<Int32> = []
        var failure: FileFailure?
        for volume in PendingRemoval.volumes(of: pending) {
            let code = PendingRemoval.sync(volume, with: runner.syncVolume)
            if PendingRemoval.isWritten(code) {
                synced.insert(volume.device)
            } else if failure == nil {
                failure = FileFailure(url: volume.folder.url, errno: code)
            }
        }
        let batch = pending
        pending = []
        lastSync = runner.now()
        for case .original(let result, let source, let copy, let identity, _, _, let volume) in batch {
            let removal =
                synced.contains(volume.device)
                ? OriginalRemover.remove(result, source: source.url, copy: copy, identity: identity).removal : .none
            if removal == .all {
                outcome.moved.append((from: source.url, to: copy.url))
            } else {
                outcome.keptOriginals.append(source.url)
            }
        }
        return failure
    }

    private func addBytes(_ amount: Int64) {
        guard amount != 0 else { return }
        progress.bytes += amount
        progress.totalBytes = max(progress.totalBytes, progress.bytes)
        runner.progress(progress)
    }
}
