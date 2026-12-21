import Darwin
import Foundation

/// What packing and unpacking share. Like a `Transfer`: `prepare` looks, asks and changes nothing, `run` does the work;
/// both block, so they belong on a background queue, and each runs once, one after the other. What is written lies
/// under a partial name in the target folder until it is complete, and gets its final name only through `FileMover`.
class ArchiveJob: @unchecked Sendable {
    /// Tests only; they run on the job's thread.
    struct Hooks: Sendable {
        /// After each item that went into the archive or into the provisional folder.
        var afterItem: (@Sendable () -> Void)?
        /// After a final name was found free, before it is taken.
        var beforeTakingName: (@Sendable (URL) -> Void)?
        /// Instead of `symlinkat` when unpacking, to stage a volume that cannot make links; sets `errno` on failure.
        var makeLink: (@Sendable (UnsafePointer<CChar>, Int32, UnsafePointer<CChar>) -> Int32)?
    }

    /// Thrown by `prepare` when no work is left: everything was skipped or refused, and `outcome` says so.
    struct NothingLeft: Error {}

    let items: [URL]
    let environment: OperationEnvironment
    let control: OperationControl
    let decider: TransferDecider
    var hooks: Hooks
    private let report: (TransferProgress) -> Void
    private(set) var progress = TransferProgress(items: 0, totalItems: 0, bytes: 0, totalBytes: 0)
    var outcome = OperationOutcome()
    /// The failure the user answered with cancel, for `outcome.failure`.
    private var cancellingFailure: FileFailure?
    /// Whether the volume of an open item keeps attributes in "._" files; tests replace it.
    var keepsAttributesInFiles: (Int32) -> Bool = { FileChecks.keepsAttributesInFiles($0) }
    private var isPrepared = false
    private var hasRun = false

    init(
        _ items: [URL], environment: OperationEnvironment, control: OperationControl, decider: TransferDecider,
        hooks: Hooks = Hooks(), progress: @escaping (TransferProgress) -> Void
    ) {
        self.items = items
        self.environment = environment
        self.control = control
        self.decider = decider
        self.hooks = hooks
        report = progress
    }

    /// For the history: what was really done.
    var action: UndoEntry.Action { preconditionFailure("each job names its own action") }

    /// Looks at the sources and answers the items and bytes to come.
    func look() throws -> (items: Int, bytes: Int64) { preconditionFailure("each job looks for itself") }

    func work() throws { preconditionFailure("each job does its own work") }

    /// Throws a `FileFailure`, `Cancelled` or `NothingLeft`; `outcome(endedBy:)` turns each into the job's end.
    func prepare() throws {
        precondition(!isPrepared, "prepare runs once, before run")
        (progress.totalItems, progress.totalBytes) = try look()
        isPrepared = true
        report(progress)
    }

    /// What was placed before a cancel or a failure stays, as in a transfer, and `outcome` names it.
    func run() -> OperationOutcome {
        precondition(isPrepared && !hasRun, "run follows a successful prepare, once")
        hasRun = true
        do {
            try work()
            return outcome
        } catch {
            return outcome(endedBy: error)
        }
    }

    func outcome(endedBy error: Error) -> OperationOutcome {
        switch error {
        case is NothingLeft:
            break
        case is Cancelled:
            outcome.isCancelled = true
            outcome.failure = cancellingFailure
        default:
            outcome.failure = error as? FileFailure ?? (error as? ArchiveUnwritable)?.failure
                ?? FileFailure(url: items.first ?? URL(fileURLWithPath: "/"), reason: .other(0))
        }
        return outcome
    }

    // MARK: - Sources and questions

    /// Every source once with its identity, looked at and asked about as a copy does.
    func lookAtSources() throws -> [TransferPlanner.Source] {
        let folder = items.first?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/")
        let planner = TransferPlanner(
            request: TransferRequest(kind: .copy, sources: items, folder: folder), environment: environment,
            control: control, decider: decider, answers: ConflictAnswers(decider: decider))
        return try planner.look(at: items, skipped: &outcome.skipped)
    }

    /// The folder new items will go to: writable, and bound to what it is now.
    func target(_ folder: URL) throws -> TargetFolder {
        try FileChecks.requireWritable(folder.path, naming: folder)
        guard let target = TargetFolder(ItemPath(folder)) else { throw FileFailure(url: folder, errno: errno) }
        return target
    }

    /// Runs `attempt` until it works, is skipped (`nil`) or cancelled (throws). Only a `FileFailure` is asked about.
    func answering<T>(_ attempt: () throws -> T) throws -> T? {
        while true {
            try control.checkpoint()
            do {
                return try attempt()
            } catch let failure as FileFailure {
                if case .skip = try ask(failure) { return nil }
            }
        }
    }

    /// The decider's answer to a failure; cancel throws.
    func ask(_ failure: FileFailure) throws -> FailureChoice {
        let choice = decider.handle(failure)
        if case .cancel = choice {
            cancellingFailure = failure
            throw Cancelled()
        }
        return choice
    }

    // MARK: - Progress

    func addBytes(_ amount: Int64) {
        guard amount != 0 else { return }
        progress.bytes += amount
        progress.totalBytes = max(progress.totalBytes, progress.bytes)
        report(progress)
    }

    func countItem() {
        progress.items += 1
        progress.totalItems = max(progress.totalItems, progress.items)
        report(progress)
    }

    // MARK: - Placing

    /// Gives the item at `path` (`partial` or something in it) the name `wanted`, or the next free one, also when that
    /// is taken in the last moment. `shown` is what a failure names: a partial's name means nothing to the user.
    ///
    /// On a volume that keeps attributes in files, a `._x` that is none makes `x` taken: when `x` gets its name, the
    /// kernel puts the attributes of ours over that file or removes it, without looking, and no exclusive rename
    /// prevents it. Attributes left behind by an `x` that is gone may go.
    func place(
        _ path: String, of partial: OwnPartial, in target: TargetFolder, as wanted: String, isFolder: Bool, shown: URL
    ) throws -> ItemPath {
        let hasCompanions = keepsAttributesInFiles(partial.fd)
        let hasForeignCompanion = { (name: String) -> Bool in
            guard hasCompanions else { return false }
            let companion = target.item.child("._" + name).path
            return FileChecks.info(companion) != nil && !TreeStamp.isAppleDouble(companion)
        }
        let isTaken = { (name: String) in
            FileChecks.info(target.item.child(name).path) != nil || hasForeignCompanion(name)
        }
        for _ in 0..<1000 {
            try control.checkpoint()  // a cancel before the final name leaves nothing behind
            let name = isTaken(wanted) ? FileNames.numberedName(of: wanted, isFolder: isFolder, isTaken: isTaken) : wanted
            let final = target.item.child(name)
            hooks.beforeTakingName?(final.url)
            try target.require()
            try partial.requireInPlace(shown: shown)
            if hasForeignCompanion(name) { continue }  // also one that came in the last moment
            do {
                try FileMover.moveOwnPartial(path: path, to: final.path, retry: environment.ownStepRetry(control))
                return final
            } catch let failure as FileFailure where failure.reason == .taken {
                continue
            } catch var failure as FileFailure {
                if failure.reason == .nameTooLong {
                    failure.url = final.url
                } else if failure.url.path == path {
                    failure.url = shown
                }
                throw failure
            }
        }
        throw FileFailure(url: target.item.child(wanted).url, reason: .taken)
    }

    /// `final` has its name for good: it is reported, and undo takes it away while it is unchanged.
    func recordPlaced(_ final: ItemPath) {
        outcome.placed.append(final.url)
        // Left out when the stamp cannot be read: the work is done, only its undo is missing.
        if let stamp = try? TreeStamp.read(final.url) { outcome.undo.append(.trashCreated(final.url, stamp: stamp)) }
    }

    /// Removes what will not be placed; what cannot be removed is named in the outcome.
    func discard(_ partial: OwnPartial) {
        if let left = partial.discard() { outcome.leftovers.append(left) }
    }
}

/// The archive being written cannot be finished: ends the job without a question (decision 33).
struct ArchiveUnwritable: Error {
    let failure: FileFailure
}

/// A file or folder of ours under a partial name. An open descriptor tells it from anything else that comes to lie at
/// its path, on every volume (ExFAT changes inode numbers while an item is filled), and finds it again when the
/// folder around it was moved.
final class OwnPartial {
    let item: ItemPath
    let name: String
    let fd: Int32
    private let partials: PartialNames

    private init(item: ItemPath, name: String, fd: Int32, partials: PartialNames) {
        self.item = item
        self.name = name
        self.fd = fd
        self.partials = partials
    }

    deinit { close(fd) }

    /// An empty folder with the rights `0700`. A failure names `shown`; `left` is told of what it could not remove.
    static func folder(
        in target: ItemPath, partials: PartialNames, retry: OwnStepRetry, shown: URL, left: (URL) -> Void
    ) throws -> OwnPartial {
        let name = partials.make()
        let item = target.child(name)
        do {
            let code = try retry.run("mkdir of a partial", path: item.path) { mkdir(item.path, 0o700) == 0 ? 0 : errno }
            guard code == 0 else { throw FileFailure(url: shown, errno: code) }
            let created = Identity(path: item.path)
            let fd = open(item.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                let code = errno
                removeEmpty(created, at: item, left: left)
                throw FileFailure(url: shown, errno: code)
            }
            return OwnPartial(item: item, name: name, fd: fd, partials: partials)
        } catch {
            if FileChecks.info(item.path) == nil { partials.release(name) }
            throw error
        }
    }

    /// An empty file with the usual rights, and a second descriptor to write it with, which the caller closes: the
    /// error of that `close` counts, and the file must still be known after it.
    static func file(
        in target: ItemPath, partials: PartialNames, retry: OwnStepRetry, shown: URL, left: (URL) -> Void
    ) throws -> (partial: OwnPartial, output: Int32) {
        let name = partials.make()
        let item = target.child(name)
        do {
            var output: Int32 = -1
            let code = try retry.run("create of a partial", path: item.path) {
                output = open(item.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
                return output >= 0 ? 0 : errno
            }
            guard code == 0 else { throw FileFailure(url: shown, errno: code) }
            let fd = open(item.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            let code2 = errno
            var info = stat()
            let created = fstat(output, &info) == 0 ? Identity(info) : nil
            guard fd >= 0, let created, fstat(fd, &info) == 0, Identity(info) == created else {
                remove(created, at: item, left: left)
                if fd >= 0 { close(fd) }
                close(output)
                throw FileFailure(url: shown, errno: fd >= 0 ? 0 : code2)
            }
            return (OwnPartial(item: item, name: name, fd: fd, partials: partials), output)
        } catch {
            if FileChecks.info(item.path) == nil { partials.release(name) }
            throw error
        }
    }

    /// For the folder just made that is not usable: it is empty, so `rmdir` is all it takes, and only while it is the
    /// one we made.
    private static func removeEmpty(_ created: Identity?, at item: ItemPath, left: (URL) -> Void) {
        if let created, Identity(path: item.path) == created { rmdir(item.path) }
        if mayLie(created, at: item.path) { left(item.url) }
    }

    /// For what was made but is not in our hands yet.
    private static func remove(_ created: Identity?, at item: ItemPath, left: (URL) -> Void) {
        if let created { FileChecks.removeOwn(item.path, identity: created) }
        if mayLie(created, at: item.path) { left(item.url) }
    }

    private var identity: Identity? {
        var info = stat()
        return fstat(fd, &info) == 0 ? Identity(info) : nil
    }

    /// Throws when something else lies at our path: it must never get a final name in place of ours.
    func requireInPlace(shown: URL) throws {
        guard let identity, Identity(path: item.path) == identity else { throw FileFailure(url: shown, reason: .other(0)) }
    }

    /// Ours has its final name: the partial name is free again.
    func release() { partials.release(name) }

    /// Removes ours with everything in it, also after the folder around it was moved. Answers where it still lies
    /// when it could not be removed; its name then stays in use, so that only the next start takes it for a leftover.
    func discard() -> URL? {
        let identity = identity
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let moved = fcntl(fd, F_GETPATH, &buffer) == 0 ? String(cString: buffer) : item.path
        for path in [item.path, moved] {
            if let identity { FileChecks.removeOwn(path, identity: identity) }
            if Self.mayLie(identity, at: path) { return URL(fileURLWithPath: path) }
        }
        release()
        return nil
    }

    /// Whether the item with `identity` lies at `path`; also true when that cannot be told, so that nothing of ours is
    /// taken for gone because its folder may no longer be looked into.
    private static func mayLie(_ identity: Identity?, at path: String) -> Bool {
        guard let info = FileChecks.info(path) else { return ![ENOENT, ENOTDIR].contains(errno) }
        return identity == nil || Identity(info) == identity
    }
}
