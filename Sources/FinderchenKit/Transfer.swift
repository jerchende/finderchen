import Darwin
import Foundation

/// Copies, moves or receives items into one folder. `prepare` checks and asks everything known at the start
/// and changes nothing; `run` does the work. Both block, so they belong on a background queue; `run` follows
/// `prepare`, never at the same time. A conflict that appears on the way is asked when it is met, and nothing
/// is ever overwritten: an item that is replaced goes to the Trash (or, with the user's consent, is deleted).
public final class Transfer: @unchecked Sendable {
    let request: TransferRequest
    let environment: OperationEnvironment
    let control: OperationControl
    let decider: TransferDecider
    private let report: (TransferProgress) -> Void
    let answers: ConflictAnswers

    private var plan: TransferPlanner.Plan?
    var outcome = OperationOutcome()
    private var progress = TransferProgress(items: 0, totalItems: 0, bytes: 0, totalBytes: 0)
    /// The failure the user answered with cancel, for `outcome.failure`.
    var cancellingFailure: FileFailure?
    /// Top-level items still to come, for `Conflict.hasMore` of conflicts met on the way.
    private var remainingTop = 0
    /// Tests only: runs after an item moved across volumes was placed, before its originals are removed.
    var beforeRemovingOriginals: ((URL) -> Void)?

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

    /// Throws a `FileFailure` when a source cannot be transferred at all, `Cancelled` when the user cancels a
    /// conflict. Either way nothing has changed.
    public func prepare() throws {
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
        guard let plan else { return outcome }
        outcome.skipped = plan.skipped
        remainingTop = plan.items.count
        do {
            for item in plan.items {
                remainingTop -= 1
                try transfer(item, isTop: true)
            }
        } catch {
            outcome.isCancelled = true
            outcome.failure = cancellingFailure ?? (error as? FileFailure)
        }
        return outcome
    }

    var isMove: Bool { request.kind != .copy }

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

    /// For a conflict met on the way: what to do with an item whose name is taken now.
    func askLater(source: URL, target: URL, targetInfo: stat) throws -> ConflictChoice {
        guard let sourceInfo = FileChecks.info(source) else { throw FileFailure(url: source, errno: errno) }
        let sourceFacts = FileChecks.facts(source, info: sourceInfo)
        let targetFacts = FileChecks.facts(target, info: targetInfo)
        let conflict = Conflict(
            source: sourceFacts, target: targetFacts, pair: FileChecks.pair(sourceFacts, targetFacts),
            hasMore: remainingTop > 0)
        guard let choice = answers.answer(conflict) else { throw Cancelled() }
        return choice
    }

    /// Whether replacing the item would take away a source of this transfer.
    func containsSource(_ identity: ItemIdentity) -> Bool {
        plan?.sourceChains.contains { $0.contains(identity) } ?? false
    }

    // MARK: - Items

    /// One planned item: decides against the target as it is now, then places, merges or skips it.
    private func transfer(_ item: PlannedItem, isTop: Bool) throws {
        try control.checkpoint()
        switch item.decision {
        case .skip:
            return countItem()
        case .stay:
            if isTop { outcome.placed.append(item.source) }
            return countItem()
        case .copyBeside:
            return try place(item, choice: nil, isTop: isTop)
        case .place, .answered:
            break
        }
        let target = item.target
        let found = try answering { () -> (ConflictChoice, ItemIdentity, [String: PlannedItem])? in
            guard let info = FileChecks.info(target) else { return nil }
            let identity = ItemIdentity(info)
            // The answer from `prepare` holds only for the very item the user saw.
            if case .answered(let choice, target: identity, children: let children) = item.decision {
                return (choice, identity, children)
            }
            return (try askLater(source: item.source, target: target, targetInfo: info), identity, [:])
        }
        guard let found else {
            outcome.skipped.append(item.source)
            return countItem()
        }
        guard let current = found else { return try place(item, choice: nil, isTop: isTop) }
        let (choice, identity, children) = current
        switch choice {
        case .skip:
            outcome.skipped.append(item.source)
            countItem()
        case .merge:
            try merge(item, children: children, isTop: isTop)
        case .keepBoth, .replace:
            try place(item, choice: (choice, identity), isTop: isTop)
        }
    }

    /// Puts the children of a folder into the folder of the same name, one by one, each with its own conflicts.
    /// A move removes the emptied source folder afterwards.
    private func merge(_ item: PlannedItem, children: [String: PlannedItem], isTop: Bool) throws {
        let target = item.target
        guard let names = try answering({ try FileChecks.names(in: item.source) }) else {
            outcome.skipped.append(item.source)
            return countItem()
        }
        for name in names {
            let source = item.source.appendingPathComponent(name, isDirectory: false)
            let child = children[source.lastPathComponent]
                ?? PlannedItem(source: source, folder: target, name: source.lastPathComponent, decision: .place)
            try transfer(child, isTop: false)
        }
        // Fails while anything is left in it: skipped children, or new ones.
        if isMove, rmdir(item.source.path) == 0, request.kind == .move {
            outcome.undo.append(.recreateFolder(item.source))
        }
        if isTop { outcome.placed.append(target) }
    }
}
