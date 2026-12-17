import Darwin
import Foundation

/// The file work of rename and new folder. Blocks, so it runs on the names lane of its volume.
enum FileJobs {
    /// `name` is checked by `FileNames.typed` and keeps its bytes on disk. The same bytes are no rename; a name
    /// that differs only in case or Unicode form is one. `moved` says the item has a new name, also when its stamp
    /// for undo could not be read.
    static func rename(
        _ item: URL, to name: String
    ) -> (result: Result<URL, FileFailure>, step: UndoStep?, moved: Bool) {
        let folder = item.deletingLastPathComponent()
        let target = folder.appendingPathComponent(name, isDirectory: item.hasDirectoryPath)
        guard FileChecks.info(item.path) != nil else {
            return (.failure(FileFailure(url: item, errno: errno)), nil, false)
        }
        guard let stored = FileChecks.storedName(item.path) else {
            return (.failure(FileFailure(url: item, errno: errno)), nil, false)
        }
        if Array(stored.utf8) == Array(name.utf8) { return (.success(item), nil, false) }
        let oldPath = folder.path + "/" + stored
        do {
            try FileMover.move(path: item.path, to: folder.path + "/" + name)
        } catch let failure as FileFailure {
            return (.failure(failure), nil, false)
        } catch {
            return (.failure(FileFailure(url: item, reason: .other(0))), nil, false)
        }
        let original = folder.appendingPathComponent(stored, isDirectory: item.hasDirectoryPath)
        guard let stamp = try? FileStamp.read(target) else { return (.success(target), nil, true) }
        return (.success(target), .moveBack(now: target, original: original, originalPath: oldPath, stamp: stamp), true)
    }

    /// `mkdir` never takes an existing name.
    static func createFolder(named name: String, in folder: URL) -> (result: Result<URL, FileFailure>, step: UndoStep?) {
        let url = folder.appendingPathComponent(name, isDirectory: true)
        guard !name.utf8.contains(0) else { return (.failure(FileFailure(url: url, reason: .invalidName)), nil) }
        guard mkdir(folder.path + "/" + name, 0o777) == 0 else {
            let code = errno
            if code == EPERM || code == EACCES, FileMover.isLocked(folder) {
                return (.failure(FileFailure(url: folder, reason: .locked)), nil)
            }
            return (.failure(FileFailure(url: url, errno: code)), nil)
        }
        guard let stamp = try? TreeStamp.read(url) else { return (.success(url), nil) }
        return (.success(url), .trashCreated(url, stamp: stamp))
    }
}

/// Moves items into the Trash. `prepare` binds every item to the identity it has when the user asks; `run` looks
/// at each again directly before it goes, because the wait for the lane or a question may take minutes. An item
/// that is gone by then is no question: what the user wanted away is away. Items on a volume without Trash are
/// asked about together at the end and deleted for good only while they are still what was shown. Blocks, so it
/// runs off the main thread. `@unchecked Sendable`: `prepare` and `run` run one after the other, handed over
/// through the main thread.
final class TrashRun: @unchecked Sendable {
    private struct Item {
        let path: ItemPath
        /// The path with the name as stored, for undo.
        let storedPath: String
        let identity: Identity
        let parents: [Identity]
    }

    private let items: [URL]
    private let environment: OperationEnvironment
    private let control: OperationControl
    private let decider: TransferDecider
    private var outcome = OperationOutcome()
    private var found: [Item] = []

    init(_ items: [URL], environment: OperationEnvironment, control: OperationControl, decider: TransferDecider) {
        self.items = items
        self.environment = environment
        self.control = control
        self.decider = decider
    }

    /// The first look: identities, doubles and nested items. Throws `Cancelled`; then `lookOutcome` says why.
    func prepare() throws {
        found = try look()
    }

    /// What the first look found out, for a cancel during it.
    var lookOutcome: OperationOutcome { outcome }

    /// After `prepare`. `outcome.undo` brings the trashed items back; `placed` and `moved` stay empty, so nothing
    /// follows an item into the Trash. What stays is in `skipped`; what went is in `trashed`, `deletedForGood` and
    /// `vanished`, also after a cancel or a failure.
    func run() -> OperationOutcome {
        do {
            var withoutTrash: [Item] = []
            for item in found {
                if try !moveToTrash(item) { withoutTrash.append(item) }
            }
            if !withoutTrash.isEmpty { try deleteForGood(withoutTrash) }
        } catch let failure as FileFailure {
            outcome.failure = failure
        } catch {
            outcome.isCancelled = true
        }
        return outcome
    }

    /// Every item once; doubles and items inside another listed item are dropped.
    private func look() throws -> [Item] {
        var found: [Item] = []
        for url in items {
            let path = ItemPath(url)
            let item = try answering(url) { () -> Item in
                guard let info = FileChecks.info(path.path), let name = FileChecks.storedName(path.path) else {
                    throw FileFailure(url: url, errno: errno)
                }
                let folder = url.deletingLastPathComponent().path
                return Item(
                    path: path, storedPath: folder + "/" + name, identity: Identity(info),
                    parents: FileChecks.chain(ofFolder: folder))
            }
            if let item { found.append(item) }
        }
        let identities = found.map(\.identity)
        return found.enumerated().filter { index, item in
            !identities[..<index].contains(item.identity) && !identities.contains { item.parents.contains($0) }
        }.map(\.element)
    }

    /// `false` when the volume has no Trash.
    private func moveToTrash(_ item: Item) throws -> Bool {
        let result = try answering(item.path.url) { () -> Bool in
            try requireSame(item)
            let place: URL
            do {
                place = try environment.trasher.trash(item.path.url)
            } catch let failure as FileFailure where failure.reason == .noTrash {
                return false
            }
            outcome.trashed.append(item.path.url)
            if let stamp = try? FileStamp.read(place) {
                outcome.undo.append(
                    .moveBack(now: place, original: item.path.url, originalPath: item.storedPath, stamp: stamp))
            }
            return true
        }
        return result ?? true
    }

    /// One question for all; then each goes only while it is still the item shown, by identity and contents.
    private func deleteForGood(_ items: [Item]) throws {
        var agreed: [(Item, AgreedItem)] = []
        for item in items {
            let found = try answering(item.path.url) { () -> AgreedItem in
                try requireSame(item)
                guard let found = AgreedItem(item.path), found.identity == item.identity else {
                    throw FileFailure(url: item.path.url, reason: .changed)
                }
                return found
            }
            if let found { agreed.append((item, found)) }
        }
        guard !agreed.isEmpty else { return }
        guard decider.confirmPermanentDeletion(of: agreed.map(\.0.path.url)) else {
            outcome.skipped += agreed.map(\.0.path.url)
            return
        }
        for (item, found) in agreed {
            _ = try answering(item.path.url) { () -> Void in
                guard found.matches(item.path, sameIdentity: true) else {
                    throw FileFailure(url: item.path.url, reason: .changed)
                }
                if let locked = Self.firstLocked(in: item.path.path) {
                    throw FileFailure(url: URL(fileURLWithPath: locked), reason: .locked)
                }
                guard FileChecks.removeOwn(item.path.path, identity: found.identity) else {
                    throw FileFailure(url: item.path.url, reason: .noPermission)
                }
                outcome.deletedForGood.append(item.path.url)
            }
        }
    }

    /// The item is still the one of the first look, and not locked: its lock is never taken away here.
    private func requireSame(_ item: Item) throws {
        guard let info = FileChecks.info(item.path.path) else { throw FileFailure(url: item.path.url, errno: errno) }
        guard Identity(info) == item.identity else { throw FileFailure(url: item.path.url, reason: .changed) }
        if FileChecks.isLocked(info) { throw FileFailure(url: item.path.url, reason: .locked) }
    }

    /// Runs `attempt` until it works, is skipped (`nil`, the item counts as skipped) or cancelled (throws). An item
    /// that is gone is `nil` too, without a question, and counts as vanished.
    private func answering<T>(_ item: URL, _ attempt: () throws -> T) throws -> T? {
        while true {
            try control.checkpoint()
            do {
                return try attempt()
            } catch let failure as FileFailure where failure.reason == .gone && failure.url == item {
                outcome.vanished.append(item)
                return nil
            } catch let failure as FileFailure {
                switch decider.handle(failure) {
                case .retry: continue
                case .skip:
                    outcome.skipped.append(item)
                    return nil
                case .cancel:
                    outcome.failure = failure
                    outcome.isCancelled = true
                    throw Cancelled()
                }
            }
        }
    }

    /// The first locked item at or below `path`, never following a link.
    static func firstLocked(in path: String) -> String? {
        var pending = [path]
        while let next = pending.popLast() {
            guard let info = FileChecks.info(next) else { continue }
            if FileChecks.isLocked(info) { return next }
            if FileChecks.isFolder(info) { pending += (OwnTree.names(in: next) ?? []).map { next + "/" + $0 } }
        }
        return nil
    }
}
