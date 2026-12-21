import Foundation

/// One delivery of a name scan: what was found and read since the last one.
public struct ScanBatch: Sendable {
    public var hits: [FileItem]
    /// The `location` of every folder read since the last delivery; "" is the start folder.
    public var readFolders: [String]
    /// The subfolders the scan enters from each folder in `readFolders` that has any: their `location`s, with the
    /// number (`FileItem.fileID`) each had in that listing. A subfolder is read after the listing that names it here.
    public var folderIDs: [String: [String: UInt64]] = [:]
    /// The `location`s of the folders that could not be read since the last delivery (they are skipped).
    public var unreadable: [String]
    /// The last delivery of a scan that ran to its end, hit the limit or failed.
    public var isFinished: Bool
    /// The scan stopped because more than `limit` items matched.
    public var isCapped: Bool
    /// Set only when the start folder itself (location "") is read and fails; with `below` not containing "" a
    /// missing folder counts in `unreadable` instead.
    public var failure: ReadError?
}

/// A breadth first scan for names below a start folder. It follows no link and enters no package and no mount point;
/// it reads names and attributes only, never contents. A folder below the start folder that is no longer a folder on
/// the start folder's device when it is read (it, or a folder on its way, replaced by a link or a mount since it was
/// listed) is skipped (`DirectoryReader.isSearchable`): before its read its own part is checked, after its read every
/// part of its path, so nothing read through a link is kept. Limit: a link that appears in the moment between the check
/// before the read and the read itself is followed by that read; its result is dropped. `run()` blocks, `cancel()` may
/// come from any thread and is checked before every folder and every delivery. A delivery that has passed that check may
/// still arrive just after `cancel()` returned (`deliver` is not called under a lock): the owner must drop batches of a
/// scan it has let go.
/// `cancel()` cannot interrupt a read that hangs; `run()` returns only when that read does, so never wait for `run()`
/// after cancelling.
public final class NameScan: @unchecked Sendable {
    public static let hitLimit = 100_000
    /// The shortest time between two deliveries; only the one with the first hit and the last one may come sooner.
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
        var pending = ScanBatch(hits: [], readFolders: [], unreadable: [], isFinished: false, isCapped: false, failure: nil)
        var hitDelivered = false
        var lastDelivery = now()
        var total = 0

        func send(_ final: Bool) {
            if isCancelled { return }
            pending.isFinished = final
            if !pending.hits.isEmpty { hitDelivered = true }
            deliver(pending)
            lastDelivery = now()
            pending = ScanBatch(hits: [], readFolders: [], unreadable: [], isFinished: false, isCapped: false, failure: nil)
        }

        /// The first hit goes out at once; anything else new (hits, folders read, unreadable folders) goes out when
        /// `spacing` has passed since the last delivery, or since the start.
        func flush() {
            let isNew = !pending.hits.isEmpty || !pending.readFolders.isEmpty || !pending.unreadable.isEmpty
            if (!hitDelivered && !pending.hits.isEmpty) || (isNew && now() - lastDelivery >= Self.spacing) {
                send(false)
            }
        }

        let device = DirectoryReader.device(of: root)
        /// `fully` checks every part of the path; otherwise only the last one, a cheap first look before the read. A
        /// folder on the way may have been replaced by a link long after it was read (breadth first, its children
        /// come much later), and `lstat` follows a link in the middle of a path.
        func isSearchable(_ location: String, fully: Bool) -> Bool {
            if location.isEmpty { return true }
            guard let device else { return false }
            let depth = SearchResults.parts(location).count
            return DirectoryReader.isSearchable(
                location, below: root, device: device, checkingFrom: fully ? 0 : depth - 1)
        }

        var queue: [String] = []
        var seen = Set<String>()
        for location in below where seen.insert(location).inserted { queue.append(location) }
        var next = 0
        while next < queue.count {
            if isCancelled { return }
            let location = queue[next]
            next += 1
            // Must stay equal to `FileItem.url(in:)` for a folder row: the one way to build such an address.
            let folder = location.isEmpty ? root : root.appendingPathComponent(location, isDirectory: true)
            if !isSearchable(location, fully: false) { continue }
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
                pending.unreadable.append(location)
                flush()
                continue
            }
            if isCancelled { return }
            if !isSearchable(location, fully: true) { continue }
            pending.readFolders.append(location)
            var folderIDs: [String: UInt64] = [:]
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
                    if seen.insert(child).inserted {
                        queue.append(child)
                        folderIDs[child] = item.fileID
                    }
                }
            }
            if !folderIDs.isEmpty { pending.folderIDs[location] = folderIDs }
            flush()
        }
        send(true)
    }
}
