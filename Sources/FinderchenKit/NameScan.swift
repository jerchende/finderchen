import Foundation

/// One delivery of a name scan: what was found and read since the last one.
public struct ScanBatch: Sendable {
    public var hits: [FileItem]
    /// The `location` of every folder read since the last delivery; "" is the start folder.
    public var readFolders: [String]
    /// Folders that could not be read since the last delivery (they are skipped).
    public var unreadable: Int
    /// The last delivery of a scan that ran to its end, hit the limit or failed.
    public var isFinished: Bool
    /// The scan stopped because more than `limit` items matched.
    public var isCapped: Bool
    /// Only when the start folder itself could not be read.
    public var failure: ReadError?
}

/// A breadth first scan for names below a start folder. It follows no link and enters no package and no mount point;
/// it reads names and attributes only, never contents. `run()` blocks, `cancel()` may come from any thread and is
/// checked before every folder and every delivery: after it, nothing more is delivered.
public final class NameScan: @unchecked Sendable {
    public static let hitLimit = 100_000
    /// The shortest time between two deliveries (the first one comes with the first hit).
    static let spacing: TimeInterval = 0.1

    private let root: URL
    private let query: NameQuery
    private let showHidden: Bool
    private let below: [String]
    private let limit: Int
    private let reader: FolderModel.Reader
    private let now: @Sendable () -> TimeInterval
    private let deliver: @Sendable (ScanBatch) -> Void
    private let lock = NSLock()
    private var cancelled = false

    /// `below` limits the scan to these folders (`location`s) and what is under them; the start folder is never a hit.
    public init(
        root: URL, query: NameQuery, showHidden: Bool, below: [String] = [""], limit: Int = NameScan.hitLimit,
        reader: @escaping FolderModel.Reader = { try DirectoryReader.read($0) },
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        deliver: @escaping @Sendable (ScanBatch) -> Void
    ) {
        self.root = root
        self.query = query
        self.showHidden = showHidden
        self.below = below
        self.limit = limit
        self.reader = reader
        self.now = now
        self.deliver = deliver
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func run() {
        var pending = ScanBatch(hits: [], readFolders: [], unreadable: 0, isFinished: false, isCapped: false, failure: nil)
        var delivered = false
        var lastDelivery: TimeInterval = 0
        var total = 0

        func send(_ final: Bool) {
            if isCancelled { return }
            pending.isFinished = final
            deliver(pending)
            delivered = true
            lastDelivery = now()
            pending = ScanBatch(hits: [], readFolders: [], unreadable: 0, isFinished: false, isCapped: false, failure: nil)
        }

        var queue: [String] = []
        var seen = Set<String>()
        for location in below where seen.insert(location).inserted { queue.append(location) }
        var next = 0
        while next < queue.count {
            if isCancelled { return }
            let location = queue[next]
            next += 1
            let folder = location.isEmpty ? root : root.appendingPathComponent(location, isDirectory: true)
            let items: [FileItem]
            do {
                items = try reader(folder)
            } catch {
                if isCancelled { return }
                if location.isEmpty && next == 1 {
                    pending.failure = error as? ReadError ?? .other(EIO)
                    send(true)
                    return
                }
                pending.unreadable += 1
                continue
            }
            if isCancelled { return }
            pending.readFolders.append(location)
            for var item in items {
                let isVisible = showHidden || !item.isHidden
                if isVisible, query.matches(item) {
                    if total == limit {
                        pending.isCapped = true
                        send(true)
                        return
                    }
                    total += 1
                    item.location = location
                    pending.hits.append(item)
                }
                if isVisible, item.kind == .folder, !item.isSymlink, !item.isMountPoint {
                    let child = location.isEmpty ? item.name : location + "/" + item.name
                    if seen.insert(child).inserted { queue.append(child) }
                }
            }
            if !pending.hits.isEmpty, !delivered || now() - lastDelivery >= Self.spacing {
                send(false)
            }
        }
        send(true)
    }
}
