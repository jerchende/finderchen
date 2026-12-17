import AppKit
import FinderchenKit

/// A file promised by another app (Mail attachments, Photos): `NSFilePromiseReceiver` in the app, a fake in tests,
/// because AppKit only receives inside a real drop.
protocol PromisedFile: AnyObject {
    /// How many files the promise delivers: `reader` is called that many times.
    var fileCount: Int { get }
    /// Asks the other app to write into `folder`; `reader` runs on `queue` once per file, with an error when that
    /// file failed. Only inside the drop.
    func receive(into folder: URL, queue: OperationQueue, reader: @escaping @Sendable (URL, Error?) -> Void)
}

extension NSFilePromiseReceiver: PromisedFile {
    var fileCount: Int { max(fileTypes.count, 1) }

    func receive(into folder: URL, queue: OperationQueue, reader: @escaping @Sendable (URL, Error?) -> Void) {
        receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { url, error in
            reader(url, error)
        }
    }
}

/// How many receptions of promised files are open, by target folder; quitting and ejecting ask here (Task 12).
@MainActor
final class OpenReceptions {
    private(set) var open: [String: Int] = [:]

    func began(_ target: URL) { open[target.standardizedFileURL.path, default: 0] += 1 }

    func ended(_ target: URL) {
        let key = target.standardizedFileURL.path
        open[key, default: 1] -= 1
        if open[key] == 0 { open[key] = nil }
    }

    var count: Int { open.values.reduce(0, +) }

    /// Receptions into folders on the volume that `volume` is the root of.
    func count(on volume: URL) -> Int {
        open.filter { volume.contains(URL(fileURLWithPath: $0.key, isDirectory: true)) }.values.reduce(0, +)
    }
}

/// What one drop of promises has received so far; touched on the main thread only.
private final class Reception: @unchecked Sendable {
    let folder: ReceivingFolder
    var waiting: Int
    var delivered: [URL] = []
    /// The names the other app gave for files that failed, as reported.
    var failed: [String] = []

    init(folder: ReceivingFolder, waiting: Int) {
        self.folder = folder
        self.waiting = waiting
    }
}

extension BrowserWindowController {
    // MARK: - Promised files

    /// Receives `promises` into a folder of ours directly in `target`, then hands what arrived to a `.receive`
    /// transfer, so that names that are taken are asked about, and ⌘Z puts them into the Trash. The `mkdir` of our
    /// folder is the one file access on the main thread (ruling R30); when it fails, the drop is refused and the
    /// sheet names the reason. After that the main thread waits for nothing, and our folder goes in the end
    /// whatever happens. Returns whether the drop was taken.
    func receive(_ promises: [PromisedFile], into target: URL) -> Bool {
        guard !promises.isEmpty else { return false }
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
        let expected = promises.reduce(0) { $0 + $1.fileCount }
        let reception = Reception(folder: folder, waiting: expected)
        services.receptions.began(target)
        receivingFiles += expected
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        for promise in promises {
            promise.receive(into: folder.url, queue: queue) { [self] url, error in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        // The window is held until the reception ends, also when it closes meanwhile.
                        self.arrived(url, failed: error != nil, in: reception, work: work)
                    }
                }
            }
        }
        return true
    }

    private func arrived(_ url: URL, failed: Bool, in reception: Reception, work: DispatchQueue) {
        guard reception.waiting > 0 else { return }
        reception.waiting -= 1
        receivingFiles -= 1
        if failed { reception.failed.append(url.lastPathComponent) } else { reception.delivered.append(url) }
        guard reception.waiting == 0 else { return }
        let folder = reception.folder
        let reported = reception.delivered
        work.async {
            let used = folder.delivered(reported)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.received(used, of: reception, work: work) }
            }
        }
    }

    /// Everything has arrived or failed: what lies in our folder goes into the target; the rest is named.
    private func received(_ used: [URL], of reception: Reception, work: DispatchQueue) {
        let folder = reception.folder
        let usedNames = Set(used.map(\.lastPathComponent))
        // Files arrive in any order; the message names them in the order of the list.
        let lost = (reception.failed + reception.delivered.map(\.lastPathComponent).filter { !usedNames.contains($0) })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let note = lost.isEmpty ? nil : Strings.notDelivered(lost)
        let receptions = services.receptions
        let finish = {
            work.async {
                folder.remove()
                DispatchQueue.main.async { MainActor.assumeIsolated { receptions.ended(folder.target) } }
            }
        }
        guard !used.isEmpty, transfer(used, kind: .receive, into: folder.target, note: note, ended: finish) else {
            if let note { showEnd(status: note) }
            finish()
            return
        }
    }

    /// Promised files still on their way into this window's folders; the status bar says so.
    var receivingFiles: Int {
        get { receivingCount }
        set {
            receivingCount = max(newValue, 0)
            list.statusBar.activityText = receivingCount > 0 ? Strings.receiving(receivingCount) : nil
        }
    }

    /// A message of its own, on this window or, once it is closed, on another one.
    func showEnd(status: String) {
        if isClosed { showElsewhere?(status) } else { list.statusBar.showMessage(status) }
    }
}
