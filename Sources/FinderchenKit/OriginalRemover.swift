import Darwin
import Foundation

/// The end of a move across volumes: the originals go only once the copy has its final name and is on the
/// disk, and only what is still exactly what was copied. Never deletes recursively.
enum OriginalRemover {
    enum Removal {
        case all, some, none
    }

    /// `copy` is the placed copy with the identity it had right after it was placed.
    static func remove(_ result: CopyResult, copy: URL, identity: ItemIdentity?) -> Removal {
        // Something below was not copied: the whole original stays.
        guard result.skipped.isEmpty, let identity else { return .none }
        var code = sync_volume_np(copy.deletingLastPathComponent().path, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT)
        if code == -1 { code = errno }
        // Network volumes cannot sync on request; they count as written.
        guard code == 0 || code == ENOTSUP else { return .none }
        guard ItemIdentity(item: copy) == identity else { return .none }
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

extension Transfer {
    /// After the final rename: root flags, then the undo step from what lies there now (ExFAT changes inode
    /// numbers while writing), then, for a move across volumes, the originals.
    func finish(_ ready: Ready, at final: URL, item: PlannedItem, isTop: Bool) {
        defer {
            if isTop { outcome.placed.append(final) }
            countItem()
        }
        guard case .copy(_, let partial, let result, _, _) = ready else {
            if request.kind == .receive {
                appendTrashCreated(final)
            } else {
                if let stamp = try? FileStamp.read(final) {
                    outcome.undo.append(.moveBack(now: final, original: item.source, stamp: stamp))
                }
                outcome.moved.append((from: item.source, to: final))
            }
            return
        }
        environment.partials.release(partial)
        if result.rootFlags != 0, let info = FileChecks.info(final) {
            lchflags(final.path, info.st_flags | result.rootFlags)
        }
        outcome.skipped += result.skipped
        guard isMove else { return appendTrashCreated(final) }

        let identity = ItemIdentity(item: final)
        beforeRemovingOriginals?(item.source)
        let removal = OriginalRemover.remove(result, copy: final, identity: identity)
        if removal != .all { outcome.keptOriginals.append(item.source) }
        // With the original complete, undo only takes the copy away; otherwise it moves it back.
        if request.kind == .receive || removal == .none { return appendTrashCreated(final) }
        if let stamp = try? FileStamp.read(final) {
            outcome.undo.append(.moveBack(now: final, original: item.source, stamp: stamp))
        }
        if removal == .all { outcome.moved.append((from: item.source, to: final)) }
    }

    /// Left out when the stamp cannot be read: the transfer is done, only its undo is missing.
    private func appendTrashCreated(_ url: URL) {
        if let stamp = try? TreeStamp.read(url) { outcome.undo.append(.trashCreated(url, stamp: stamp)) }
    }
}
