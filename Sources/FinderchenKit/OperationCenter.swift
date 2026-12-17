import Darwin
import Foundation

/// Runs every file operation of all windows and keeps their undo history. Rename, new folder, trash, moves within
/// a volume and copies that clone start at once on a serial lane of their volume, so a hanging drive holds up
/// nothing else; other transfers wait in one serial queue. The questions before a transfer are asked at once on a
/// work item of their own, while the user is still there. All state lives on the main actor; the work never
/// waits for the main thread, it only posts to it.
@MainActor
public final class OperationCenter {
    public enum State: Equatable, Sendable {
        case preparing, waiting, running, paused, asking
    }

    public struct Job: Identifiable, Equatable {
        public let id: Int
        /// For a transfer the count of its sources until it ends.
        public var action: UndoEntry.Action
        public var folder: URL
        public var state: State
        public var progress: TransferProgress
        /// Cancelled and still ending: a question it shows can be closed.
        public var isCancelled: Bool
    }

    /// Where a job's work runs.
    enum Lane: Sendable {
        case volume(String)
        case queue
    }

    /// Test hooks; they run on the job's thread.
    struct Hooks: Sendable {
        /// After a job took its turn on its lane or the queue, before its work.
        var beforeRun: (@Sendable (Int) -> Void)?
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
    var hooks = Hooks()

    var records: [Int: JobRecord] = [:]
    var order: [Int] = []
    var nextID = 1
    var history = UndoHistory()
    /// Where the Trash put items of this run's jobs, so that undo does not report them as moves.
    var trashPlaces: Set<URL> = []
    var idleWaiters: [CheckedContinuation<Void, Never>] = []
    var lanes: [String: DispatchQueue] = [:]
    let queue = DispatchQueue(label: "net.erchen.finderchen.queue", qos: .userInitiated)
    /// Folders whose leftovers were cleaned since the start.
    var cleanedFolders: Set<String> = []

    public convenience init(environment: OperationEnvironment) {
        self.init(environment: environment, isAlive: Leftovers.isAlive, now: { ProcessInfo.processInfo.systemUptime })
    }

    init(
        environment: OperationEnvironment, isAlive: @escaping @Sendable (Int32) -> Bool,
        now: @escaping @Sendable () -> TimeInterval
    ) {
        self.environment = environment
        self.isAlive = isAlive
        self.now = now
    }

    public var jobs: [Job] { order.compactMap { records[$0]?.job } }

    /// The entry ⌘Z takes back next; running jobs are not in it.
    public var undoAction: UndoEntry.Action? { history.last?.action }

    /// Whether a job that reads from or writes to the volume has not ended, waiting and preparing ones included.
    public func isBusy(on volume: URL) -> Bool {
        let key = volume.volumeKey
        return records.values.contains { $0.volumes.contains(key) }
    }

    // MARK: - Operations

    public func rename(_ item: URL, to name: String) async -> Result<URL, FileFailure> {
        let folder = item.deletingLastPathComponent()
        return await withCheckedContinuation { continuation in
            let record = makeRecord(.quick, action: .rename, folder: folder, places: [item])
            start(record, on: .volume(item.volumeKey)) {
                let (result, step) = FileJobs.rename(item, to: name)
                var report = JobReport(folders: [folder])
                if case .success(let renamed) = result, let step {
                    report.entry = UndoEntry(action: .rename, steps: [step])
                    report.moves = [(from: item, to: renamed)]
                }
                return (report, { continuation.resume(returning: result) })
            }
        }
    }

    public func createFolder(named name: String, in folder: URL) async -> Result<URL, FileFailure> {
        await withCheckedContinuation { continuation in
            let record = makeRecord(.quick, action: .newFolder, folder: folder, places: [folder])
            start(record, on: .volume(folder.volumeKey)) {
                let (result, step) = FileJobs.createFolder(named: name, in: folder)
                let entry = step.map { UndoEntry(action: .newFolder, steps: [$0]) }
                return (JobReport(entry: entry, folders: [folder]), { continuation.resume(returning: result) })
            }
        }
    }

    public func trash(_ items: [URL], decider: TransferDecider) async -> OperationOutcome {
        await withCheckedContinuation { continuation in
            let folder = items.first?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/")
            let record = makeRecord(.trash, action: .trash(items.count), folder: folder, places: items)
            record.notStarted = (JobReport(), { continuation.resume(returning: Self.cancelled) })
            let control = record.control
            let run = TrashRun(items, environment: jobEnvironment(record), control: control, decider: jobDecider(record, decider))
            start(record, on: lane(for: items)) {
                let outcome = Self.marked(run.run(), control)
                let entry = UndoEntry(action: .trash(run.trashed), steps: outcome.undo)
                let folders = JobReport.folders(
                    of: outcome, steps: outcome.undo, also: items.map { $0.deletingLastPathComponent() })
                return (JobReport(entry: entry, folders: folders), { continuation.resume(returning: outcome) })
            }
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
            // Never on a lane or the queue: a question must not wait for other jobs, nor block them.
            DispatchQueue.global(qos: .userInitiated).async {
                let lane: Result<Lane, Error>
                do {
                    try transfer.prepare()
                    lane = .success(Self.lane(for: request, environment))
                } catch {
                    lane = .failure(error)
                }
                self.post {
                    $0.prepared(id, lane: lane, transfer: transfer, request: request, then: prepared, continuation)
                }
            }
            notify()
        }
    }

    /// Takes back the newest entry; `nil` when there is none. A second call takes the entry before it; what could
    /// not be undone goes back on top.
    public func undo(decider: TransferDecider) async -> OperationOutcome? {
        guard let entry = history.takeLast() else { return nil }
        notify()
        return await withCheckedContinuation { continuation in
            let places = Self.places(of: entry.steps)
            let volumes = Set(places.map(\.volumeKey))
            let record = makeRecord(.undo, action: entry.action, folder: Self.folder(of: entry), places: places)
            record.notStarted = (JobReport(entry: entry), { continuation.resume(returning: Self.cancelled) })
            let control = record.control
            let runner = UndoRunner(
                environment: jobEnvironment(record), control: control, decider: jobDecider(record, decider),
                progress: progressReporter(record))
            start(record, on: volumes.count == 1 ? .volume(volumes.first!) : .queue) {
                let (remaining, result) = runner.run(entry)
                let outcome = Self.marked(result, control)
                let undone = Array(entry.steps[(remaining?.steps.count ?? 0)...])
                let report = JobReport(
                    entry: remaining, moves: outcome.moved, folders: JobReport.folders(of: outcome, steps: undone))
                return (report, { continuation.resume(returning: outcome) })
            }
        }
    }

    // MARK: - Control

    public func pause(_ id: Int) {
        guard let record = records[id], record.kind != .quick, !record.isCancelled, !record.isPaused else { return }
        record.isPaused = true
        record.control.pause()
        notify()
    }

    public func resume(_ id: Int) {
        guard let record = records[id], record.isPaused else { return }
        record.isPaused = false
        record.control.resume()
        notify()
    }

    /// A job that has not started ends at once and changed nothing. A running one stops at its next safe point;
    /// a question it shows is answered by the UI, and whatever the answer, it counts as cancel.
    public func cancel(_ id: Int) {
        guard let record = records[id], record.kind != .quick, !record.isCancelled else { return }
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

    /// Cancels every job and returns once none runs any more, so no partial name of this process is left.
    public func cancelAll() async {
        for id in order { cancel(id) }
        guard !records.isEmpty else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }
}
