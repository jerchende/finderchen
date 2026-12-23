import Darwin
import Foundation

/// An old item as the user agreed to lose it: identity plus contents (kind, size and date of a file, the
/// tree stamp of a folder), so that a swapped or edited item is never deleted in its place.
struct AgreedItem {
    let identity: Identity
    let isFolder: Bool
    let contents: Data

    /// `nil` when it is not there or its contents cannot be read: then it cannot be checked, so it stays.
    init?(_ item: ItemPath) {
        guard let info = FileChecks.info(item.path), let stamp = try? TreeStamp.read(item.url) else { return nil }
        identity = Identity(info)
        isFolder = FileChecks.isFolder(info)
        contents = stamp.digest
    }

    /// The same item at `item`. A rename may change the inode number on ExFAT, so after one only the
    /// contents are compared.
    func matches(_ item: ItemPath, sameIdentity: Bool) -> Bool {
        guard let now = AgreedItem(item) else { return false }
        return now.contents == contents && now.isFolder == isFolder && (!sameIdentity || now.identity == identity)
    }
}

/// An old item held beside its name under a visible numbered name until the new item has its place.
struct Hold {
    let item: ItemPath
    /// Read right after it was moved there.
    let identity: Identity
    let agreed: AgreedItem
}

/// Replacing on a volume without Trash: only with the user's consent, and only the very item they agreed to.
extension Transfer {
    /// The old item waits beside the target under a visible numbered name until the new one has its place, and
    /// is deleted only then. Whatever stops halfway, nothing is hidden or left for a cleanup to take.
    func replaceForGood(_ item: PlannedItem, expected: Identity, with ready: Ready, hold: inout Hold?) throws -> Placement {
        let old = item.target
        guard let agreed = AgreedItem(old), agreed.identity == expected else { return lookAgain(old) }
        try requireNoVolume(in: old)
        guard decider.confirmPermanentDeletion(of: [old.url]) else { return .skipped }
        // The dialog took its time. First the new item: another one at its path is looked at afresh, and the
        // old item is neither held nor deleted for it. Then the old one: only what was shown may go.
        try requireSource(ready, of: item)
        guard agreed.matches(old, sameIdentity: true) else { return lookAgain(old) }
        if companions.foreign(of: old.path) != nil { return .besideCompanion }
        try requireNoVolume(in: old)

        let isFolder = agreed.isFolder
        let holdName = FileNames.numberedName(of: item.name, isFolder: isFolder) {
            self.isTaken(item.folder.child($0))
        }
        let place = item.folder.child(holdName)
        // The agreed item, looked at just above with no question since; its contents are compared again below.
        try FileMover.move(path: old.path, to: place.path)
        // Whatever lies there now stays visible unless it is still the agreed item.
        guard let identity = Identity(path: place.path), agreed.matches(place, sameIdentity: false) else {
            // The failure names the item the user knows; `heldAs` says where the old one lies now.
            throw FileFailure(url: old.url, reason: .changed, heldAs: place.url, newIsPlaced: false)
        }
        let held = Hold(item: place, identity: identity, agreed: agreed)
        beforeTakingOldName?(old.url)
        do {
            try takeName(ready, of: item, at: old.path)
        } catch {
            // Also when the source changed: the old item goes back to its name.
            if bringBack(held, to: old) { throw error }
            // A retry finishes the replacement with it while it is unchanged. The failure says where it lies.
            hold = held
            throw FileFailure(
                url: inTheWay(of: old), reason: (error as? FileFailure)?.reason ?? .changed, heldAs: place.url,
                newIsPlaced: false)
        }
        deleteHeld(held)
        return .placed(old)
    }

    /// Before anything moves: a folder a volume is mounted in is not deleted anyway, and once it has another name the
    /// system no longer finds the volume to eject it.
    private func requireNoVolume(in old: ItemPath) throws {
        if let obstacle = FileChecks.deletionObstacle(in: old.path), obstacle.reason == .mountedVolume { throw obstacle }
    }

    /// After a retry: places the new item and deletes the held one as agreed, while it is unchanged. `nil` when
    /// it changed: it stays under its visible name and the item goes the normal way.
    func finishHeld(_ held: Hold, with ready: Ready, item: PlannedItem, hold: inout Hold?) throws -> Placement? {
        guard Identity(path: held.item.path) == held.identity, held.agreed.matches(held.item, sameIdentity: false) else {
            return nil
        }
        beforeTakingOldName?(item.target.url)
        // The name is not to be had again: the new item takes the next free one, and the old one stays where the user
        // was told it lies.
        if companions.foreign(of: item.target.path) != nil { return .besideCompanion }
        do {
            try takeName(ready, of: item, at: item.target.path)
        } catch is SourceChanged {
            // Another item at the source: the old item goes back to its name, or stays visible where it is.
            if bringBack(held, to: item.target) { throw SourceChanged() }
            hold = held
            throw FileFailure(url: item.target.url, reason: .changed, heldAs: held.item.url, newIsPlaced: false)
        } catch {
            hold = held
            throw FileFailure(
                url: inTheWay(of: item.target), reason: (error as? FileFailure)?.reason ?? .other(0), heldAs: held.item.url,
                newIsPlaced: false)
        }
        deleteHeld(held)
        return .placed(item.target)
    }

    /// Deletes the held item only while it is still the one agreed to and nothing in it is locked. Otherwise it
    /// stays visible and the user is told where; the new item keeps its place whatever the answer.
    private func deleteHeld(_ held: Hold) {
        while true {
            guard Identity(path: held.item.path) == held.identity, held.agreed.matches(held.item, sameIdentity: false) else {
                // The new item stands; only skip or cancel are offered, a retry would change nothing.
                let failure = FileFailure(url: held.item.url, reason: .changed, heldAs: held.item.url)
                if case .cancel = decider.handle(failure) {
                    cancellingFailure = failure
                    control.cancel()
                }
                return
            }
            let failure: FileFailure
            if let obstacle = FileChecks.deletionObstacle(in: held.item.path) {
                // The same rule as ⌘⌫ without a Trash: a lock is never taken away and a mounted volume never emptied;
                // a retry after unlocking or ejecting goes on.
                failure = FileFailure(url: obstacle.url, reason: obstacle.reason, heldAs: held.item.url)
            } else if FileChecks.removeAgreed(held.item.path, identity: held.identity) {
                return
            } else {
                failure = FileFailure(url: held.item.url, reason: .noPermission, heldAs: held.item.url)
            }
            switch decider.handle(failure) {
            case .retry:
                continue
            case .skip:
                return
            case .cancel:
                cancellingFailure = failure
                control.cancel()
                return
            }
        }
    }

    /// What a failure to take the name of `old` is about: a "._" file of the user's beside it, or the item itself.
    private func inTheWay(of old: ItemPath) -> URL {
        companions.foreign(of: old.path).map { URL(fileURLWithPath: $0, isDirectory: false) } ?? old.url
    }

    /// Moves the held item back to its old name while it is still the one moved to the hold. Own: RENAME_EXCL
    /// keeps anything that took the name meanwhile.
    private func bringBack(_ held: Hold, to name: ItemPath) -> Bool {
        guard Identity(path: held.item.path) == held.identity else { return false }
        return moveBack(held.item.path, to: name.path)
    }

    private func lookAgain(_ old: ItemPath) -> Placement {
        guard let info = FileChecks.info(old.path) else { return .free }
        return .taken(old, info)
    }
}
