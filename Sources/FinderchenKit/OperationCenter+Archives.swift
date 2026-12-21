import Foundation

/// Packing and unpacking: looked at at once like a transfer, then in the one queue of work that takes its time.
extension OperationCenter {
    /// Packs `items` into one new archive in the folder of the first: named after a single item, else `severalName`,
    /// with ".zip", and numbered when that is taken. Asks `decider` about sources that cannot be read.
    public func pack(_ items: [URL], severalName: String, decider: TransferDecider) async -> OperationOutcome {
        let folder = items.first?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/")
        return await run(.pack(items.count), items, into: [folder], decider: decider) {
            PackJob(
                items, severalName: severalName, environment: $0, control: $1, decider: $2, hooks: $3, progress: $4)
        }
    }

    /// Unpacks each archive beside itself, whole or not at all. `archiveRefusals` names those that were refused; when
    /// every one is refused or skipped at the first look, the call answers at once, without a turn in the queue.
    public func unpack(_ archives: [URL], decider: TransferDecider) async -> OperationOutcome {
        return await run(
            .unpack(archives.count), archives, into: JobReport.unique(archives.map { $0.deletingLastPathComponent() }),
            notUnpacked: JobReport.unique(archives), decider: decider
        ) {
            UnpackJob(archives, environment: $0, control: $1, decider: $2, hooks: $3, progress: $4)
        }
    }

    private func run(
        _ action: UndoEntry.Action, _ items: [URL], into folders: [URL], notUnpacked: [URL] = [], decider: TransferDecider,
        make: (
            OperationEnvironment, OperationControl, TransferDecider, ArchiveJob.Hooks, @escaping (TransferProgress) -> Void
        ) -> ArchiveJob
    ) async -> OperationOutcome {
        await withCheckedContinuation { continuation in
            let places = items + folders
            let record = makeRecord(
                .archive, action: action, folder: folders.first ?? URL(fileURLWithPath: "/"), places: places,
                phase: .preparing)
            var cancelled = Self.cancelled
            cancelled.notUnpacked = notUnpacked
            record.notStarted = (JobReport(), { [cancelled] in continuation.resume(returning: cancelled) })
            let control = record.control
            let job = make(
                jobEnvironment(record), control, jobDecider(record, decider), hooks.archives, progressReporter(record))
            let id = record.id
            let hooks = hooks
            let marks = ejectMarks
            // Never on a lane or the queue: reading an archive or a tree takes seconds, and a question the user's time.
            DispatchQueue.global(qos: .userInitiated).async {
                hooks.beforePrepare?(id)
                let lane: Result<Lane, Error>
                do {
                    if let failure = marks.failure(for: places) { throw failure }
                    try job.prepare()
                    lane = .success(.queue)
                } catch {
                    lane = .failure(error)
                }
                self.post {
                    $0.prepared(
                        id, lane: lane, then: {}, failed: { Self.marked(job.outcome(endedBy: $0), control) }, continuation
                    ) {
                        let outcome = Self.marked(job.run(), control)
                        let report = JobReport(
                            entry: UndoEntry(action: job.action, steps: outcome.undo),
                            folders: JobReport.folders(of: outcome, steps: outcome.undo, also: folders))
                        return (report, outcome)
                    }
                }
                hooks.afterPrepare?(id)
            }
            notify()
        }
    }
}
