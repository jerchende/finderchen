import Foundation

/// One user action that ⌘Z takes back, with the steps it did in the order they happened.
public struct UndoEntry: Equatable, Sendable {
    /// The counts are the number of items the action touched, for the menu text.
    public enum Action: Equatable, Sendable {
        case rename, move(Int), copy(Int), trash(Int), newFolder
    }

    public var action: Action
    public var steps: [UndoStep]

    public init(action: Action, steps: [UndoStep]) {
        self.action = action
        self.steps = steps
    }
}

/// The undo history of all windows together, until quit. Keeps the newest 100 entries.
public struct UndoHistory: Sendable {
    public static let limit = 100
    private var entries: [UndoEntry] = []

    public init() {}

    /// An entry without steps has nothing to take back and is not stored.
    public mutating func push(_ entry: UndoEntry) {
        guard !entry.steps.isEmpty else { return }
        entries.append(entry)
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    public var last: UndoEntry? { entries.last }

    public mutating func takeLast() -> UndoEntry? { entries.popLast() }
}

/// Takes back one entry: first every step is checked as it will run, backwards, against the places as the
/// steps before it leave them; only then is anything changed. Never asks about a failure: the first one stops
/// the run, and the steps not yet undone come back as `remaining`, so ⌘Z goes on once the cause is gone.
/// Blocks, so it belongs on a background queue.
struct UndoRunner {
    let environment: OperationEnvironment
    let control: OperationControl
    let decider: TransferDecider
    let progress: (TransferProgress) -> Void

    /// Syncs the volume of a path, as for moves; tests replace it.
    var syncVolume: (String) -> Int32 = PendingRemoval.fullSync
    /// The clock and the longest wait of an item copied back for its sync, as for moves.
    var now: () -> Date = Date.init
    var syncInterval: TimeInterval = 1
    /// Tests only: runs before a step is carried out, after the whole entry was checked.
    var beforeStep: ((UndoStep) -> Void)?
    /// Tests only: runs after an item copied back is complete under its partial name.
    var afterStaging: ((URL) -> Void)?

    init(
        environment: OperationEnvironment, control: OperationControl, decider: TransferDecider,
        progress: @escaping (TransferProgress) -> Void
    ) {
        self.environment = environment
        self.control = control
        self.decider = decider
        self.progress = progress
    }

    /// `remaining` is `nil` when everything is undone; otherwise it holds the steps not yet undone, in their
    /// order, and `outcome.failure` or `outcome.isCancelled` says why.
    func run(_ entry: UndoEntry) -> (remaining: UndoEntry?, outcome: OperationOutcome) {
        UndoRun(self).run(entry)
    }
}
