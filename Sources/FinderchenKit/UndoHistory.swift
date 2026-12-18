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

/// The undo history of all windows together, until quit. Keeps the newest 100 entries. Entries are ordered by
/// when the user acted (`order`, the job's id), not by when the job ended; one put back returns to its place.
public struct UndoHistory: Sendable {
    public static let limit = 100

    struct Stored: Sendable {
        var order: Int
        var entry: UndoEntry
        /// The failure of the last undo of this entry, while it counts towards giving it up.
        var lastFailure: FileFailure?
    }

    private var entries: [Stored] = []

    public init() {}

    /// Stores `entry` above everything stored so far.
    public mutating func push(_ entry: UndoEntry) {
        push(entry, at: (entries.last?.order ?? 0) + 1)
    }

    /// An entry without steps has nothing to take back and is not stored.
    mutating func push(_ entry: UndoEntry, at order: Int, lastFailure: FileFailure? = nil) {
        guard !entry.steps.isEmpty else { return }
        let place = entries.firstIndex { $0.order > order } ?? entries.endIndex
        entries.insert(Stored(order: order, entry: entry, lastFailure: lastFailure), at: place)
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    public var last: UndoEntry? { entries.last?.entry }

    /// After an undo put folders back by copying (R44): the steps whose items go back into one of them are bound to
    /// its new identity, as `UndoRun` does within an entry for a folder it creates again.
    mutating func rebind(_ folders: [String: FolderIdentity]) {
        guard !folders.isEmpty else { return }
        for index in entries.indices {
            entries[index].entry.steps = entries[index].entry.steps.map { step in
                guard case .moveBack(let now, let original, let originalPath, let stamp, _) = step,
                    let folder = folders[Transfer.pathKey(UndoCheck.folder(of: originalPath))]
                else { return step }
                return .moveBack(now: now, original: original, originalPath: originalPath, stamp: stamp, folder: folder)
            }
        }
    }

    /// The place of the newest entry; jobs with a higher id were started after it.
    var newestOrder: Int? { entries.last?.order }

    /// Newest first.
    var actions: [UndoEntry.Action] { entries.reversed().map(\.entry.action) }

    public mutating func takeLast() -> UndoEntry? { entries.popLast()?.entry }

    mutating func takeNewest() -> Stored? { entries.popLast() }

    /// The entry a job left at `order`, for the undo that waited for that job.
    mutating func take(at order: Int) -> Stored? {
        guard let index = entries.lastIndex(where: { $0.order == order }) else { return nil }
        return entries.remove(at: index)
    }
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
