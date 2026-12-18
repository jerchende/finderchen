import Darwin
import Foundation

/// Copies, moves or receives items into one folder. `prepare` checks and asks everything known at the start
/// and changes nothing; `run` does the work. Both block, so they belong on a background queue; each runs once,
/// `run` after `prepare`, never at the same time. Before an item is touched, its source must still be the item
/// that was planned and its target the item the user answered for; otherwise the user is asked again. Nothing
/// is ever overwritten, and an item this transfer placed itself is never replaced or merged into.
public final class Transfer: @unchecked Sendable {
    let request: TransferRequest
    let environment: OperationEnvironment
    let control: OperationControl
    let decider: TransferDecider
    private let report: (TransferProgress) -> Void
    let answers: ConflictAnswers

    private var plan: TransferPlanner.Plan?
    private var hasRun = false
    var outcome = OperationOutcome()
    /// Undo steps per placed unit, in the order things happened; a unit's steps can be dropped later.
    var undoGroups: [[UndoStep]] = []
    private var progress = TransferProgress(items: 0, totalItems: 0, bytes: 0, totalBytes: 0)
    /// The failure the user answered with cancel, for `outcome.failure`.
    var cancellingFailure: FileFailure?
    /// Top-level items still to come, for `Conflict.hasMore` of conflicts met on the way.
    private var remainingTop = 0
    /// What this transfer placed, by identity and by path (ExFAT changes inode numbers).
    private var ownIdentities: Set<Identity> = []
    private var ownPaths: Set<String> = []
    /// Moves across volumes whose originals wait for the next sync.
    var pendingRemovals: [PendingRemoval] = []
    var lastSync = Date()
    /// The clock and the longest wait of an original for its sync; tests set them.
    var now: () -> Date = Date.init
    var syncInterval: TimeInterval = 1
    /// An item with more to copy than this syncs what waits before it starts.
    static let largeCopy: Int64 = 64 << 20

    /// Tests only: runs after an item moved across volumes was placed, before its originals wait for removal.
    var beforeRemovingOriginals: ((URL) -> Void)?
    /// Tests only: runs after the old item left its name and before the new one takes it.
    var beforeTakingOldName: ((URL) -> Void)?
    /// Tests only: runs after a copy is complete under its partial name.
    var afterStaging: ((URL) -> Void)?
    /// Syncs the volume of a path; `sync_volume_np` except in tests. Answers 0 or an error code.
    var syncVolume: (String) -> Int32 = PendingRemoval.fullSync

    public init(
        _ request: TransferRequest, environment: OperationEnvironment, control: OperationControl,
        decider: TransferDecider, progress: @escaping (TransferProgress) -> Void
    ) {
        self.request = request
        self.environment = environment
        self.control = control
        self.decider = decider
        self.report = progress
        answers = ConflictAnswers(decider: decider)
    }

    /// Throws a `FileFailure` when a source cannot be transferred at all, `Cancelled` when the user cancels.
    /// Either way nothing has changed.
    public func prepare() throws {
        precondition(plan == nil && !hasRun, "prepare runs once, before run")
        let planner = TransferPlanner(
            request: request, environment: environment, control: control, decider: decider, answers: answers)
        let plan = try planner.plan()
        self.plan = plan
        progress.totalItems = plan.totalItems
        progress.totalBytes = plan.totalBytes
        report(progress)
    }

    /// Transfers what `prepare` planned. Finished items stay when the transfer is cancelled or fails.
    public func run() -> OperationOutcome {
        guard let plan, !hasRun else { preconditionFailure("run follows a successful prepare, once") }
        hasRun = true
        outcome.skipped = plan.skipped
        remainingTop = plan.items.count
        lastSync = now()
        do {
            try requireTarget(plan, intoItself: true)
            for item in plan.items {
                remainingTop -= 1
                try requireTarget(plan, intoItself: false)
                try transfer(item, isTop: true)
            }
            try removeOriginals(asking: true)
        } catch {
            if error is Cancelled {
                outcome.isCancelled = true
                outcome.failure = cancellingFailure
            } else {
                outcome.failure = error as? FileFailure ?? FileFailure(url: request.folder, reason: .other(0))
            }
            // What was finished keeps its place; its originals go after the sync as well.
            try? removeOriginals(asking: false)
        }
        outcome.undo = undoGroups.flatMap { $0 }
        outcome.skippedByConflict = answers.skips
        return outcome
    }

    var isMove: Bool { request.kind != .copy }

    /// A job may wait in the queue for minutes: its target must still be the folder `prepare` checked, looked at
    /// without following a link at its name, or nothing more goes there. At the start, no source folder may
    /// contain it now.
    private func requireTarget(_ plan: TransferPlanner.Plan, intoItself: Bool) throws {
        let folder = ItemPath(request.folder)
        var info = stat()
        guard let target = plan.target, Identity(path: folder.path) == target.entry, stat(folder.path, &info) == 0,
            FileChecks.isFolder(info), Identity(info) == target.folder
        else { throw FileFailure(url: request.folder, reason: .targetChanged) }
        guard intoItself else { return }
        let chain = FileChecks.chain(ofFolder: folder.path)
        if let inside = plan.items.first(where: { $0.isFolder && chain.contains($0.identity) }) {
            throw FileFailure(url: inside.source.url, reason: .intoItself)
        }
    }

    // MARK: - Progress and records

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

    func openUndoGroup() -> Int {
        undoGroups.append([])
        return undoGroups.count - 1
    }

    func rememberOwn(_ item: ItemPath, identity: Identity?) {
        if let identity { ownIdentities.insert(identity) }
        ownPaths.insert(Self.pathKey(item.path))
    }

    /// Whether the item at `item` is one this transfer placed.
    func isOwn(_ item: ItemPath, info: stat) -> Bool {
        ownIdentities.contains(Identity(info)) || ownPaths.contains(Self.pathKey(item.path))
    }

    /// Paths compared as a case- and form-insensitive volume does; on a sensitive one this errs toward
    /// keeping both.
    static func pathKey(_ path: String) -> String { path.decomposedStringWithCanonicalMapping.lowercased() }

    // MARK: - Answers

    /// Runs `attempt` until it works, is skipped (`nil`) or cancelled (throws).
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

    /// For a conflict met on the way. `source` is the new item as it is now (a finished copy, or the original).
    func askLater(source: URL, sourceInfo: stat, target: ItemPath, targetInfo: stat) throws -> ConflictChoice {
        let sourceFacts = FileChecks.facts(source, info: sourceInfo)
        let targetFacts = FileChecks.facts(target.url, info: targetInfo)
        let conflict = Conflict(
            source: sourceFacts, target: targetFacts, pair: FileChecks.pair(sourceFacts, targetFacts),
            hasMore: remainingTop > 0)
        guard let choice = answers.answer(conflict) else { throw Cancelled() }
        return choice
    }

    /// Whether replacing the item would take away a source of this transfer.
    func containsSource(_ identity: Identity) -> Bool {
        plan?.sourceChains.contains { $0.contains(identity) } ?? false
    }
}
