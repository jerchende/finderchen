import AppKit
import FinderchenKit

/// A file promised by another app (Mail attachments, Photos): `NSFilePromiseReceiver` in the app, a fake in tests,
/// because AppKit only receives inside a real drop.
protocol PromisedFile: AnyObject {
    /// The types of the promised files. Apple does not guarantee one per file.
    var fileTypes: [String] { get }
    /// The names of the promised files, known once `receive` was called; may be empty.
    var fileNames: [String] { get }
    /// Asks the other app to write into `folder`; `reader` runs on `queue` once per file as it comes, with an error
    /// when that file failed (then the URL means nothing). Only inside the drop.
    func receive(into folder: URL, queue: OperationQueue, reader: @escaping @Sendable (URL, Error?) -> Void)
}

extension NSFilePromiseReceiver: PromisedFile {
    func receive(into folder: URL, queue: OperationQueue, reader: @escaping @Sendable (URL, Error?) -> Void) {
        receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { url, error in
            reader(url, error)
        }
    }
}

/// The receptions of promised files that are open, one entry each; quitting and ejecting ask here, and the ✕ in the
/// status bar ends one (Task 12).
@MainActor
final class OpenReceptions {
    /// One open reception.
    @MainActor
    final class Entry {
        /// Tells it apart in the status bar.
        let id: Int
        /// The folder the files go into.
        let target: URL
        /// How many files it still waits for.
        fileprivate(set) var expected: Int {
            didSet { if expected != oldValue { owner?.onChange?() } }
        }
        fileprivate weak var owner: OpenReceptions?
        private let end: () -> Void
        private static var nextID = 0

        fileprivate init(target: URL, expected: Int, end: @escaping () -> Void) {
            Self.nextID += 1
            id = Self.nextID
            self.target = target
            self.expected = expected
            self.end = end
        }

        /// Ends the reception now, as if the files still missing had failed: what was reported is placed, the rest
        /// is named, and our folder goes. Nothing happens once the reception has ended.
        func finish() { end() }
    }

    private(set) var entries: [Entry] = []
    /// After a reception began or ended, or waits for fewer files.
    var onChange: (() -> Void)?

    fileprivate func began(_ entry: Entry) {
        entry.owner = self
        entries.append(entry)
        onChange?()
    }

    fileprivate func ended(_ entry: Entry) {
        entries.removeAll { $0 === entry }
        onChange?()
    }

    /// Those that still wait for files, as the status bar shows them; after that their files are a job.
    var waiting: [(id: Int, files: Int)] { entries.filter { $0.expected > 0 }.map { ($0.id, $0.expected) } }

    var count: Int { entries.count }

    /// Receptions into folders on the volume that `volume` is the root of.
    func count(on volume: URL) -> Int { entries.filter { volume.contains($0.target.standardizedFileURL) }.count }
}

/// What one drop of promises has received so far; touched on the main thread only.
private final class Reception: @unchecked Sendable {
    /// One promise of the drop.
    struct Promise {
        /// The names it declared, as given.
        var names: [String]
        /// How many calls it is waited for: one per name, else one per type, at least one.
        var expected: Int
        var calls = 0
        /// The names of the files it reported as delivered, as given.
        var reported: [String] = []
    }

    let folder: ReceivingFolder
    let work: DispatchQueue
    var promises: [Promise] = []
    /// Every URL reported as delivered, in order.
    var delivered: [URL] = []
    /// Everything has come, or the reception was finished: what comes now is late.
    var isComplete = false
    var entry: OpenReceptions.Entry?
    /// Once the end message is made: the names it gives as not arrived (as given or as shown) and how many it
    /// counts without a name. A late call for one of them says nothing more. Nil until then.
    var announced: (names: [String], unnamed: Int)?
    /// Late calls that came before the end message was made: a name, or nil for an error.
    var early: [String?] = []

    init(folder: ReceivingFolder, work: DispatchQueue) {
        self.folder = folder
        self.work = work
    }

    var outstanding: Int { promises.reduce(0) { $0 + max($1.expected - $1.calls, 0) } }
}

extension BrowserWindowController {
    // MARK: - Promised files

    /// Receives `promises` into a folder of ours directly in `target`, then hands what arrived to a `.receive`
    /// transfer, so that names that are taken are asked about, and ⌘Z puts them into the Trash. The `mkdir` of our
    /// folder is the one file access on the main thread (ruling R30); when it fails, the drop is refused and the
    /// sheet names the reason. After that the main thread waits for nothing; the reception ends when every promised
    /// file has been called in, or when its entry in `OpenReceptions` is finished. What arrived is placed, kept in a
    /// visible folder of the target, or, given up by the user, put into the Trash: never deleted for good (R37).
    /// Returns whether the drop was taken.
    func receive(_ promises: [PromisedFile], into target: URL) -> Bool {
        // Refused at once, like any other change: while the app quits, and onto a volume that is being ejected as far
        // as that is known without file access.
        guard !promises.isEmpty, canChangeFiles(in: target) else { return false }
        if target.isSamePlace(as: model.folder) { userActed() }
        let folder: ReceivingFolder
        switch ReceivingFolder.create(in: target, partials: services.operations.partials) {
        case let .failure(failure):
            showEnd(JobEnd(.transfer(.receive), requested: [], outcome: Self.failed(failure)))
            return false
        case let .success(created):
            folder = created
        }
        let work = DispatchQueue(label: "net.erchen.finderchen.receive", qos: .userInitiated)
        work.async { folder.bind() }
        let reception = Reception(folder: folder, work: work)
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        for (index, promise) in promises.enumerated() {
            promise.receive(into: folder.url, queue: queue) { [self] url, error in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        // The window is held until the reception ends, also when it closes meanwhile.
                        self.arrived(url, failed: error != nil, promise: index, in: reception)
                    }
                }
            }
        }
        // The names are known now; the number of types need not be the number of files.
        reception.promises = promises.map { promise in
            let names = promise.fileNames
            return Reception.Promise(names: names, expected: names.isEmpty ? max(promise.fileTypes.count, 1) : names.count)
        }
        let entry = OpenReceptions.Entry(target: target, expected: reception.outstanding) { [self] in
            self.complete(reception)
        }
        reception.entry = entry
        services.receptions.began(entry)
        return true
    }

    private func arrived(_ url: URL, failed: Bool, promise index: Int, in reception: Reception) {
        guard !reception.isComplete else {
            // Too late to be placed. The URL of an error means nothing.
            late(failed ? nil : url.lastPathComponent, in: reception)
            return
        }
        reception.promises[index].calls += 1
        if !failed {
            reception.promises[index].reported.append(url.lastPathComponent)
            reception.delivered.append(url)
        }
        let left = reception.outstanding
        reception.entry?.expected = left
        if left == 0 { complete(reception) }
    }

    /// A call after the end. A file that lies in our folder before it is finished is kept with the rest and named
    /// then; one that lies in it after (our folder stayed hidden, or became "Empfangene Dateien") is named with its
    /// place. Otherwise it did not arrive, which is said unless a message named that file already.
    private func late(_ name: String?, in reception: Reception) {
        guard let name else { return lateNotArrived(nil, in: reception) }
        let folder = reception.folder
        reception.work.async {
            let place = folder.lateArrival(name)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch place {
                    case .waiting: break
                    case .hidden: self.showEnd(status: Strings.receivedHidden([name], in: folder.target.lastPathComponent))
                    // Called damaged at the end; the other app says now that it is whole.
                    case let .kept(place): self.showEnd(status: Strings.arrivedAfterAll(name, in: place.lastPathComponent))
                    case .absent: self.lateNotArrived(name, in: reception)
                    }
                }
            }
        }
    }

    /// A late call for a file that is not there (a name, or nil for an error, which stands for one of the files
    /// counted or named as not arrived): said, unless a message named it already.
    private func lateNotArrived(_ name: String?, in reception: Reception) {
        guard var announced = reception.announced else {
            reception.early.append(name)
            return
        }
        if let name, let index = announced.names.firstIndex(where: { $0 == name || $0 == FileNames.shown(name) }) {
            announced.names.remove(at: index)
        } else if announced.unnamed > 0 {
            announced.unnamed -= 1
        } else if name == nil, !announced.names.isEmpty {
            announced.names.removeFirst()
        } else {
            showEnd(status: Strings.notDelivered([name ?? ""]))
            return
        }
        reception.announced = announced
    }

    /// Every file has been called in, or the reception is finished: what was reported and lies in our folder goes
    /// on to the target.
    private func complete(_ reception: Reception) {
        guard !reception.isComplete else { return }
        reception.isComplete = true
        reception.entry?.expected = 0
        let folder = reception.folder
        let reported = reception.delivered
        reception.work.async {
            let used = folder.delivered(reported)
            let present = folder.names() ?? []
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.received(used, present: present, of: reception) }
            }
        }
    }

    /// What lies in our folder goes into the target; what did not arrive is named: what was reported but is not in
    /// our folder, and what did not come of what was declared (by name when the names tell, else by number). What lies
    /// in our folder without having been reported has arrived: it is kept with whatever else stays.
    private func received(_ used: [URL], present: [String], of reception: Reception) {
        let folder = reception.folder
        let usedNames = Set(used.map(\.lastPathComponent))
        // What lies in our folder has arrived, whatever was reported for it: it is kept, never called lost.
        let arrived = Set(present)
        var lost: [String] = []
        var unnamed = 0
        for url in reception.delivered where !usedNames.contains(url.lastPathComponent) && !lost.contains(url.lastPathComponent)
            && !arrived.contains(url.lastPathComponent) {
            lost.append(url.lastPathComponent)
        }
        for promise in reception.promises {
            let came = Set(promise.reported)
            let missing = max(promise.expected - came.count, 0)
            var remaining = promise.names
            for name in came { if let index = remaining.firstIndex(of: name) { remaining.remove(at: index) } }
            if !promise.names.isEmpty, remaining.count == missing {
                lost += remaining.filter { !lost.contains($0) && !arrived.contains($0) }
            } else {
                unnamed += missing
            }
        }
        let reportedNames = Set(reception.promises.flatMap(\.reported))
        // Declared, never reported as delivered, and yet in our folder: the other app failed while writing it.
        let damaged = Set(reception.promises.flatMap(\.names)).subtracting(reportedNames).intersection(arrived)
        let strays = present.filter { !reportedNames.contains($0) && !lost.contains($0) }
        // What lies there unreported most likely is what came without a name.
        unnamed = max(unnamed - strays.count, 0)
        let shown = lost.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let note = shown.isEmpty && unnamed == 0 ? nil : Strings.notDelivered(shown, unnamed: unnamed)
        reception.announced = (shown, unnamed)
        for name in reception.early { lateNotArrived(name, in: reception) }
        reception.early = []
        let receptions = services.receptions
        let trasher = services.operations.trasher
        // However the hand-off ended (placed, refused, an eject mark, a failure, a question answered while
        // quitting): what has arrived and was not placed stays, in a visible folder of the target; what the user gave
        // up goes to the Trash. `end` is the message of the end (with `note`); what is said here is added to it.
        let finish = { [self] (given: OperationDialogs.GivenUp, outcome: OperationOutcome?, end: String?) in
            let placed = Set(outcome?.placedSources.map(\.path) ?? [])
            let letGo = given.paths(of: outcome?.skippedByConflict ?? [])
            let waiting = used.filter { !placed.contains($0.path) }.map(\.lastPathComponent)
            reception.work.async {
                let ending = folder.finish(giveUp: { name in
                    given.all || letGo.contains(folder.url.appendingPathComponent(name).path)
                }, as: Strings.receivedFolder, trasher: trasher)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if let entry = reception.entry { receptions.ended(entry) }
                        reception.entry = nil
                        var parts: [String] = []
                        // Let go by the user's "Überspringen": said, never as if it stayed where it was.
                        let skipped = given.all ? [] : waiting.filter { letGo.contains(folder.url.appendingPathComponent($0).path) }
                        if !skipped.isEmpty { parts.append(Strings.skippedReceived(skipped)) }
                        switch ending {
                        case let .empty(trashed):
                            if !trashed.isEmpty { parts.append(Strings.receivedInTrash(trashed)) }
                        case let .kept(place, names, trashed, notTrashed):
                            if !trashed.isEmpty { parts.append(Strings.receivedInTrash(trashed)) }
                            let rest = names.filter { !notTrashed.contains($0) && !damaged.contains($0) }
                            if !rest.isEmpty { parts.append(Strings.keptReceived(rest, in: place.lastPathComponent)) }
                            let broken = names.filter { !notTrashed.contains($0) && damaged.contains($0) }
                            if !broken.isEmpty { parts.append(Strings.keptDamaged(broken, in: place.lastPathComponent)) }
                            if !notTrashed.isEmpty {
                                parts.append(Strings.notTrashedReceived(notTrashed, in: place.lastPathComponent))
                            }
                        case let .hidden(names, trashed, _):
                            if !trashed.isEmpty { parts.append(Strings.receivedInTrash(trashed)) }
                            parts.append(Strings.receivedHidden(names, in: folder.target.lastPathComponent))
                        case .moved:
                            if !waiting.isEmpty { parts.append(Strings.receivedMoved(waiting)) }
                        case let .unreadable(trashed):
                            parts += Strings.receivedUnreadable(waiting, trashed: trashed, in: folder.target.lastPathComponent)
                        }
                        // The message of the end stays; this is added to it.
                        if !parts.isEmpty { self.showEnd(status: ([end].compactMap { $0 } + parts).joined(separator: " ")) }
                    }
                }
            }
        }
        guard !used.isEmpty,
            transfer(used, kind: .receive, into: folder.target, note: note, ended: { outcome, given in
                let status = JobEnd(.transfer(.receive), requested: used, outcome: outcome).status
                finish(given, outcome, [status, note].compactMap { $0 }.joined(separator: " ").nilIfEmpty)
            })
        else {
            // The hand-off was refused: what arrived is kept like any other that did not get placed.
            if let note { showEnd(status: note) }
            finish(OperationDialogs.GivenUp(), nil, note)
            return
        }
    }

    /// A message of its own, on this window or, once it is closed, on another one. It names what did not arrive or
    /// where something lies, so it waits to be seen.
    func showEnd(status: String) {
        if isClosed { showElsewhere?(status, true) } else { list.statusBar.showMessage(status, staysUntilSeen: true) }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
