import Foundation

/// Decides once whether a queued job starts or is dropped: the worker that takes the job off its queue and a
/// cancel on the main thread race for it, and exactly one wins.
final class StartGate: @unchecked Sendable {
    private enum Phase {
        case waiting, started, dropped
    }

    private let lock = NSLock()
    private var phase = Phase.waiting

    /// For the worker: whether the job may run. `false` once it was dropped.
    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .waiting else { return false }
        phase = .started
        return true
    }

    /// For a cancel: whether the job was still waiting and now never starts.
    func drop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .waiting else { return false }
        phase = .dropped
        return true
    }
}

/// Lets progress through to the main thread at most once per `interval`, always with the newest value: a value
/// that comes too early waits for the delivery already scheduled, or schedules one for the end of the interval.
/// The interval counts from the end of a delivery, so it holds between the change notices themselves.
final class ProgressGate: @unchecked Sendable {
    static let interval: TimeInterval = 0.1

    private let lock = NSLock()
    private let now: @Sendable () -> TimeInterval
    private let interval: TimeInterval
    private var newest: TransferProgress?
    private var taken: TransferProgress?
    private var isScheduled = false
    private var lastDelivery: TimeInterval = -.infinity

    /// `interval` other than the default only in tests.
    init(now: @escaping @Sendable () -> TimeInterval, interval: TimeInterval = ProgressGate.interval) {
        self.now = now
        self.interval = interval
    }

    /// For the worker. Answers the delay after which a delivery must run, or `nil` when one is scheduled.
    func offer(_ progress: TransferProgress) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        newest = progress
        guard !isScheduled else { return nil }
        isScheduled = true
        return max(0, lastDelivery + interval - now())
    }

    /// For the scheduled delivery: the newest value.
    func take() -> TransferProgress? {
        lock.lock()
        defer { lock.unlock() }
        taken = newest
        return newest
    }

    /// After the delivery has shown its value. Answers the delay for the next delivery when a newer value came
    /// meanwhile, `nil` when there is nothing more to deliver.
    func delivered() -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        lastDelivery = now()
        guard newest != taken else {
            isScheduled = false
            return nil
        }
        return interval
    }

    /// The newest value, without counting as a delivery; for the end of the job.
    var latest: TransferProgress? {
        lock.lock()
        defer { lock.unlock() }
        return newest
    }
}

/// The volumes that are being ejected, for the check every job makes on its own thread before its first change. The
/// main thread sets a mark before it looks at the places of the jobs, so a job is either among them or sees the mark.
final class EjectMarks: @unchecked Sendable {
    struct Mark {
        let volume: URL
        /// `st_dev` of the volume, `nil` when it could not be read: then only the path counts.
        let device: Int32?
        let name: String
    }

    private let lock = NSLock()
    private var marks: [Mark] = []

    func add(_ mark: Mark) {
        lock.lock()
        marks.removeAll { $0.volume.isSamePlace(as: mark.volume) }
        marks.append(mark)
        lock.unlock()
    }

    func remove(_ volume: URL) {
        lock.lock()
        marks.removeAll { $0.volume.isSamePlace(as: volume) }
        lock.unlock()
    }

    private var current: [Mark] {
        lock.lock()
        defer { lock.unlock() }
        return marks
    }

    /// The failure for the first of `places` that lies on a marked volume, by path or by the device of its nearest
    /// existing folder; `nil` without marks, at no cost. Reads the file system: on the job's thread only.
    func failure(for places: [URL]) -> FileFailure? {
        let marks = current
        guard !marks.isEmpty else { return nil }
        for place in places {
            if let mark = marks.first(where: { $0.volume.contains(place) }) {
                return FileFailure(url: place, reason: .ejecting(mark.name))
            }
        }
        guard marks.contains(where: { $0.device != nil }) else { return nil }
        for place in places {
            guard let device = Volumes.nearestFolderDevice(place) else { continue }
            if let mark = marks.first(where: { $0.device == device }) {
                return FileFailure(url: place, reason: .ejecting(mark.name))
            }
        }
        return nil
    }
}

/// The decider a job hands to its work. It tells the center while a question is open, and once the job is
/// cancelled it asks nothing more and turns a late answer into a cancel, so nothing acts on it.
struct JobDecider: TransferDecider {
    let inner: TransferDecider
    let control: OperationControl
    /// Called on the job's thread before (`true`) and after (`false`) every question; must not block.
    let asking: @Sendable (Bool) -> Void

    func resolve(_ conflict: Conflict) -> (choice: ConflictChoice, forAll: Bool)? {
        ask(nil) { inner.resolve(conflict) }
    }

    func handle(_ failure: FileFailure) -> FailureChoice {
        ask(.cancel) { inner.handle(failure) }
    }

    func confirmPermanentDeletion(of urls: [URL]) -> Bool {
        ask(false) { inner.confirmPermanentDeletion(of: urls) }
    }

    private func ask<T>(_ cancelled: T, _ question: () -> T) -> T {
        guard !control.isCancelled else { return cancelled }
        asking(true)
        let answer = question()
        asking(false)
        return control.isCancelled ? cancelled : answer
    }
}

/// Remembers where the Trash put items, so that undo can tell an item coming back from the Trash.
final class RecordingTrasher: Trasher, @unchecked Sendable {
    private let inner: any Trasher
    private let lock = NSLock()
    private var places: [URL] = []

    init(_ inner: any Trasher) {
        self.inner = inner
    }

    func trash(_ url: URL) throws -> URL {
        let place = try inner.trash(url)
        lock.lock()
        places.append(place)
        lock.unlock()
        return place
    }

    var trashed: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return places
    }
}

/// What a finished job leaves for the center: its undo entry, the moves for favourites and sort orders, and
/// the folders whose contents changed.
struct JobReport: @unchecked Sendable {
    var entry: UndoEntry?
    /// The entry's place in the history; `nil` puts it at the job's id.
    var order: Int?
    /// Stored with the entry, see `UndoHistory.Stored.lastFailure`.
    var lastFailure: FileFailure?
    /// Undo only: it failed, so the undos waiting behind it must not start, also when its entry was given up.
    var failed = false
    var moves: [(from: URL, to: URL)] = []
    var folders: [URL] = []
    /// Undo only: see `OperationOutcome.foldersPutBack`.
    var foldersPutBack: [FolderIdentity: FolderIdentity?] = [:]

    /// Parents of everything an outcome placed, moved or will take back, without doubles.
    static func folders(of outcome: OperationOutcome, steps: [UndoStep], also extra: [URL] = []) -> [URL] {
        var urls: [URL] = outcome.placed + outcome.moved.flatMap { [$0.from, $0.to] }
        for step in steps {
            switch step {
            case .moveBack(let now, let original, _, _, _): urls += [now, original]
            case .trashCreated(let url, _): urls.append(url)
            case .recreateFolder(let url, _): urls.append(url)
            }
        }
        return unique(urls.map { $0.deletingLastPathComponent() } + extra)
    }

    static func unique(_ folders: [URL]) -> [URL] {
        var seen: Set<String> = []
        return folders.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}

/// What an undo in line waits for.
enum UndoWait: Equatable {
    /// The job it is bound to, to take back its entry.
    case job(Int)
    /// Its job left nothing or got queued, paused or asked: it answers `nil`.
    case nothing
}

/// One job as the center keeps it. Main actor only.
@MainActor
final class JobRecord {
    enum Kind {
        /// Rename and new folder: short, never cancelled.
        case quick
        case transfer, trash, undo
    }

    enum Phase {
        case preparing, waiting, running
    }

    let id: Int
    let kind: Kind
    var action: UndoEntry.Action
    /// Folder and volumes change only for an undo that waited, once it takes its entry.
    var folder: URL
    /// `URL.volumeKey` of every place the job reads or writes.
    var volumes: Set<String>
    /// Every place the job reads or writes, as given; set with `volumes`.
    var places: [URL]
    var phase: Phase
    /// Handed to the queue of transfers across volumes: an undo does not wait for it.
    var isQueued = false
    var isPaused = false
    var isCancelled = false
    /// Set when its end begins: cancel, pause and resume no longer reach it.
    var isEnding = false
    /// Undo only: hands the job to the undo lane once the undos before it have ended.
    var launch: (() -> Void)?
    /// Undo only: what it still waits for before it has an entry; `nil` once bound to one.
    var waitsFor: UndoWait?
    /// Undo only, while it waits for a job: binds it to the entry that job left.
    var bindUndo: ((UndoHistory.Stored) -> Void)?
    /// Undo only: answers `nil` when it has nothing to take back after all.
    var answerNothing: (() -> Void)?
    /// Open questions; more than one only for a moment, when the next starts before the end of the last arrived.
    var questions = 0
    var progress = TransferProgress(items: 0, totalItems: 0, bytes: 0, totalBytes: 0)
    let control = OperationControl()
    let gate = StartGate()
    let progressGate: ProgressGate
    let trasher: RecordingTrasher
    /// Ends the job without starting its work: the report and the call's answer for that case.
    var notStarted: (report: JobReport, resume: () -> Void)?
    /// Undo only: the entry it took back, from the call until it starts. Held here, not in the history, so that the
    /// rebind after an earlier undo's copy back reaches it too; it is read when the undo starts.
    var heldEntry: UndoEntry?

    init(
        id: Int, kind: Kind, action: UndoEntry.Action, folder: URL, places: [URL], phase: Phase,
        trasher: any Trasher, now: @escaping @Sendable () -> TimeInterval, progressInterval: TimeInterval
    ) {
        self.id = id
        self.kind = kind
        self.action = action
        self.folder = folder
        self.places = places
        volumes = Set(places.map(\.volumeKey))
        self.phase = phase
        self.trasher = RecordingTrasher(trasher)
        progressGate = ProgressGate(now: now, interval: progressInterval)
    }

    var state: OperationCenter.State {
        if questions > 0 { return .asking }
        if isPaused { return .paused }
        switch phase {
        case .preparing: return .preparing
        case .waiting: return .waiting
        case .running: return .running
        }
    }

    var job: OperationCenter.Job {
        OperationCenter.Job(
            id: id, action: action, folder: folder, state: state, progress: progress, isCancelled: isCancelled,
            places: places, isQueued: isQueued)
    }
}
