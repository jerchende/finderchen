import Foundation

/// How jobs are kept, run and ended. Everything here runs on the main actor except the work closures, which
/// only post back to it.
extension OperationCenter {
    // MARK: - Jobs

    /// A job the user cancelled says so, also when the cancel only turned its last answer into a skip.
    nonisolated static func marked(_ outcome: OperationOutcome, _ control: OperationControl) -> OperationOutcome {
        var outcome = outcome
        if control.isCancelled { outcome.isCancelled = true }
        return outcome
    }

    static var cancelled: OperationOutcome {
        var outcome = OperationOutcome()
        outcome.isCancelled = true
        return outcome
    }

    func makeRecord(
        _ kind: JobRecord.Kind, action: UndoEntry.Action, folder: URL, places: [URL], phase: JobRecord.Phase = .waiting
    ) -> JobRecord {
        let record = JobRecord(
            id: nextID, kind: kind, action: action, folder: folder, volumes: Set(places.map(\.volumeKey)),
            phase: phase, trasher: environment.trasher, now: now)
        nextID += 1
        records[record.id] = record
        order.append(record.id)
        // No notice yet: a cancel from `onChange` must find the job complete. `start` gives it.
        return record
    }

    func jobEnvironment(_ record: JobRecord) -> OperationEnvironment {
        var environment = environment
        environment.trasher = record.trasher
        return environment
    }

    func jobDecider(_ record: JobRecord, _ decider: TransferDecider) -> JobDecider {
        let id = record.id
        return JobDecider(inner: decider, control: record.control) { began in
            self.post { $0.asking(id, began: began) }
        }
    }

    func progressReporter(_ record: JobRecord) -> @Sendable (TransferProgress) -> Void {
        let gate = record.progressGate
        let id = record.id
        return { progress in
            guard let delay = gate.offer(progress) else { return }
            self.scheduleProgress(id, gate: gate, after: delay)
        }
    }

    nonisolated func scheduleProgress(_ id: Int, gate: ProgressGate, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { self.deliverProgress(id, gate: gate) }
        }
    }

    /// Hands the job's work to its lane. The work answers its report and how to answer the caller.
    func start(
        _ record: JobRecord, on lane: Lane,
        work: @escaping @Sendable () -> (JobReport, @Sendable () -> Void)
    ) {
        let id = record.id
        let gate = record.gate
        let hooks = hooks
        dispatchQueue(for: lane).async {
            guard gate.start() else { return }  // cancelled while waiting: ended already
            self.post { $0.started(id) }
            hooks.beforeRun?(id)
            let (report, resume) = work()
            self.post { $0.finish(id, report: report, resume: resume) }
        }
        notify()
    }

    func dispatchQueue(for lane: Lane) -> DispatchQueue {
        guard case .volume(let key) = lane else { return queue }
        if let existing = lanes[key] { return existing }
        let created = DispatchQueue(label: "net.erchen.finderchen.lane", qos: .userInitiated)
        lanes[key] = created
        return created
    }

    func lane(for items: [URL]) -> Lane {
        let volumes = Set(items.map(\.volumeKey))
        return volumes.count == 1 ? .volume(volumes.first!) : .queue
    }

    /// After the questions: at once when it only renames or clones, else in the queue. Reads the disk.
    nonisolated static func lane(for request: TransferRequest, _ environment: OperationEnvironment) -> Lane {
        let folder = request.folder
        let isImmediate = request.sources.allSatisfy {
            request.kind == .copy ? environment.canClone($0, folder) : environment.isSameVolume($0, folder)
        }
        return isImmediate ? .volume(folder.volumeKey) : .queue
    }

    nonisolated func post(_ body: @escaping @MainActor (OperationCenter) -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { body(self) } }
    }

    // MARK: - Messages from the work

    func prepared(
        _ id: Int, lane: Result<Lane, Error>, transfer: Transfer, request: TransferRequest,
        then preparedCallback: () -> Void, _ continuation: CheckedContinuation<OperationOutcome, Never>
    ) {
        guard let record = records[id] else { return }  // cancelled while preparing: ended already
        switch lane {
        case .failure(let error):
            var outcome = OperationOutcome()
            if error is Cancelled {
                outcome.isCancelled = true
            } else {
                outcome.failure = error as? FileFailure ?? FileFailure(url: request.folder, reason: .other(0))
            }
            end(record, report: JobReport(), resume: { continuation.resume(returning: outcome) })
        case .success(let lane):
            // Before the work can start; a cancel from it ends the job unstarted.
            preparedCallback()
            guard records[id] != nil else { return }
            record.phase = .waiting
            let control = record.control
            start(record, on: lane) {
                let outcome = Self.marked(transfer.run(), control)
                return (Self.report(of: outcome, request: request), { continuation.resume(returning: outcome) })
            }
        }
    }

    private func started(_ id: Int) {
        guard let record = records[id] else { return }
        record.phase = .running
        notify()
    }

    private func asking(_ id: Int, began: Bool) {
        guard let record = records[id] else { return }
        record.questions = max(0, record.questions + (began ? 1 : -1))
        notify()
    }

    private func deliverProgress(_ id: Int, gate: ProgressGate) {
        guard let record = records[id] else { return }  // ended: its final value went out with the end
        if let value = gate.take(), value != record.progress {
            record.progress = value
            notify()
        }
        if let delay = gate.delivered() { scheduleProgress(id, gate: gate, after: delay) }
    }

    private func finish(_ id: Int, report: JobReport, resume: () -> Void) {
        guard let record = records[id] else {
            // Only a job that started reports here, and only a job that never started ends elsewhere.
            assertionFailure("job \(id) ended twice")
            return
        }
        end(record, report: report, resume: resume)
    }

    func endNotStarted(_ record: JobRecord) {
        guard let (report, resume) = record.notStarted else { return }
        end(record, report: report, resume: resume)
    }

    /// The one end of every job.
    private func end(_ record: JobRecord, report: JobReport, resume: () -> Void) {
        if let latest = record.progressGate.latest, latest != record.progress {
            record.progress = latest
            notify()
        }
        records[record.id] = nil
        order.removeAll { $0 == record.id }
        trashPlaces.formUnion(record.trasher.trashed)
        var moves = report.moves
        if record.kind == .undo {
            moves = moves.filter { !trashPlaces.contains($0.from) }
            trashPlaces.subtract(report.moves.map(\.from))
        }
        if let entry = report.entry { history.push(entry) }
        notify()
        for move in moves { onMoved?(move.from, move.to) }
        onFoldersChanged?(JobReport.unique(report.folders))
        resume()
        if records.isEmpty {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    func notify() { onChange?() }

    // MARK: - Reports

    nonisolated static func report(of outcome: OperationOutcome, request: TransferRequest) -> JobReport {
        // A move into the folder an item already lies in leaves it where it is.
        let placed = outcome.placed.filter { request.kind == .copy || !request.sources.contains($0) }
        let action: UndoEntry.Action = request.kind == .move ? .move(placed.count) : .copy(placed.count)
        return JobReport(
            entry: UndoEntry(action: action, steps: outcome.undo), moves: outcome.moved,
            folders: JobReport.folders(of: outcome, steps: outcome.undo, also: [request.folder]))
    }

    static func places(of steps: [UndoStep]) -> [URL] {
        steps.flatMap { step -> [URL] in
            switch step {
            case .moveBack(let now, let original, _, _): return [now, original]
            case .trashCreated(let url, _), .recreateFolder(let url, _): return [url]
            }
        }
    }

    /// Where the first step of the undo puts or takes something.
    static func folder(of entry: UndoEntry) -> URL {
        switch entry.steps.last {
        case .moveBack(_, let original, _, _): return original.deletingLastPathComponent()
        case .trashCreated(let url, _), .recreateFolder(let url, _): return url.deletingLastPathComponent()
        case nil: return URL(fileURLWithPath: "/")
        }
    }
}
