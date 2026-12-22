import Darwin
import Foundation

/// Placing one item: a copy is completed under a partial name first, a move within a volume keeps the item at
/// its source until its new name is certain. Only then does an old item leave its place. Names are built from
/// the stored names, so they keep their bytes.
extension Transfer {
    enum Choice {
        case plain, keepBoth
        /// Instead of the old item with this identity.
        case replace(Identity)
    }

    /// The new item, ready to take its name.
    enum Ready {
        case copy(StagedCopy, bytes: Int64)
        case original(ItemPath)

        var item: ItemPath {
            switch self {
            case .copy(let staged, _): return staged.item
            case .original(let item): return item
            }
        }
    }

    enum Placement {
        case placed(ItemPath)
        /// The name is taken by an item the user has not answered for.
        case taken(ItemPath, stat)
        /// The old item is gone: the plain name is free.
        case free
        /// The name is free or was to be replaced, but a "._" file of the user's beside it would be lost with it.
        case besideCompanion
        /// A generated name got taken in the meantime: make the next one.
        case retryName
        case skipped
    }

    func place(_ item: PlannedItem, choice initial: Choice, isTop: Bool) throws {
        var choice = initial
        var ready: Ready?
        var forceCopy = false
        /// An old item held for deletion whose replacement could not take its name yet.
        var hold: Hold?
        let group = openUndoGroup()
        do {
            for _ in 0..<1000 {
                try control.checkpoint()
                if ready == nil {
                    let attempt: Ready??
                    do {
                        attempt = try answering({ try stage(item, forceCopy: forceCopy) })
                    } catch is SourceChanged {
                        return try transferAfresh(item, isTop: isTop)
                    }
                    guard let staged = attempt, let staged else { return skip(item.source.url) }
                    ready = staged
                    if case .copy(let copy, _) = staged { afterStaging?(copy.item.url) }
                }
                guard let current = ready else { continue }
                try control.checkpoint()  // a cancel before the final name leaves nothing behind
                if case .original = current {
                    let info = FileChecks.info(item.source.path)
                    // The rename takes what lies there: only the planned item, never under its answer another.
                    if info.map(Identity.init) != item.identity {
                        let failure = info == nil ? FileFailure(url: item.source.url, errno: errno)
                            : FileFailure(url: item.source.url, reason: .changed)
                        if case .skip = try ask(failure) { return discardAndSkip(item, ready: current) }
                        ready = nil
                        return try transferAfresh(item, isTop: isTop)
                    }
                }
                let placement: Placement
                do {
                    if let pending = hold {
                        hold = nil
                        placement = try finishHeld(pending, with: current, item: item, hold: &hold)
                            ?? put(current, item, choice, group: group, hold: &hold)
                    } else {
                        placement = try put(current, item, choice, group: group, hold: &hold)
                    }
                } catch is SourceChanged {
                    // The original changed after the last look: it is never renamed under this answer.
                    ready = nil
                    return try transferAfresh(item, isTop: isTop)
                } catch let failure as FileFailure {
                    if case .original = current, failure.reason == .other(EXDEV) {
                        forceCopy = true  // another volume after all: copy and remove instead
                        ready = nil
                        continue
                    }
                    if case .skip = try ask(failure) { return discardAndSkip(item, ready: current) }
                    continue
                }
                switch placement {
                case .placed(let final):
                    ready = nil  // it has its name now: nothing to discard whatever happens next
                    return try finish(current, at: final, item: item, isTop: isTop, group: group)
                case .retryName:
                    continue
                case .free:
                    choice = .plain
                case .besideCompanion:
                    choice = .keepBoth  // the next free name, also instead of replacing
                case .skipped:
                    return discardAndSkip(item, ready: current)
                case .taken(let target, let info):
                    if isOwn(target, info: info) {
                        choice = .keepBoth
                        continue
                    }
                    // The new item as it is now: a finished copy is asked about, not thrown away.
                    guard let now = FileChecks.info(current.item.path) else {
                        if case .skip = try ask(FileFailure(url: item.source.url, errno: errno)) {
                            return discardAndSkip(item, ready: current)
                        }
                        continue
                    }
                    let answer = try askLater(source: item.source.url, sourceInfo: now, target: target, targetInfo: info)
                    switch answer {
                    case .skip: return discardAndSkip(item, ready: current)
                    case .replace: choice = .replace(Identity(info))
                    // The new item is complete already; a merge cannot use it, so both are kept.
                    case .keepBoth, .merge: choice = .keepBoth
                    }
                }
            }
            throw FileFailure(url: item.target.url, reason: .taken)
        } catch {
            if let ready { discard(ready) }
            throw error
        }
    }

    private func discardAndSkip(_ item: PlannedItem, ready: Ready) {
        discard(ready)
        skip(item.source.url)
    }

    // MARK: - Staging

    /// A copy (also a move across volumes) is made complete under a partial name; a move within a volume
    /// uses the item where it is. `nil` when the copy of the item itself was skipped.
    private func stage(_ item: PlannedItem, forceCopy: Bool) throws -> Ready? {
        let copying = request.kind == .copy || forceCopy || !environment.isSameVolume(item.source.url, item.folder.url)
        guard copying else { return .original(item.source) }
        try syncIfDue(before: item.source)
        var bytes: Int64 = 0
        var copier = TreeCopier(
            control: control,
            onBytes: { amount in
                bytes += amount
                self.addBytes(amount)
            },
            onFailure: { failure in
                let choice = self.decider.handle(failure)
                if case .cancel = choice { self.cancellingFailure = failure }
                return choice
            })
        copier.companions = companions
        let staging = try StagedCopy.make(
            item.source.path, shown: item.source.url, expected: item.identity, into: item.folder,
            partials: environment.partials, copier: copier, retry: environment.ownStepRetry(control))
        switch staging {
        case .skipped(let skipped):
            outcome.skipped += skipped.filter { $0.path != item.source.url.path }
            return nil
        case .staged(let staged):
            return .copy(staged, bytes: bytes)
        }
    }

    /// Removes a copy that will not be placed.
    func discard(_ ready: Ready) {
        guard case .copy(let staged, let bytes) = ready else { return }
        staged.discard(environment.partials)
        addBytes(-bytes)
    }

    // MARK: - Names

    private func put(_ ready: Ready, _ item: PlannedItem, _ choice: Choice, group: Int, hold: inout Hold?) throws -> Placement {
        let isFolder = FileChecks.info(ready.item.path).map { FileChecks.kind(named: item.name, info: $0) == .folder } ?? false
        let isTaken = { (name: String) in self.isTaken(item.folder.child(name)) }
        switch choice {
        case .replace(let expected):
            return try replace(item, expected: expected, with: ready, group: group, hold: &hold)
        case .keepBoth:
            let name = FileNames.numberedName(of: item.name, isFolder: isFolder, isTaken: isTaken)
            return try move(ready, item, to: item.folder.child(name), renumber: true)
        case .plain:
            if case .copyBeside = item.decision {
                let name = FileNames.copyName(of: item.name, isFolder: isFolder, isTaken: isTaken)
                return try move(ready, item, to: item.folder.child(name), renumber: true)
            }
            return try move(ready, item, to: item.target, renumber: false)
        }
    }

    /// For a name we choose: also taken when a "._" file of the user's belongs to it (`Companions`).
    func isTaken(_ item: ItemPath) -> Bool {
        FileChecks.info(item.path) != nil || companions.foreign(of: item.path) != nil
    }

    /// The only rename that gives the new item its final name. A move within a volume renames the user's
    /// original, so what lies at its path is compared with the planned item directly before; another item
    /// throws `SourceChanged`, which `place` answers by looking at it afresh. A copy is our partial: its name
    /// comes from `PartialNames` and only this transfer writes there: its rename is tried again when refused for
    /// a moment (R46), and a failure of it names the item the user copies.
    /// A "._" file of the user's that belongs to the name makes it taken, also one that came in the last moment.
    func takeName(_ ready: Ready, of item: PlannedItem, at target: String) throws {
        try requireSource(ready, of: item)
        try companions.requireNone(of: target)
        guard case .copy(let staged, _) = ready else { return try FileMover.move(path: ready.item.path, to: target) }
        do {
            try FileMover.moveOwnPartial(path: staged.item.path, to: target, retry: environment.ownStepRetry(control))
        } catch var failure as FileFailure {
            if failure.url.path == staged.item.path { failure.url = item.source.url }
            throw failure
        }
    }

    /// For a move within a volume: the original must still be the planned item.
    func requireSource(_ ready: Ready, of item: PlannedItem) throws {
        guard case .original = ready, Identity(path: item.source.path) != item.identity else { return }
        throw SourceChanged()
    }

    private func move(_ ready: Ready, _ item: PlannedItem, to target: ItemPath, renumber: Bool) throws -> Placement {
        do {
            try takeName(ready, of: item, at: target.path)
            return .placed(target)
        } catch let failure as FileFailure where failure.reason == .taken {
            if renumber { return .retryName }
            if let info = FileChecks.info(target.path) { return .taken(target, info) }
            return companions.foreign(of: target.path) != nil ? .besideCompanion : .retryName
        }
    }

    // MARK: - Replacing

    /// The new item is complete; the old one goes to the Trash, then the new one takes its name. If that
    /// fails, the old one comes back before the failure is reported.
    private func replace(
        _ item: PlannedItem, expected: Identity, with ready: Ready, group: Int, hold: inout Hold?
    ) throws -> Placement {
        let old = item.target
        guard let info = FileChecks.info(old.path) else { return .free }
        // Only the very item the user agreed to replace, and never one this transfer placed.
        guard Identity(info) == expected, !isOwn(old, info: info) else { return .taken(old, info) }
        if containsSource(expected) { throw FileFailure(url: old.url, reason: .containsSource) }
        // The old item would take a "._" file of the user's along, and the new one would destroy it.
        if companions.foreign(of: old.path) != nil { return .besideCompanion }
        // No question between the look above and the Trash: what goes there is what was looked at.
        let trashed: URL
        do {
            trashed = try environment.trasher.trash(old.url)
        } catch let failure as FileFailure where failure.reason == .noTrash {
            return try replaceForGood(item, expected: expected, with: ready, hold: &hold)
        }
        let oldStamp = try? FileStamp.read(trashed)
        beforeTakingOldName?(old.url)
        do {
            try takeName(ready, of: item, at: old.path)
        } catch {
            // Still in the Trash when it cannot come back: then undo can bring it. Own: it just came out of
            // the Trash, and RENAME_EXCL keeps anything that took the name meanwhile.
            if !moveBack(trashed.path, to: old.path), let oldStamp {
                undoGroups[group].append(
                    .moveBack(
                        now: trashed, original: old.url, originalPath: old.path, stamp: oldStamp,
                        folder: environment.identity(ofFolderOf: old.path)))
            }
            // A "._" file of the user's came in this moment: the old item is where it was to go, the new one takes
            // the next free name.
            if (error as? FileFailure)?.reason == .taken, companions.foreign(of: old.path) != nil { return .besideCompanion }
            throw error
        }
        if let oldStamp {
            undoGroups[group].append(
                .moveBack(
                    now: trashed, original: old.url, originalPath: old.path, stamp: oldStamp,
                    folder: environment.identity(ofFolderOf: old.path)))
        }
        return .placed(old)
    }

    /// An old item goes back to its name while nothing took it meanwhile.
    func moveBack(_ path: String, to name: String) -> Bool {
        guard companions.foreign(of: name) == nil else { return false }
        return (try? FileMover.move(path: path, to: name)) != nil
    }
}
