import Darwin
import Foundation

/// Placing one item: a copy is completed under a partial name first, a move within a volume keeps the item at
/// its source until its new name is certain. Only then does an old item leave its place.
extension Transfer {
    /// The new item, ready to take its name.
    enum Ready {
        case copy(URL, partial: String, result: CopyResult, identity: ItemIdentity, bytes: Int64)
        case original(URL)

        var url: URL {
            switch self {
            case .copy(let url, _, _, _, _): return url
            case .original(let url): return url
            }
        }
    }

    enum Placement {
        case placed(URL)
        /// The name is taken by an item the user has not answered for.
        case taken(URL, stat)
        /// The old item is gone: the plain name is free.
        case free
        /// A generated name got taken in the meantime: make the next one.
        case retryName
        case skipped
    }

    /// Places one item under its own name (`choice` nil), a numbered one (keep both), or instead of the old
    /// item with the given identity (replace).
    func place(_ item: PlannedItem, choice initial: (ConflictChoice, ItemIdentity)?, isTop: Bool) throws {
        var choice = initial
        var ready: Ready?
        var forceCopy = false
        do {
            for _ in 0..<1000 {
                try control.checkpoint()
                if ready == nil {
                    guard let staged = try answering({ try stage(item, forceCopy: forceCopy) }), let staged else {
                        return skip(item, ready: nil)
                    }
                    ready = staged
                }
                guard let current = ready else { continue }
                try control.checkpoint()  // a cancel before the final name leaves nothing behind
                let placement: Placement
                do {
                    placement = try put(current, item, choice)
                } catch let failure as FileFailure {
                    if case .original = current, failure.reason == .other(EXDEV) {
                        forceCopy = true  // another volume after all: copy and remove instead
                        ready = nil
                        continue
                    }
                    if case .skip = try ask(failure) { return skip(item, ready: current) }
                    continue
                }
                switch placement {
                case .placed(let final):
                    return finish(current, at: final, item: item, isTop: isTop)
                case .retryName:
                    continue
                case .free:
                    choice = nil
                case .skipped:
                    return skip(item, ready: current)
                case .taken(let target, let info):
                    let answer = try askLater(source: item.source, target: target, targetInfo: info)
                    if answer == .skip { return skip(item, ready: current) }
                    // The new item is complete already; a merge cannot use it, so both are kept.
                    choice = (answer == .merge ? .keepBoth : answer, ItemIdentity(info))
                }
            }
            throw FileFailure(url: item.target, reason: .taken)
        } catch {
            if let ready { discard(ready) }
            throw error
        }
    }

    private func skip(_ item: PlannedItem, ready: Ready?) {
        if let ready { discard(ready) }
        outcome.skipped.append(item.source)
        countItem()
    }

    // MARK: - Staging

    /// A copy (also a move across volumes) is made complete under a partial name; a move within a volume
    /// uses the item where it is. `nil` when the copy of the item itself was skipped.
    private func stage(_ item: PlannedItem, forceCopy: Bool) throws -> Ready? {
        let copying = request.kind == .copy || forceCopy || !environment.isSameVolume(item.source, item.folder)
        guard copying else { return .original(item.source) }
        let name = environment.partials.make()
        let partial = item.folder.appendingPathComponent(name, isDirectory: false)
        var bytes: Int64 = 0
        let copier = TreeCopier(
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
        let result: CopyResult
        do {
            result = try copier.copy(item.source, to: partial)
        } catch {
            environment.partials.release(name)  // the copier leaves nothing behind when it throws
            throw error
        }
        guard !result.entries.isEmpty, let identity = ItemIdentity(item: partial) else {
            // The item itself was skipped. The name stays registered while anything lies under it.
            if FileChecks.info(partial) == nil { environment.partials.release(name) }
            outcome.skipped += result.skipped.filter { $0.path != item.source.path }
            return nil
        }
        return .copy(partial, partial: name, result: result, identity: identity, bytes: bytes)
    }

    /// Removes a copy that will not be placed.
    private func discard(_ ready: Ready) {
        guard case .copy(let url, let name, _, let identity, let bytes) = ready else { return }
        if OwnTree.remove(url, identity: identity) { environment.partials.release(name) }
        addBytes(-bytes)
    }

    // MARK: - Names

    private func put(_ ready: Ready, _ item: PlannedItem, _ choice: (ConflictChoice, ItemIdentity)?) throws -> Placement {
        let isFolder = FileChecks.info(ready.url).map { FileChecks.kind(of: item.source, info: $0) == .folder } ?? false
        let isTaken = { (name: String) in FileChecks.info(item.folder.appendingPathComponent(name, isDirectory: false)) != nil }
        switch choice?.0 {
        case .replace?:
            return try replace(item, expected: choice!.1, with: ready)
        case .keepBoth?:
            let name = FileNames.numberedName(of: item.name, isFolder: isFolder, isTaken: isTaken)
            return try move(ready.url, to: item.folder.appendingPathComponent(name, isDirectory: false), renumber: true)
        default:
            if case .copyBeside = item.decision {
                let name = FileNames.copyName(of: item.name, isFolder: isFolder, isTaken: isTaken)
                return try move(ready.url, to: item.folder.appendingPathComponent(name, isDirectory: false), renumber: true)
            }
            return try move(ready.url, to: item.target, renumber: false)
        }
    }

    private func move(_ from: URL, to target: URL, renumber: Bool) throws -> Placement {
        do {
            try FileMover.move(from, to: target)
            return .placed(target)
        } catch let failure as FileFailure where failure.reason == .taken {
            guard !renumber, let info = FileChecks.info(target) else { return .retryName }
            return .taken(target, info)
        }
    }

    // MARK: - Replacing

    /// The new item is complete; the old one goes to the Trash, then the new one takes its name. If that
    /// fails, the old one comes back before the failure is reported.
    private func replace(_ item: PlannedItem, expected: ItemIdentity, with ready: Ready) throws -> Placement {
        let old = item.target
        guard let info = FileChecks.info(old) else { return .free }
        // Only the very item the user agreed to replace.
        guard ItemIdentity(info) == expected else { return .taken(old, info) }
        if containsSource(expected) { throw FileFailure(url: old, reason: .containsSource) }
        let trashed: URL
        do {
            trashed = try environment.trasher.trash(old)
        } catch let failure as FileFailure where failure.reason == .noTrash {
            return try replaceForGood(old, in: item.folder, with: ready)
        }
        let oldStamp = try? FileStamp.read(trashed)
        do {
            try FileMover.move(ready.url, to: old)
        } catch {
            // Still in the Trash when it cannot come back: then undo can bring it.
            if (try? FileMover.move(trashed, to: old)) == nil, let oldStamp {
                outcome.undo.append(.moveBack(now: trashed, original: old, stamp: oldStamp))
            }
            throw error
        }
        if let oldStamp { outcome.undo.append(.moveBack(now: trashed, original: old, stamp: oldStamp)) }
        return .placed(old)
    }

    /// A volume without Trash: only with the user's consent. The old item waits under a partial name until
    /// the new one has its place, and is deleted only then.
    private func replaceForGood(_ old: URL, in folder: URL, with ready: Ready) throws -> Placement {
        guard decider.confirmPermanentDeletion(of: [old]) else { return .skipped }
        let holdName = environment.partials.make()
        let hold = folder.appendingPathComponent(holdName, isDirectory: false)
        do {
            try FileMover.move(old, to: hold)
        } catch {
            environment.partials.release(holdName)
            throw error
        }
        do {
            try FileMover.move(ready.url, to: old)
        } catch {
            restore(hold, partial: holdName, to: old)
            throw error
        }
        if let identity = ItemIdentity(item: hold), OwnTree.remove(hold, identity: identity) {
            environment.partials.release(holdName)
        }
        return .placed(old)
    }

    /// Brings a held old item back to its name, or next to it, so that it never stays under a partial name
    /// that a later cleanup would delete.
    private func restore(_ hold: URL, partial: String, to old: URL) {
        let folder = old.deletingLastPathComponent()
        let isFolder = FileChecks.info(hold).map { FileChecks.kind(of: old, info: $0) == .folder } ?? false
        if (try? FileMover.move(hold, to: old)) != nil { return environment.partials.release(partial) }
        for _ in 0..<100 {
            let name = FileNames.numberedName(of: old.lastPathComponent, isFolder: isFolder) {
                FileChecks.info(folder.appendingPathComponent($0, isDirectory: false)) != nil
            }
            if (try? FileMover.move(hold, to: folder.appendingPathComponent(name, isDirectory: false))) != nil {
                return environment.partials.release(partial)
            }
        }
        // Still held: its name stays registered as in use, so no cleanup of this process removes it.
    }
}
