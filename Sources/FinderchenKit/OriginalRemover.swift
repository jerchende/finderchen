import Darwin
import Foundation

/// The end of a move across volumes: the originals go only once the copy has its final name and is on the
/// disk, and only what is still exactly what was copied. Never deletes recursively.
enum OriginalRemover {
    enum Removal {
        case all, some, none
    }

    /// `copy` is the placed copy with the identity it had right after it was placed; the volume is synced.
    static func remove(_ result: CopyResult, copy: String, identity: Identity?) -> Removal {
        // Something below was not copied: the whole original stays.
        guard result.skipped.isEmpty, let identity, Identity(path: copy) == identity else { return .none }
        var removed = false
        var kept = false
        // Children before their folders. Folder dates change as children go, so `rmdir` is their only check.
        for entry in result.entries.reversed() {
            let gone = entry.isFolder ? rmdir(entry.source.path) == 0 : unlinkIfUnchanged(entry)
            // Already gone counts as gone: on ExFAT a file takes its "._" companion with it.
            if gone || errno == ENOENT { removed = true } else { kept = true }
        }
        return !kept ? .all : removed ? .some : .none
    }

    private static func unlinkIfUnchanged(_ entry: CopiedEntry) -> Bool {
        guard let info = FileChecks.info(entry.source) else { return false }
        guard FileStamp(info) == entry.stamp else {
            errno = 0
            return false
        }
        return unlink(entry.source.path) == 0
    }
}

/// A finished item of a move across volumes, or an emptied folder, waiting for the next sync.
enum PendingRemoval {
    case original(
        result: CopyResult, source: URL, copy: ItemPath, identity: Identity?, stamp: FileStamp?, group: Int)
    case emptiedFolder(ItemPath, group: Int)
}

extension Transfer {
    /// After the final rename: root flags, then the undo step from what lies there now (ExFAT changes inode
    /// numbers while writing). A move across volumes waits for the sync before its originals go.
    func finish(_ ready: Ready, at final: ItemPath, item: PlannedItem, isTop: Bool, group: Int) throws {
        if isTop { outcome.placed.append(final.url) }
        defer { countItem() }
        guard case .copy(_, let partial, let result, _, _) = ready else {
            rememberOwn(final, identity: Identity(path: final.path))
            if request.kind == .receive {
                appendTrashCreated(final.url, group: group)
            } else {
                if let stamp = try? FileStamp.read(final.url) {
                    undoGroups[group].append(.moveBack(now: final.url, original: item.source.url, stamp: stamp))
                }
                outcome.moved.append((from: item.source.url, to: final.url))
            }
            return
        }
        environment.partials.release(partial)
        if result.rootFlags != 0, let info = FileChecks.info(final.path) {
            lchflags(final.path, info.st_flags | result.rootFlags)
        }
        outcome.skipped += result.skipped
        let identity = Identity(path: final.path)
        rememberOwn(final, identity: identity)
        guard isMove else { return appendTrashCreated(final.url, group: group) }

        beforeRemovingOriginals?(item.source.url)
        pendingRemovals.append(
            .original(
                result: result, source: item.source.url, copy: final, identity: identity,
                stamp: try? FileStamp.read(final.url), group: group))
        // One sync for many items: a sync per file would make large moves crawl.
        if Date().timeIntervalSince(lastSync) >= 1 { try removeOriginals(asking: true) }
    }

    /// Syncs the target volume once and removes the originals of everything finished since the last time.
    /// A failed sync keeps them; with `asking` it goes through the decider first.
    func removeOriginals(asking: Bool) throws {
        guard !pendingRemovals.isEmpty else { return }
        var code = syncVolume(request.folder.path)
        var cancelled = false
        // Network volumes cannot sync on request; they count as written.
        while asking, code != 0, code != ENOTSUP {
            let choice = decider.handle(FileFailure(url: request.folder, errno: code))
            if case .retry = choice {
                code = syncVolume(request.folder.path)
                continue
            }
            if case .cancel = choice {
                cancellingFailure = FileFailure(url: request.folder, errno: code)
                cancelled = true
            }
            break
        }
        let synced = code == 0 || code == ENOTSUP
        let pending = pendingRemovals
        pendingRemovals = []
        lastSync = Date()
        for entry in pending {
            switch entry {
            case .original(let result, let source, let copy, let identity, let stamp, let group):
                let removal = synced ? OriginalRemover.remove(result, copy: copy.path, identity: identity) : .none
                record(removal, source: source, copy: copy, stamp: stamp, group: group)
            case .emptiedFolder(let folder, let group):
                removeEmptied(folder, group: group)
            }
        }
        if cancelled { throw Cancelled() }
    }

    /// With the original complete, undo only takes the copy away; with nothing left of it, it moves the item
    /// back; with a part left, there is no undo for the item at all (also not for an old item it replaced).
    private func record(_ removal: OriginalRemover.Removal, source: URL, copy: ItemPath, stamp: FileStamp?, group: Int) {
        if removal != .all { outcome.keptOriginals.append(source) }
        switch removal {
        case .some:
            undoGroups[group] = []
        case .none:
            appendTrashCreated(copy.url, group: group)
        case .all:
            if request.kind == .receive {
                appendTrashCreated(copy.url, group: group)
            } else {
                if let stamp { undoGroups[group].append(.moveBack(now: copy.url, original: source, stamp: stamp)) }
                outcome.moved.append((from: source, to: copy.url))
            }
        }
    }

    /// Left out when the stamp cannot be read: the transfer is done, only its undo is missing.
    private func appendTrashCreated(_ url: URL, group: Int) {
        if let stamp = try? TreeStamp.read(url) { undoGroups[group].append(.trashCreated(url, stamp: stamp)) }
    }
}
