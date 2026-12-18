import Darwin
import Foundation

/// The end of a move across volumes: the originals go only once the copy has its final name and is on the
/// disk, and only what is still exactly what was copied. Never deletes recursively.
enum OriginalRemover {
    enum Removal {
        case all, some, none
    }

    /// `copy` is the placed copy of the original at `source` with the identity it had right after it was
    /// placed; its volume is synced.
    /// `folders` are the lines of the removed folders by place inside the tree ("" for the item itself): the
    /// identity of each, read right before it went, and of its copy; `folderIdentity` reads one (one stat and one
    /// look at the volume per folder and side).
    static func remove(
        _ result: CopyResult, source: URL, copy: ItemPath, identity: Identity?,
        folderIdentity: (String) -> FolderIdentity? = { _ in nil }
    ) -> (removal: Removal, folders: [String: FolderLine]) {
        // Something below was not copied: the whole original stays.
        guard result.skipped.isEmpty, let identity, Identity(path: copy.path) == identity else { return (.none, [:]) }
        let root = Array(source.path.utf8)
        var removed = false
        var kept = false
        var folders: [String: FolderLine] = [:]
        // Children before their folders. Folder dates change as children go, so `rmdir` is their only check.
        for entry in result.entries.reversed() {
            errno = 0
            let gone: Bool
            if entry.isFolder {
                let path = Array(entry.source.path.utf8)
                let place = path.starts(with: root) ? String(decoding: path[root.count...], as: UTF8.self) : nil
                let before = folderIdentity(entry.source.path)
                gone = rmdir(entry.source.path) == 0
                // Kept also where an identity cannot be read: then the steps bound to it go by path (R44).
                if gone, let place {
                    folders[place] = FolderLine(old: before, copy: folderIdentity(copy.path + place))
                }
            } else {
                gone = unlinkIfCopied(entry, root: root, copy: copy)
            }
            // Already gone counts as gone: on ExFAT a file takes its "._" companion with it.
            if gone || errno == ENOENT { removed = true } else { kept = true }
        }
        return (!kept ? .all : removed ? .some : .none, folders)
    }

    /// Unlinks an original file that is unchanged and whose place in the copy still holds something of its
    /// kind and size: a copy that lost a child since it was made keeps that child's original.
    private static func unlinkIfCopied(_ entry: CopiedEntry, root: [UInt8], copy: ItemPath) -> Bool {
        guard let info = FileChecks.info(entry.source) else { return false }  // ENOENT: gone already
        let path = Array(entry.source.path.utf8)
        guard FileStamp(info) == entry.stamp, path.starts(with: root),
            let counterpart = FileChecks.info(copy.url.path + String(decoding: path[root.count...], as: UTF8.self)),
            counterpart.st_mode & S_IFMT == info.st_mode & S_IFMT, counterpart.st_size == info.st_size
        else {
            errno = 0  // kept, whatever the look at the copy said
            return false
        }
        return unlink(entry.source.path) == 0
    }
}

/// A finished item of a move across volumes, or an emptied folder, waiting for the next sync. Shared by
/// transfers and undo.
enum PendingRemoval {
    /// `source` carries the stored name, for the undo step.
    case original(
        result: CopyResult, source: ItemPath, copy: ItemPath, identity: Identity?, stamp: FileStamp?, group: Int,
        volume: Volume)
    case emptiedFolder(ItemPath, group: Int)

    /// Where a copy really lies: a merge into a mount point puts children on another volume than the
    /// target folder of the request.
    struct Volume {
        let device: Int32
        /// The folder the copy lies in; syncing it syncs its volume.
        let folder: ItemPath
    }

    /// `sync_volume_np` with a full sync; answers 0 or an error code.
    static let fullSync: (String) -> Int32 = { path in
        let code = sync_volume_np(path, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT)
        return code == -1 ? errno : code
    }

    /// The volumes that the copies of a batch lie on, each once.
    static func volumes(of pending: [PendingRemoval]) -> [Volume] {
        var volumes: [Volume] = []
        for case .original(_, _, _, _, _, _, let volume) in pending
        where !volumes.contains(where: { $0.device == volume.device }) {
            volumes.append(volume)
        }
        return volumes
    }

    /// Syncs only the volume the copies were placed on: anything mounted there since is another one.
    static func sync(_ volume: Volume, with syncVolume: (String) -> Int32) -> Int32 {
        FileChecks.folderDevice(volume.folder.path) == volume.device ? syncVolume(volume.folder.path) : ENODEV
    }

    /// Whether a sync answer means the copies are written. Network volumes cannot sync on request.
    static func isWritten(_ code: Int32) -> Bool { code == 0 || code == ENOTSUP }
}

extension Transfer {
    /// After the final rename: root flags, then the undo step from what lies there now (ExFAT changes inode
    /// numbers while writing). A move across volumes waits for the sync before its originals go.
    func finish(_ ready: Ready, at final: ItemPath, item: PlannedItem, isTop: Bool, group: Int) throws {
        if isTop {
            outcome.placed.append(final.url)
            outcome.placedSources.append(item.source.url)
        }
        defer { countItem() }
        guard case .copy(let staged, _) = ready else {
            rememberOwn(final, identity: Identity(path: final.path))
            if request.kind == .receive {
                appendTrashCreated(final.url, group: group)
            } else {
                if let stamp = try? FileStamp.read(final.url) {
                    undoGroups[group].append(
                        .moveBack(
                            now: final.url, original: item.source.url, originalPath: item.storedSource.path, stamp: stamp,
                            folder: environment.identity(ofFolderOf: item.storedSource.path)))
                }
                outcome.moved.append((from: item.source.url, to: final.url))
            }
            return
        }
        staged.finish(at: final.path, environment.partials)
        let result = staged.result
        outcome.skipped += result.skipped
        let identity = Identity(path: final.path)
        rememberOwn(final, identity: identity)
        guard isMove else { return appendTrashCreated(final.url, group: group) }

        beforeRemovingOriginals?(item.source.url)
        let device = FileChecks.info(final.path)?.st_dev ?? FileChecks.folderDevice(item.folder.path) ?? -1
        pendingRemovals.append(
            .original(
                result: result, source: item.storedSource, copy: final, identity: identity,
                stamp: try? FileStamp.read(final.url), group: group,
                volume: PendingRemoval.Volume(device: device, folder: item.folder)))
        // One sync for many items: a sync per file would make large moves crawl.
        if now().timeIntervalSince(lastSync) >= syncInterval { try removeOriginals(asking: true) }
    }

    /// Before an item is copied: what waits is synced and removed when a second has passed or this item is
    /// large, so originals do not wait for the whole of a long copy.
    func syncIfDue(before source: ItemPath) throws {
        guard !pendingRemovals.isEmpty else { return }
        if now().timeIntervalSince(lastSync) >= syncInterval
            || FileChecks.regularBytes(source.path, limit: Self.largeCopy) > Self.largeCopy
        {
            try removeOriginals(asking: true)
        }
    }

    /// Syncs every volume that copies of the batch lie on, once, and removes the originals of everything
    /// finished since the last time. A failed sync keeps the originals on that volume; with `asking` it goes
    /// through the decider first.
    func removeOriginals(asking: Bool) throws {
        guard !pendingRemovals.isEmpty else { return }
        let volumes = PendingRemoval.volumes(of: pendingRemovals)
        var synced: Set<Int32> = []
        var cancelled = false
        for volume in volumes where !cancelled {
            if sync(volume, asking: asking, cancelled: &cancelled) { synced.insert(volume.device) }
        }
        let pending = pendingRemovals
        pendingRemovals = []
        lastSync = now()
        for entry in pending {
            switch entry {
            case .original(let result, let source, let copy, let identity, let stamp, let group, let volume):
                let (removal, folders) =
                    synced.contains(volume.device)
                    ? OriginalRemover.remove(
                        result, source: source.url, copy: copy, identity: identity,
                        folderIdentity: environment.folderIdentity)
                    : (.none, [:])
                if removal == .all, stamp != nil, request.kind != .receive, !folders.isEmpty {
                    outcome.folderTrees[Transfer.pathKey(source.path)] = folders
                }
                record(removal, source: source, copy: copy, stamp: stamp, group: group)
            case .emptiedFolder(let folder, let group):
                removeEmptied(folder, group: group)
            }
        }
        if cancelled { throw Cancelled() }
    }

    /// Network volumes cannot sync on request; they count as written.
    private func sync(_ volume: PendingRemoval.Volume, asking: Bool, cancelled: inout Bool) -> Bool {
        let attempt = { PendingRemoval.sync(volume, with: self.syncVolume) }
        var code = attempt()
        while asking, code != 0, code != ENOTSUP {
            let failure = FileFailure(url: volume.folder.url, errno: code)
            let choice = decider.handle(failure)
            if case .retry = choice {
                code = attempt()
                continue
            }
            if case .cancel = choice {
                cancellingFailure = failure
                cancelled = true
            }
            break
        }
        return PendingRemoval.isWritten(code)
    }

    /// With the original complete, undo only takes the copy away; with nothing left of it, it moves the item
    /// back; with a part left, there is no undo for the item at all (also not for an old item it replaced).
    private func record(_ removal: OriginalRemover.Removal, source: ItemPath, copy: ItemPath, stamp: FileStamp?, group: Int) {
        if removal != .all { outcome.keptOriginals.append(source.url) }
        switch removal {
        case .some:
            undoGroups[group] = []
        case .none:
            appendTrashCreated(copy.url, group: group)
        case .all:
            if request.kind == .receive {
                appendTrashCreated(copy.url, group: group)
            } else {
                if let stamp {
                    undoGroups[group].append(
                        .moveBack(
                            now: copy.url, original: source.url, originalPath: source.path, stamp: stamp,
                            folder: environment.identity(ofFolderOf: source.path)))
                }
                outcome.moved.append((from: source.url, to: copy.url))
            }
        }
    }

    /// Left out when the stamp cannot be read: the transfer is done, only its undo is missing.
    private func appendTrashCreated(_ url: URL, group: Int) {
        if let stamp = try? TreeStamp.read(url) { undoGroups[group].append(.trashCreated(url, stamp: stamp)) }
    }
}
