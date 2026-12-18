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
            id: nextID, kind: kind, action: action, folder: folder, places: places, phase: phase, trasher: environment.trasher, now: now, progressInterval: progressInterval)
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
        let offered = hooks.progressOffered
        return { progress in
            let delay = gate.offer(progress)
            if let delay { self.scheduleProgress(id, gate: gate, after: delay) }
            offered?(id, progress)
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
        if case .queue = lane { record.isQueued = true }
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
        let key: String
        switch lane {
        case .queue: return queue
        case .names(let volume): key = "names " + volume
        case .trash(let volume): key = "trash " + volume
        case .transfers(let volume): key = "transfers " + volume
        case .undo: key = "undo"
        }
        if let existing = lanes[key] { return existing }
        let created = DispatchQueue(label: "net.erchen.finderchen.lane", qos: .userInitiated)
        lanes[key] = created
        return created
    }

    /// The serial queue that cleans leftovers on a volume; it shares nothing with the lanes.
    func cleaner(for volume: String) -> DispatchQueue {
        if let existing = cleaners[volume] { return existing }
        let created = DispatchQueue(label: "net.erchen.finderchen.cleaner", qos: .utility)
        cleaners[volume] = created
        return created
    }

    func lane(forTrash items: [URL]) -> Lane {
        let volumes = Set(items.map(\.volumeKey))
        return volumes.count == 1 ? .trash(volumes.first!) : .queue
    }

    /// The jobs an undo asked for before `bound` may wait for, newest first: started by the user after the
    /// newest entry and still on their way at once. Not undos, not what is queued, paused, asks a question or is
    /// ending (its entry is in the history already).
    func awaitedJobs(before bound: Int) -> [JobRecord] {
        let newest = history.newestOrder ?? 0
        return order.reversed().compactMap { records[$0] }.filter { record in
            record.kind != .undo && record.id > newest && record.id < bound && Self.isOnItsWay(record)
                && !record.isEnding
        }
    }

    static func isOnItsWay(_ record: JobRecord) -> Bool {
        !record.isQueued && !record.isPaused && record.questions == 0
    }

    /// The jobs a new undo can be bound to: awaited, and no undo waits for them yet.
    func unboundJobs() -> [JobRecord] {
        awaitedJobs(before: nextID).filter { job in !undoLine.contains { $0.waitsFor == .job(job.id) } }
    }

    /// Undos that wait for a job that got queued, paused or asks let go of it and answer `nil`; then the next
    /// undo in line starts. Not while a job ends: its end binds or releases the undos waiting for it first.
    func settleUndos() {
        guard endDepth == 0, !isSettlingUndos else { return }
        isSettlingUndos = true
        defer { isSettlingUndos = false }
        for record in undoLine where records[record.id] != nil {
            guard case let .job(id) = record.waitsFor else { continue }
            if let job = records[id], Self.isOnItsWay(job) { continue }
            record.waitsFor = .nothing
        }
        for record in undoLine where record.waitsFor == .nothing && records[record.id] != nil {
            undoLine.removeAll { $0 === record }
            end(record, report: JobReport(), resume: record.answerNothing ?? {})
        }
        launchNextUndo()
    }

    /// `record` ends: an undo waiting for it takes its entry, or answers `nil` when it leaves none.
    private func bindUndos(waitingFor record: JobRecord, order: Int) {
        for undo in undoLine where undo.waitsFor == .job(record.id) && records[undo.id] != nil {
            if let taken = history.take(at: order) {
                undo.waitsFor = nil
                undo.bindUndo?(taken)
            } else {
                undo.waitsFor = .nothing
            }
            undo.bindUndo = nil
        }
    }

    /// Gives `record` the entry it takes back and puts it in line for the undo lane.
    func line(
        _ record: JobRecord, taken: UndoHistory.Stored, decider: TransferDecider,
        _ continuation: CheckedContinuation<OperationOutcome?, Never>
    ) {
        let entry = taken.entry
        record.heldEntry = entry
        record.action = entry.action
        record.waitsFor = nil
        record.folder = Self.folder(of: entry)
        record.places = Self.places(of: entry.steps)
        record.volumes = Set(record.places.map(\.volumeKey))
        record.notStarted = (
            JobReport(entry: entry, order: taken.order, lastFailure: taken.lastFailure),
            { continuation.resume(returning: Self.cancelled) }
        )
        let control = record.control
        let runner = UndoRunner(
            environment: jobEnvironment(record), control: control, decider: jobDecider(record, decider),
            progress: progressReporter(record))
        let marks = ejectMarks
        let places = record.places
        record.launch = { [unowned self, unowned record] in
            // The entry as it is now: rebound meanwhile if an undo before this one copied a folder back.
            let entry = record.heldEntry ?? entry
            record.heldEntry = nil
            start(record, on: .undo) {
                if let failure = marks.failure(for: places) {
                    // Refused before any change: the entry goes back as it was and does not count towards giving up.
                    var outcome = OperationOutcome()
                    outcome.failure = failure
                    outcome.undone = entry.action
                    let report = JobReport(entry: entry, order: taken.order, lastFailure: taken.lastFailure, failed: true)
                    let final = outcome
                    return (report, { continuation.resume(returning: final) })
                }
                let (remaining, result) = runner.run(entry)
                var outcome = Self.marked(result, control)
                outcome.undone = entry.action
                let undone = Array(entry.steps[(remaining?.steps.count ?? 0)...])
                var report = JobReport(
                    entry: remaining, order: taken.order, lastFailure: taken.lastFailure, moves: outcome.moved,
                    folders: JobReport.folders(of: outcome, steps: undone))
                report.foldersPutBack = outcome.foldersPutBack
                Self.count(&report, &outcome, undone: undone.count)
                let final = outcome
                return (report, { continuation.resume(returning: final) })
            }
        }
    }

    /// Hands the oldest undo in line to the undo lane, unless one is there already or the oldest still waits
    /// for its job. The next one starts only after the one before has ended, so it can still be held back when
    /// that one left something behind.
    func launchNextUndo() {
        guard runningUndo == nil else { return }
        while let record = undoLine.first {
            if records[record.id] != nil, record.waitsFor != nil { return }
            undoLine.removeFirst()
            guard records[record.id] != nil, let launch = record.launch else { continue }
            record.launch = nil
            runningUndo = record.id
            launch()
            return
        }
    }

    /// After an undo ran: a failure counts towards giving the entry up, a cancel by the user does not. Taking
    /// back a step starts the count again, also when the undo was then cancelled. The entry is given up when it
    /// failed again in the same way without taking anything back.
    nonisolated static func count(_ report: inout JobReport, _ outcome: inout OperationOutcome, undone: Int) {
        guard report.entry != nil else { return }
        if undone > 0 { report.lastFailure = nil }
        guard let failure = outcome.failure, !outcome.isCancelled else { return }
        report.failed = true
        if undone == 0, failure == report.lastFailure {
            report.entry = nil
            outcome.undoGivenUp = true
        } else {
            report.lastFailure = failure
        }
    }

    /// The undos waiting behind `record` as its end begins. Undos asked for later, also from its own callbacks,
    /// are not among them: they took their entry after it ended and run after it.
    private func undosBehind(_ record: JobRecord) -> [JobRecord] {
        if runningUndo == record.id { return undoLine }
        guard let position = undoLine.firstIndex(where: { $0 === record }) else { return [] }
        return Array(undoLine[(position + 1)...])
    }

    /// An undo ended. When it left something behind, the undos that waited behind it as its end began end
    /// untouched and their entries go back to their places; else the next one starts.
    private func undoEnded(_ record: JobRecord, leftBehind: Bool, behind: [JobRecord]) {
        record.launch = nil
        if runningUndo == record.id { runningUndo = nil }
        undoLine.removeAll { $0 === record }
        if leftBehind && !behind.isEmpty {
            undoLine.removeAll { candidate in behind.contains { $0 === candidate } }
            for waiting in behind where records[waiting.id] != nil {
                waiting.isCancelled = true
                waiting.launch = nil
                // One still bound to a job lets go of it: that entry stays in the history.
                waiting.waitsFor = nil
                waiting.bindUndo = nil
                endNotStarted(waiting)
            }
        }
        launchNextUndo()
    }

    /// After the questions: at once when it only renames or clones, else in the queue. Reads the disk.
    nonisolated static func lane(for request: TransferRequest, _ environment: OperationEnvironment) -> Lane {
        let folder = request.folder
        let isImmediate = request.sources.allSatisfy {
            request.kind == .copy ? environment.canClone($0, folder) : environment.isSameVolume($0, folder)
        }
        return isImmediate ? .transfers(folder.volumeKey) : .queue
    }

    nonisolated func post(_ body: @escaping @MainActor (OperationCenter) -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { body(self) } }
    }

    // MARK: - Messages from the work

    /// The questions before the start are answered (transfer) or the items are bound (trash).
    func prepared(
        _ id: Int, lane: Result<Lane, Error>, then preparedCallback: () -> Void,
        failed: (Error) -> OperationOutcome, _ continuation: CheckedContinuation<OperationOutcome, Never>,
        work: @escaping @Sendable () -> (JobReport, OperationOutcome)
    ) {
        guard let record = records[id] else { return }  // cancelled while preparing: ended already
        switch lane {
        case .failure(let error):
            let outcome = failed(error)
            end(record, report: JobReport(), resume: { continuation.resume(returning: outcome) })
        case .success(let lane):
            // Before the work can start; a cancel from it ends the job unstarted.
            preparedCallback()
            guard records[id] != nil else { return }
            record.phase = .waiting
            start(record, on: lane) {
                let (report, outcome) = work()
                return (report, { continuation.resume(returning: outcome) })
            }
        }
    }

    nonisolated static func failedOutcome(_ error: Error, _ request: TransferRequest) -> OperationOutcome {
        var outcome = OperationOutcome()
        if error is Cancelled {
            outcome.isCancelled = true
        } else {
            outcome.failure = error as? FileFailure ?? FileFailure(url: request.folder, reason: .other(0))
        }
        return outcome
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
        // From here on cancel, pause and resume leave it alone, also from the notices below.
        record.isEnding = true
        endDepth += 1
        record.bindUndo = nil
        // The entry goes into the history before any notice: an undo asked for from one of them, and an undo
        // waiting for this job, take it.
        if let entry = report.entry {
            history.push(entry, at: report.order ?? record.id, lastFailure: report.lastFailure)
        }
        rebind(report.foldersPutBack)
        if record.kind != .undo { bindUndos(waitingFor: record, order: report.order ?? record.id) }
        // Fixed before any callback: an undo asked for from one of them is not waiting behind this one.
        let behind = record.kind == .undo ? undosBehind(record) : []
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
        notify()
        for move in moves { onMoved?(move.from, move.to) }
        onFoldersChanged?(JobReport.unique(report.folders))
        resume()
        if record.kind == .undo { undoEnded(record, leftBehind: report.entry != nil || report.failed, behind: behind) }
        endDepth -= 1
        settleUndos()
        if records.isEmpty {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    /// Every change can make an undo let go of its job: it got queued, paused or asks.
    func notify() {
        settleUndos()
        onChange?()
    }

    // MARK: - Reports

    nonisolated static func report(of outcome: OperationOutcome, request: TransferRequest) -> JobReport {
        // A move into the folder an item already lies in leaves it where it is.
        let placed = outcome.placed.filter { request.kind == .copy || !request.sources.contains($0) }
        let action: UndoEntry.Action = request.kind == .move ? .move(placed.count) : .copy(placed.count)
        return JobReport(
            entry: UndoEntry(action: action, steps: outcome.undo, folderTrees: outcome.folderTrees), moves: outcome.moved,
            folders: JobReport.folders(of: outcome, steps: outcome.undo, also: [request.folder]))
    }

    static func places(of steps: [UndoStep]) -> [URL] {
        steps.flatMap { step -> [URL] in
            switch step {
            case .moveBack(let now, let original, _, _, _): return [now, original]
            case .trashCreated(let url, _), .recreateFolder(let url, _): return [url]
            }
        }
    }

    /// Where the first step of the undo puts or takes something.
    static func folder(of entry: UndoEntry) -> URL {
        switch entry.steps.last {
        case .moveBack(_, let original, _, _, _): return original.deletingLastPathComponent()
        case .trashCreated(let url, _), .recreateFolder(let url, _): return url.deletingLastPathComponent()
        case nil: return URL(fileURLWithPath: "/")
        }
    }
}

extension OperationCenter {
    /// Folders put back by a copy: the history and the entries that undos waiting in line took already (R44).
    func rebind(_ folders: [FolderIdentity: FolderIdentity?]) {
        guard !folders.isEmpty else { return }
        history.rebind(folders)
        for record in undoLine {
            guard var entry = record.heldEntry else { continue }
            entry.rebind(folders)
            record.heldEntry = entry
            // Ended before it starts, it hands back the entry as it is now.
            record.notStarted?.report.entry = entry
        }
    }
}
