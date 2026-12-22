import Darwin
import Foundation

/// Runs every file operation of all windows and keeps their undo history. Rename and new folder, trash, and moves
/// within a volume or copies that clone each start at once on their own serial lane of their volume, so a paused
/// copy, an open question or a hanging drive holds up nothing else; other transfers wait in one serial queue, and
/// undos in a lane of their own, in the order the user asked for them. The questions before a transfer, and the
/// first look of a trash, run at once on a work item of their own, while the user is still there. All state lives
/// on the main actor; the work never waits for the main thread, it only posts to it.
@MainActor
public final class OperationCenter {
    public enum State: Equatable, Sendable {
        case preparing, waiting, running, paused, asking
    }

    public struct Job: Identifiable, Equatable {
        public let id: Int
        /// For a transfer, packing and unpacking the count of its sources until it ends.
        public var action: UndoEntry.Action
        public var folder: URL
        public var state: State
        public var progress: TransferProgress
        /// Cancelled and still ending: a question it shows can be closed.
        public var isCancelled: Bool
        /// Every place it reads or writes: sources and target, the items of a trash, the places of an undo's entry.
        public var places: [URL] = []
        /// Runs, or waits, in the one queue of work that spans volumes; the others run on a volume's lane.
        public var isQueued = false
    }

    /// Where a job's work runs.
    /// Each volume has three serial lanes that never wait for each other: names (rename, new folder), trash,
    /// and transfers that only rename or clone. What spans volumes waits in the queue.
    enum Lane: Sendable {
        case names(String)
        case trash(String)
        case transfers(String)
        case queue
        /// Every undo, one after the other.
        case undo
    }

    /// Test hooks; they run on the job's thread.
    struct Hooks: Sendable {
        /// After a job took its turn on its lane or the queue, before its work.
        var beforeRun: (@Sendable (Int) -> Void)?
        /// After a job's work is done, before its end is posted to the main thread.
        var afterRun: (@Sendable (Int) -> Void)?
        /// After the questions before the start, once their result is posted to the main thread.
        var afterPrepare: (@Sendable (Int) -> Void)?
        /// Before a transfer prepares, on its own thread.
        var beforePrepare: (@Sendable (Int) -> Void)?
        /// For every progress value the work reports, after the gate has it.
        var progressOffered: (@Sendable (Int, TransferProgress) -> Void)?
        /// Packing and unpacking, see `ArchiveJob.Hooks`.
        var archives = ArchiveJob.Hooks()
        var beforeCleaning: (@Sendable (URL) -> Void)?
        var afterCleaning: (@Sendable (URL) -> Void)?
    }

    /// At every change of `jobs` or `undoAction`; for progress at most ten times per second per job.
    public var onChange: (() -> Void)?
    /// Once per job end, also after failure and cancel: the parent folders of everything that came, went or was
    /// renamed.
    public var onFoldersChanged: (([URL]) -> Void)?
    /// For every item that left its place, before `onFoldersChanged`. Not for items coming back from the Trash:
    /// their old place still has its remembered settings.
    public var onMoved: ((_ from: URL, _ to: URL) -> Void)?

    let environment: OperationEnvironment
    let isAlive: @Sendable (Int32) -> Bool
    let now: @Sendable () -> TimeInterval
    let progressInterval: TimeInterval
    var hooks = Hooks()

    var records: [Int: JobRecord] = [:]
    var order: [Int] = []
    var nextID = 1
    var history = UndoHistory()
    /// Where the Trash put items of this run's jobs, so that undo does not report them as moves.
    var trashPlaces: Set<URL> = []
    var idleWaiters: [CheckedContinuation<Void, Never>] = []
    var lanes: [String: DispatchQueue] = [:]
    /// One serial queue per volume for cleaning leftovers, apart from every lane.
    var cleaners: [String: DispatchQueue] = [:]
    /// Undos not yet handed to their lane, in the order of the calls: bound to an entry, or still waiting for
    /// the job they are bound to.
    var undoLine: [JobRecord] = []
    /// The undo on its lane, until it ends.
    var runningUndo: Int?
    /// Ends that have begun and not finished: undos that let go of their job end only after them.
    var endDepth = 0
    /// While undos that let go of their job are ended, so that this is not started again from inside.
    var isSettlingUndos = false
    let queue = DispatchQueue(label: "net.erchen.finderchen.queue", qos: .userInitiated)
    /// Folders whose leftovers were cleaned since the start.
    var cleanedFolders: Set<String> = []
    /// The visible name a receiving folder of an ended run gets when it is found; set by the app (its text is the
    /// app's). Without it such folders are left alone, never deleted.
    public var receivedFolderName: String?
    /// Volumes that are being ejected; every job checks them before its first change.
    let ejectMarks = EjectMarks()

    public convenience init(environment: OperationEnvironment) {
        self.init(environment: environment, isAlive: Leftovers.isAlive, now: { ProcessInfo.processInfo.systemUptime })
    }

    init(
        environment: OperationEnvironment, isAlive: @escaping @Sendable (Int32) -> Bool,
        now: @escaping @Sendable () -> TimeInterval, progressInterval: TimeInterval = ProgressGate.interval
    ) {
        self.environment = environment
        self.isAlive = isAlive
        self.now = now
        self.progressInterval = progressInterval
    }

    public var jobs: [Job] { order.compactMap { records[$0]?.job } }

    /// What ⌘Z takes back next: the newest job on its way that no undo waits for yet, else the newest entry.
    /// `undo` is bound to exactly this.
    public var undoAction: UndoEntry.Action? {
        (unboundJobs().map(\.action) + history.actions).first
    }

    /// Whether a job that reads from or writes to the volume has not ended, waiting and preparing ones included.
    public func isBusy(on volume: URL) -> Bool {
        let key = volume.volumeKey
        return records.values.contains { $0.volumes.contains(key) }
    }

    /// The volume at `volume` is being ejected: from now on every job whose places lie on it, by path or by the
    /// device of their nearest existing folder, fails with `.ejecting(name)` before its first change. Jobs that are
    /// past that check are in `jobs` already. `device` is the volume's `st_dev`, `nil` when it could not be read.
    public func markEjecting(_ volume: URL, device: Int32?, name: String) {
        ejectMarks.add(EjectMarks.Mark(volume: volume, device: device, name: name))
    }

    public func unmarkEjecting(_ volume: URL) {
        ejectMarks.remove(volume)
    }

    // MARK: - Operations

    public func rename(_ item: URL, to name: String) async -> Result<URL, FileFailure> {
        let folder = item.deletingLastPathComponent()
        return await withCheckedContinuation { continuation in
            let record = makeRecord(.quick, action: .rename, folder: folder, places: [item])
            let marks = ejectMarks
            let environment = environment
            start(record, on: .names(item.volumeKey)) {
                if let failure = marks.failure(for: [item]) {
                    return (JobReport(), { continuation.resume(returning: .failure(failure)) })
                }
                let (result, step, moved) = FileJobs.rename(item, to: name, companions: environment.companions())
                var report = JobReport(folders: [folder])
                if case .success(let renamed) = result, moved {
                    report.entry = step.map { UndoEntry(action: .rename, steps: [$0]) }
                    report.moves = [(from: item, to: renamed)]
                }
                return (report, { continuation.resume(returning: result) })
            }
        }
    }

    public func createFolder(named name: String, in folder: URL) async -> Result<URL, FileFailure> {
        await withCheckedContinuation { continuation in
            let record = makeRecord(.quick, action: .newFolder, folder: folder, places: [folder])
            let marks = ejectMarks
            let environment = environment
            start(record, on: .names(folder.volumeKey)) {
                if let failure = marks.failure(for: [folder]) {
                    return (JobReport(), { continuation.resume(returning: .failure(failure)) })
                }
                let (result, step) = FileJobs.createFolder(
                    named: name, in: folder, companions: environment.companions())
                let entry = step.map { UndoEntry(action: .newFolder, steps: [$0]) }
                return (JobReport(entry: entry, folders: [folder]), { continuation.resume(returning: result) })
            }
        }
    }

    /// The items are looked at and bound to their identities at once; the job then waits for its lane.
    public func trash(_ items: [URL], decider: TransferDecider) async -> OperationOutcome {
        await withCheckedContinuation { continuation in
            let folder = items.first?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/")
            let record = makeRecord(
                .trash, action: .trash(items.count), folder: folder, places: items, phase: .preparing)
            record.notStarted = (JobReport(), { continuation.resume(returning: Self.cancelled) })
            let control = record.control
            let jobDecider = jobDecider(record, decider)
            let run = TrashRun(
                items, environment: jobEnvironment(record), control: control, decider: jobDecider, asking: jobDecider.asking)
            let lane = lane(forTrash: items)
            let id = record.id
            let hooks = hooks
            let marks = ejectMarks
            DispatchQueue.global(qos: .userInitiated).async {
                let result: Result<Lane, Error>
                do {
                    if let failure = marks.failure(for: items) { throw failure }
                    try run.prepare()
                    result = .success(lane)
                } catch {
                    result = .failure(error)
                }
                self.post {
                    $0.prepared(
                        id, lane: result, then: {},
                        failed: { error in
                            if let failure = error as? FileFailure, case .ejecting = failure.reason {
                                var outcome = OperationOutcome()
                                outcome.failure = failure
                                return outcome
                            }
                            return Self.marked(run.lookOutcome, control)
                        },
                        continuation
                    ) {
                        let outcome = Self.marked(run.run(), control)
                        let entry = UndoEntry(action: .trash(outcome.undo.count), steps: outcome.undo)
                        let folders = JobReport.folders(
                            of: outcome, steps: outcome.undo, also: items.map { $0.deletingLastPathComponent() })
                        return (JobReport(entry: entry, folders: folders), outcome)
                    }
                }
                hooks.afterPrepare?(id)
            }
            notify()
        }
    }

    /// `prepared` runs on the main thread once the questions before the start are answered, before any change.
    public func transfer(
        _ request: TransferRequest, decider: TransferDecider, prepared: @escaping () -> Void
    ) async -> OperationOutcome {
        await withCheckedContinuation { continuation in
            let count = request.sources.count
            let record = makeRecord(
                .transfer, action: request.kind == .move ? .move(count) : .copy(count), folder: request.folder,
                places: request.sources + [request.folder], phase: .preparing)
            record.notStarted = (JobReport(), { continuation.resume(returning: Self.cancelled) })
            let environment = jobEnvironment(record)
            let transfer = Transfer(
                request, environment: environment, control: record.control, decider: jobDecider(record, decider),
                progress: progressReporter(record))
            let id = record.id
            let hooks = hooks
            let control = record.control
            let marks = ejectMarks
            let places = record.places
            // Never on a lane or the queue: a question must not wait for other jobs, nor block them.
            DispatchQueue.global(qos: .userInitiated).async {
                hooks.beforePrepare?(id)
                let lane: Result<Lane, Error>
                do {
                    // Before the preparation, not on the lane right before the first change: a link that is
                    // pointed onto the volume between the eject's look at the jobs and the start of a job waiting in
                    // the queue is not caught. Accepted: it takes a change of a link at that very moment.
                    if let failure = marks.failure(for: places) { throw failure }
                    try transfer.prepare()
                    lane = .success(Self.lane(for: request, environment))
                } catch {
                    lane = .failure(error)
                }
                self.post {
                    $0.prepared(
                        id, lane: lane, then: prepared, failed: { Self.failedOutcome($0, request) }, continuation
                    ) {
                        let outcome = Self.marked(transfer.run(), control)
                        return (Self.report(of: outcome, request: request), outcome)
                    }
                }
                hooks.afterPrepare?(id)
            }
            notify()
        }
    }

    /// Takes back what `undoAction` names at the call; `nil` when there is nothing. That is either the newest
    /// entry, taken at once, so a second call takes the one before it, or a job the user started after the newest
    /// entry that is still on its way at once (not queued, paused or asking). An undo bound to a job waits for it
    /// alone and takes back its entry; when the job leaves none, or is queued, paused or asks while the undo waits,
    /// the undo answers `nil` and touches nothing. Undos run one at a time in the order of the calls; one that waits
    /// holds back those behind it. What one could not take back goes back to its place in the history, and the
    /// undos behind it then end untouched.
    public func undo(decider: TransferDecider) async -> OperationOutcome? {
        if let job = unboundJobs().first {
            return await withCheckedContinuation { continuation in
                let record = makeRecord(.undo, action: job.action, folder: job.folder, places: [])
                record.notStarted = (JobReport(), { continuation.resume(returning: Self.cancelled) })
                record.waitsFor = .job(job.id)
                record.bindUndo = { [unowned self, unowned record] taken in
                    line(record, taken: taken, decider: decider, continuation)
                }
                record.answerNothing = { continuation.resume(returning: nil) }
                undoLine.append(record)
                notify()
                launchNextUndo()
            }
        }
        guard let taken = history.takeNewest() else { return nil }
        return await withCheckedContinuation { continuation in
            let record = makeRecord(.undo, action: taken.entry.action, folder: Self.folder(of: taken.entry), places: [])
            line(record, taken: taken, decider: decider, continuation)
            undoLine.append(record)
            notify()
            launchNextUndo()
        }
    }

    // MARK: - Control

    public func pause(_ id: Int) {
        guard let record = records[id], record.kind != .quick, !record.isEnding, !record.isCancelled, !record.isPaused
        else { return }
        record.isPaused = true
        record.control.pause()
        notify()
    }

    public func resume(_ id: Int) {
        guard let record = records[id], !record.isEnding, record.isPaused else { return }
        record.isPaused = false
        record.control.resume()
        notify()
    }

    /// A job that has not started ends at once and changed nothing. A running one stops at its next safe point;
    /// a question it shows is answered by the UI, and whatever the answer, it counts as cancel.
    public func cancel(_ id: Int) {
        guard let record = records[id], record.kind != .quick, !record.isEnding, !record.isCancelled else { return }
        record.isCancelled = true
        record.isPaused = false
        record.control.cancel()
        switch record.phase {
        case .preparing:
            endNotStarted(record)
        case .waiting where record.gate.drop():
            endNotStarted(record)
        case .waiting, .running:
            notify()
        }
    }

    /// Cancels every job but those `keeping` keeps, and returns once none runs any more (the kept ones too), so no
    /// partial name of this process is left. A kept job that is paused goes on: nobody would resume it otherwise.
    /// Undos in line end first, untouched, from the last one: ending one never lets another start.
    public func cancelAll(keeping keep: (Job) -> Bool = { _ in false }) async {
        for record in undoLine.reversed() where !keep(record.job) { cancel(record.id) }
        for id in order {
            guard let record = records[id] else { continue }
            if keep(record.job) { resume(id) } else { cancel(id) }
        }
        guard !records.isEmpty else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }
}
