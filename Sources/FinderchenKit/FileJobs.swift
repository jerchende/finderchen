import Darwin
import Foundation

/// The file work of rename and new folder. Blocks, so it runs on the names lane of its volume.
enum FileJobs {
    /// `name` is checked by `FileNames.typed` and keeps its bytes on disk. The same bytes are no rename; a name
    /// that differs only in case or Unicode form is one. `moved` says the item has a new name, also when its stamp
    /// for undo could not be read. A "._" file of the user's that belongs to the new name makes it taken (`Companions`).
    static func rename(
        _ item: URL, to name: String, companions: Companions = Companions()
    ) -> (result: Result<URL, FileFailure>, step: UndoStep?, moved: Bool) {
        let folder = item.deletingLastPathComponent()
        guard let info = FileChecks.info(item.path) else {
            return (.failure(FileFailure(url: item, errno: errno)), nil, false)
        }
        // By what the item is, not by how it came: a link never gets a slash, which would name what it points to.
        let isFolder = FileChecks.isFolder(info)
        let target = folder.appendingPathComponent(name, isDirectory: isFolder)
        guard let stored = FileChecks.storedName(item.path) else {
            return (.failure(FileFailure(url: item, errno: errno)), nil, false)
        }
        if Array(stored.utf8) == Array(name.utf8) { return (.success(item), nil, false) }
        let oldPath = folder.path + "/" + stored
        do {
            let newPath = folder.path + "/" + name
            try companions.requireNone(of: newPath)
            try FileMover.move(path: item.path, to: newPath)
        } catch let failure as FileFailure {
            return (.failure(failure), nil, false)
        } catch {
            return (.failure(FileFailure(url: item, reason: .other(0))), nil, false)
        }
        let original = folder.appendingPathComponent(stored, isDirectory: isFolder)
        guard let stamp = try? FileStamp.read(target) else { return (.success(target), nil, true) }
        let step = UndoStep.moveBack(
            now: target, original: original, originalPath: oldPath, stamp: stamp, folder: FolderIdentity(folderOf: oldPath))
        return (.success(target), step, true)
    }

    /// `mkdir` never takes an existing name, but it destroys a "._" file of the user's that belongs to the new one.
    static func createFolder(
        named name: String, in folder: URL, companions: Companions = Companions()
    ) -> (result: Result<URL, FileFailure>, step: UndoStep?) {
        let url = folder.appendingPathComponent(name, isDirectory: true)
        guard !name.utf8.contains(0) else { return (.failure(FileFailure(url: url, reason: .invalidName)), nil) }
        do {
            try companions.requireNone(of: folder.path + "/" + name)
        } catch {
            return (.failure(error as? FileFailure ?? FileFailure(url: url, reason: .taken)), nil)
        }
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
/// asked about together at the end and deleted for good only while they are still what was shown. Items the Trash
/// refuses for missing rights go to the Finder (when there is one) in one request at the end, without a question of
/// our own: the system's prompts for the release are the question. Blocks, so it runs off the main thread.
/// `@unchecked Sendable`: `prepare` and `run` run one after the other, handed over through the main thread.
final class TrashRun: @unchecked Sendable {
    private struct Item {
        let path: ItemPath
        /// The path with the name as stored, for undo.
        let storedPath: String
        /// The name as stored.
        let name: String
        let identity: Identity
        let parents: [Identity]
    }

    private let items: [URL]
    private let environment: OperationEnvironment
    private let control: OperationControl
    private let decider: TransferDecider
    /// Told before (`true`) and after (`false`) the request to the Finder, which waits for the user like a question.
    private let asking: @Sendable (Bool) -> Void
    private var outcome = OperationOutcome()
    private var found: [Item] = []
    /// Refused by the Trash for missing rights, waiting for the Finder.
    private var refused: [Item] = []

    private enum Placement { case trashed, noTrash, refused }

    init(
        _ items: [URL], environment: OperationEnvironment, control: OperationControl, decider: TransferDecider,
        asking: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        self.items = items
        self.environment = environment
        self.control = control
        self.decider = decider
        self.asking = asking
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
                switch try moveToTrash(item) {
                case .trashed: break
                case .noTrash: withoutTrash.append(item)
                case .refused: refused.append(item)
                }
            }
            if !withoutTrash.isEmpty { try deleteForGood(withoutTrash) }
            if !refused.isEmpty { handToFinder() }
        } catch let failure as FileFailure {
            outcome.failure = failure
        } catch {
            outcome.isCancelled = true
        }
        // Ended before the request: what was refused stays where it is, and the message names it.
        if !refused.isEmpty, outcome.finder == nil {
            outcome.finder = FinderHandOver(stayed: refused.map(\.path.url))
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
                    path: path, storedPath: folder + "/" + name, name: name, identity: Identity(info),
                    parents: FileChecks.chain(ofFolder: folder))
            }
            if let item { found.append(item) }
        }
        let identities = found.map(\.identity)
        return found.enumerated().filter { index, item in
            !identities[..<index].contains(item.identity) && !identities.contains { item.parents.contains($0) }
        }.map(\.element)
    }

    private func moveToTrash(_ item: Item) throws -> Placement {
        let result = try answering(item.path.url) { () -> Placement in
            try requireSame(item)
            let place: URL
            do {
                place = try environment.trasher.trash(item.path.url)
            } catch let failure as FileFailure where failure.reason == .noTrash {
                return .noTrash
            } catch let failure as FileFailure where failure.reason == .noPermission && environment.finder != nil {
                // A link or a volume stays a question as before: the Finder never gets them.
                guard let info = FileChecks.info(item.path.path) else { throw FileFailure(url: item.path.url, errno: errno) }
                guard Self.isHandable(info, path: item.path.path) else { throw failure }
                return .refused
            }
            outcome.trashed.append(item.path.url)
            if let stamp = try? FileStamp.read(place) {
                outcome.undo.append(
                    .moveBack(
                        now: place, original: item.path.url, originalPath: item.storedPath, stamp: stamp,
                        folder: environment.identity(ofFolderOf: item.storedPath)))
            }
            return .trashed
        }
        return result ?? .trashed
    }

    /// One request for every refused item that is still the item the user chose, then a look at each: what left
    /// its place counts as trashed, whatever the Finder answered. Nothing is asked while the app quits.
    private func handToFinder() {
        var report = FinderHandOver()
        var handed: [(item: Item, path: String)] = []
        for item in refused {
            do {
                // Under its parent's real path: a link in the path re-pointed while the prompt is open can then
                // redirect neither the request nor the look afterwards. Identity and kind by the same look, right
                // before the request.
                guard let path = Self.physicalPath(of: item) else { throw FileFailure(url: item.path.url, errno: errno) }
                let info = try requireSame(item, at: path)
                guard Self.isHandable(info, path: path) else { throw FileFailure(url: item.path.url, reason: .changed) }
                handed.append((item, path))
            } catch let failure as FileFailure where failure.reason == .gone && failure.url == item.path.url {
                outcome.vanished.append(item.path.url)
            } catch {
                report.changed.append(item.path.url)
            }
        }
        refused = []
        defer { outcome.finder = report }
        guard !handed.isEmpty else { return }
        let urls = handed.map(\.item.path.url)
        guard let finder = environment.finder, environment.mayAskFinder(), control.waitWhilePaused() else {
            report.stayed = urls
            if control.isCancelled { outcome.isCancelled = true }
            return
        }
        asking(true)
        // Built from the checked path, never from the job's URL: a trailing slash there would name a link's target.
        report.reply = finder.trash(handed.map { SystemFinder.requestURL(forChecked: $0.path) })
        asking(false)
        // Only the checked item gone from its place counts as trashed; something else there now is said as such.
        for (item, path) in handed {
            if let info = FileChecks.info(path) {
                if Identity(info) == item.identity {
                    report.stayed.append(item.path.url)
                } else {
                    report.replaced.append(item.path.url)
                }
            } else if errno == ENOENT {
                report.trashed.append(item.path.url)
            } else {
                report.stayed.append(item.path.url)
            }
        }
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
                if let locked = FileChecks.firstLocked(in: item.path.path) {
                    throw FileFailure(url: URL(fileURLWithPath: locked), reason: .locked)
                }
                guard FileChecks.removeAgreed(item.path.path, identity: found.identity) else {
                    throw FileFailure(url: item.path.url, reason: .noPermission)
                }
                outcome.deletedForGood.append(item.path.url)
            }
        }
    }

    /// The item is still the one of the first look, and not locked: its lock is never taken away here. Returns what
    /// `lstat` said.
    @discardableResult
    private func requireSame(_ item: Item, at path: String? = nil) throws -> stat {
        guard let info = FileChecks.info(path ?? item.path.path) else { throw FileFailure(url: item.path.url, errno: errno) }
        guard Identity(info) == item.identity else { throw FileFailure(url: item.path.url, reason: .changed) }
        if FileChecks.isLocked(info) { throw FileFailure(url: item.path.url, reason: .locked) }
        return info
    }

    /// The item's stored name under the real path of its folder (`realpath`: no link, `.` or `..` left); nil, with
    /// `errno` set, when the folder cannot be resolved.
    private static func physicalPath(of item: Item) -> String? {
        let folder = (item.storedPath as NSString).deletingLastPathComponent
        guard let resolved = realpath(folder, nil) else { return nil }
        defer { free(resolved) }
        let real = String(cString: resolved)
        return (real == "/" ? "" : real) + "/" + item.name
    }

    /// Whether the Finder may be asked for an item, by its `lstat`: never a symbolic link (the Finder might act on
    /// what it points to), never the root of a volume or a mount point (another device than its folder): a delete
    /// of a disk is an eject or worse.
    static func isHandable(_ info: stat, path: String) -> Bool {
        guard info.st_mode & S_IFMT != S_IFLNK, path != "/" else { return false }
        var folder = stat()
        guard stat((path as NSString).deletingLastPathComponent, &folder) == 0 else { return false }
        return folder.st_dev == info.st_dev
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
}
