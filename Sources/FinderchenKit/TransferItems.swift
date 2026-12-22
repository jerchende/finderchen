import Darwin
import Foundation

/// One planned item at a time: the source must still be what was planned, then the target decides between
/// placing, merging and skipping.
extension Transfer {
    func transfer(_ planned: PlannedItem, isTop: Bool) throws {
        try control.checkpoint()
        switch planned.decision {
        case .skip:
            return countItem()
        case .stay:
            if isTop {
                outcome.placed.append(planned.source.url)
                outcome.placedSources.append(planned.source.url)
            }
            return countItem()
        default:
            break
        }
        guard let item = try confirmSource(planned) else { return skip(planned.source.url) }
        if case .copyBeside = item.decision { return try place(item, choice: .plain, isTop: isTop) }

        let target = item.target
        let found = try answering { () -> Found in
            guard let info = FileChecks.info(target.path) else { return .free }
            // Whatever comes second beside an item of this transfer stays beside it.
            if isOwn(target, info: info) { return .chosen(.keepBoth, Identity(info), [:]) }
            let identity = Identity(info)
            // The answer from `prepare` holds only for the very item the user saw.
            if case .answered(let choice, target: identity, children: let children) = item.decision {
                return .chosen(choice, identity, children)
            }
            guard let sourceInfo = FileChecks.info(item.source.path) else {
                throw FileFailure(url: item.source.url, errno: errno)
            }
            let choice = try askLater(source: item.source.url, sourceInfo: sourceInfo, target: target, targetInfo: info)
            return .chosen(choice, identity, [:])
        }
        guard let found, !found.isSkip else { return skip(item.source.url) }
        // The question may have taken a while: the source must still be the item the user saw. Another one
        // is asked about afresh.
        guard let current = try confirmSource(item) else { return skip(item.source.url) }
        guard current.identity == item.identity, current.isFolder == item.isFolder else {
            return try transferAfresh(current, isTop: isTop)
        }
        switch found {
        case .free:
            try place(item, choice: .plain, isTop: isTop)
        case .chosen(.skip, _, _):
            skip(item.source.url)
        case .chosen(.merge, let identity, let children):
            try merge(item, into: identity, children: children, isTop: isTop)
        case .chosen(.keepBoth, _, _):
            try place(item, choice: .keepBoth, isTop: isTop)
        case .chosen(.replace, let identity, _):
            try place(item, choice: .replace(identity), isTop: isTop)
        }
    }

    /// The source changed after a question: the item as it is now, looked at as if nothing was answered.
    func transferAfresh(_ item: PlannedItem, isTop: Bool) throws {
        var fresh = item
        if let now = FileChecks.info(item.source.path) {
            fresh.identity = Identity(now)
            fresh.isFolder = FileChecks.isFolder(now)
        }
        if case .copyBeside = item.decision {} else { fresh.decision = .place }
        try transfer(fresh, isTop: isTop)
    }

    enum Found {
        case free
        case chosen(ConflictChoice, Identity, [String: PlannedItem])

        var isSkip: Bool {
            if case .chosen(.skip, _, _) = self { return true }
            return false
        }
    }

    func skip(_ url: URL) {
        outcome.skipped.append(url)
        countItem()
    }

    /// The planned item, or after a retry the item as it is now with no earlier answer; `nil` when skipped.
    private func confirmSource(_ planned: PlannedItem) throws -> PlannedItem? {
        var item = planned
        while true {
            try control.checkpoint()
            let info = FileChecks.info(item.source.path)
            if let info, Identity(info) == item.identity, FileChecks.isFolder(info) == item.isFolder { return item }
            let failure = info == nil ? FileFailure(url: item.source.url, errno: errno)
                : FileFailure(url: item.source.url, reason: .changed)
            if case .skip = try ask(failure) { return nil }
            if let now = FileChecks.info(item.source.path) {
                item.identity = Identity(now)
                item.isFolder = FileChecks.isFolder(now)
                if case .answered = item.decision { item.decision = .place }
            }
        }
    }

    /// Puts the children of a folder into the folder of the same name, one by one, each with its own conflicts.
    /// Both folders are listed and checked through descriptors that never follow a link. A move removes the
    /// emptied source folder afterwards.
    private func merge(_ item: PlannedItem, into targetIdentity: Identity, children: [String: PlannedItem], isTop: Bool) throws {
        let target = item.target
        var listed: [ListedItem] = []
        while true {
            do {
                _ = try FileChecks.list(target, expected: targetIdentity)
                listed = companions.withoutAttributes(
                    try FileChecks.list(item.source, expected: item.identity), in: item.source.path) { $0.name }
                break
            } catch let failure as FileFailure {
                if case .skip = try ask(failure) { return skip(item.source.url) }
                // Looked at afresh, without the earlier answer.
                var fresh = item
                fresh.decision = .place
                if let info = FileChecks.info(item.source.path) {
                    fresh.identity = Identity(info)
                    fresh.isFolder = FileChecks.isFolder(info)
                }
                return try transfer(fresh, isTop: isTop)
            }
        }
        for entry in listed {
            let child = children[entry.name]
                ?? PlannedItem(
                    source: item.source.child(entry.name), name: entry.name, folder: target,
                    identity: Identity(entry.info), isFolder: FileChecks.isFolder(entry.info), decision: .place)
            try transfer(child, isTop: false)
        }
        if isTop { outcome.placed.append(target.url) }
        guard isMove else { return }
        let group = openUndoGroup()
        if pendingRemovals.isEmpty {
            removeEmptied(item.storedSource, group: group)
        } else {
            // Its children's originals are still waiting for the sync.
            pendingRemovals.append(.emptiedFolder(item.storedSource, group: group))
        }
    }

    /// Fails while anything is left in it: skipped or kept children, or new ones. The folder also stays when a "._"
    /// file of the user's beside it would go with it.
    func removeEmptied(_ folder: ItemPath, group: Int) {
        guard companions.foreign(of: folder.path) == nil else {
            if OwnTree.names(in: folder.path)?.isEmpty == true { outcome.keptOriginals.append(folder.url) }
            return
        }
        if rmdir(folder.path) == 0, request.kind == .move {
            undoGroups[group].append(.recreateFolder(folder.url, path: folder.path))
        }
    }
}
