import Foundation

/// Where a search stands, for the status bar.
public struct SearchState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// The text was typed; its scan has not delivered yet.
        case starting
        case searching
        case finished
        /// Stopped at `NameScan.hitLimit` hits.
        case capped
        /// The start folder could not be read.
        case failed(ReadError)
    }

    public var text: String
    public var phase: Phase
    /// The hits shown, always `rows.count`.
    public var hits: Int
    public var foldersRead: Int
    public var unreadable: Int
    /// The hits shown are those of `text`. `false` from the typing of a new text until its scan first delivers: the
    /// rows are those of the text before, and `hits` counts them.
    public var showsHitsOfText = true
    /// The most hits a search shows; what `.capped` stopped at, also when some of them have gone since.
    public var limit = NameScan.hitLimit
}

/// The main thread's part of a search. Everything here is owned by the main thread.
struct SearchMode {
    /// The text typed last.
    var text: String
    var phase: SearchState.Phase = .starting
    var foldersRead = 0
    var unreadable = 0
    /// The session of `text`; `nil` while its start waits for the typing to pause.
    var session: SearchSession?
    /// The hits `rows` show, the order they are in, and the session and version they came from.
    var results = SearchResults()
    var resultsOrder: SortOrder
    var shown: (session: Int, version: Int)?
    /// The text of the hits `rows` show; `nil` before the first hits of the search.
    var shownText: String?
    /// The folder's selection and order when the search began; both come back when it ends.
    let folderSelection: Set<String>
    let folderSort: SortOrder
    /// The window's requests to read folders again (`searchFoldersChanged`, `select(whenShown:)`) that the hits
    /// `rows` show do not read yet. Each is taken out on its own when they do.
    var unread: Set<Int> = []
}

/// Counts for tests, shared with the work of the sessions.
final class SearchCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var scanCount = 0
    private var watcherCount = 0

    var scans: Int { lock.lock(); defer { lock.unlock() }; return scanCount }
    var watchers: Int { lock.lock(); defer { lock.unlock() }; return watcherCount }

    func addScans(_ delta: Int) { lock.lock(); scanCount += delta; lock.unlock() }
    func addWatchers(_ delta: Int) { lock.lock(); watcherCount += delta; lock.unlock() }
}

/// A tree watcher as the session holds it: counted from its creation until its `stop()` has been called.
private final class CountedWatcher: FolderWatching, @unchecked Sendable {
    private let inner: FolderWatching
    private let counters: SearchCounters
    private let lock = NSLock()
    private var stopped = false

    init(_ inner: FolderWatching, counters: SearchCounters) {
        self.inner = inner
        self.counters = counters
        counters.addWatchers(1)
    }

    func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        lock.unlock()
        guard first else { return }
        inner.stop()
        counters.addWatchers(-1)
    }
}

/// What a session hands to the main thread: its whole state, so that a dropped update loses nothing.
struct SearchUpdate: Sendable {
    var results: SearchResults
    var order: SortOrder
    var phase: SearchState.Phase
    var foldersRead: Int
    var unreadable: Int
    var scanEnded: Bool
    /// Which of the window's requests `results` read.
    var reads: RequestReads
}

/// Which of the window's numbered requests to read folders again the results of an update read. Each request is
/// judged on its own: one that waits holds back no other.
struct RequestReads: Sendable, Equatable {
    /// Requests up to this number were made before the session: its scan reads every folder, so they are read once
    /// it has ended.
    var before: Int
    var scanEnded: Bool
    /// The highest number the session has taken; a later request is not read.
    var taken: Int
    /// Taken requests for a folder the scan has not read yet.
    var waiting: Set<Int>

    func read(_ request: Int) -> Bool {
        request <= before ? scanEnded : request <= taken && !waiting.contains(request)
    }
}

/// One scan of one text below one folder, with the tree watcher that keeps its hits current. Scan, sorting, merging
/// and every reconcile run on its own serial queue, so a read that hangs holds only this session; the main thread only
/// swaps what it is handed. `stop()` may come from any thread and returns at once; whatever the session still sends
/// after it, the main thread drops by the session's `id`.
///
/// Changes (the watcher's folders and the window's own) wait in a list. While the scan runs they are applied between
/// its batches, so a change in a folder already read shows with the scan's next batch (at most 0.1 s apart while
/// folders are read) after the watcher's 0.2 s; new subfolders they reveal are searched when the scan has ended. While
/// a read of the scan hangs, nothing of this session moves; Esc, a new text or a search again start a new session.
///
/// The session knows folders by their path. When a parent is read again and lists another file number under the name of
/// a folder already read, that is another folder: it and all below it is searched like a new one. The old hits leave at
/// once while the scan runs; after it they stay until their folder is read again, so that a hit that is there again
/// keeps its place and its selection, but no longer than `carryTime`. Numbers are compared only when a parent is read
/// again, and that is only for a report (`reconcileNow`): on a volume that numbers its folders anew at every listing
/// each report costs one read of what is below, and nothing is read without one.
///
/// The window's own requests to read folders again carry growing numbers; every update says which of them are read
/// (`RequestReads`), each on its own. A request is read when its folders are read again, or, for a folder the scan
/// has not read yet, when the scan reads it or ends. Requests made before the session are read when its scan ends.
final class SearchSession: @unchecked Sendable {
    enum Event: Sendable {
        case update(SearchUpdate)
        /// `.rescan` or `.rootChanged`: for the main thread to decide.
        case tree(TreeChange)
    }

    /// How long hits of a replaced folder stay while it is read again. With the watcher's 0.2 s and the 0.1 s between
    /// two batches they are gone within half a second.
    static let carryTime: TimeInterval = 0.2

    let id: Int
    let text: String
    private let root: URL
    private let query: NameQuery
    private let showHidden: Bool
    private let limit: Int
    private let reader: FolderModel.Reader
    private let now: @Sendable () -> TimeInterval
    private let makeWatcher: FolderModel.TreeWatcherFactory
    private let counters: SearchCounters
    private let send: @Sendable (Event) -> Void
    private let queue: DispatchQueue

    private let lock = NSLock()
    private var stopped = false
    private var scan: NameScan?
    private var watcher: FolderWatching?
    private var wantedOrder: SortOrder
    /// Reported folders not yet read again, with the number of their request (0 for the tree watcher's).
    private var changes: [(location: String, request: Int)] = []

    // Only touched on `queue`.
    private var results: SearchResults
    /// The order `results` are in.
    private var order: SortOrder
    /// `st_dev` of the start folder, known once the session runs.
    private var device: Int32?
    /// Every folder the search has read, and the subfolders each of them listed last, with their numbers. A folder is
    /// in `read` only while the one above it is and lists it, and was read after that listing.
    private var read = Set<String>()
    private var children: [String: [String: UInt64]] = [:]
    /// New subfolders found by changes during the scan, searched after it.
    private var fresh: [String] = []
    private var phase: SearchState.Phase = .searching
    /// The limit was reached; the phase says so once the scan has ended.
    private var capped = false
    private var foldersRead = 0
    /// The folders that could not be read.
    private var unreadable = Set<String>()
    /// Since when hits of a replaced folder are shown that its new read has not confirmed; `nil` without any.
    private var carriedSince: TimeInterval?
    private var scanEnded = false
    /// The number of the last request made before this session.
    private let requestsBefore: Int
    /// The highest request number taken from `changes`.
    private var lastRequest: Int
    /// Requests whose folder the scan has not read yet: read when it does, or when it ends.
    private var waiting: [(location: String, request: Int)] = []

    /// `results` are in `order`; the session sorts them into `wanted` first. `requests` is the number of the last
    /// request made before it.
    init(
        id: Int, text: String, root: URL, showHidden: Bool, limit: Int, results: SearchResults, order: SortOrder,
        wanted: SortOrder, requests: Int, reader: @escaping FolderModel.Reader,
        now: @escaping @Sendable () -> TimeInterval, makeWatcher: @escaping FolderModel.TreeWatcherFactory,
        counters: SearchCounters, send: @escaping @Sendable (Event) -> Void
    ) {
        requestsBefore = requests
        lastRequest = requests
        self.id = id
        self.text = text
        self.root = root
        query = NameQuery(text)
        self.showHidden = showHidden
        self.limit = limit
        self.results = results
        self.order = order
        wantedOrder = wanted
        self.reader = reader
        self.now = now
        self.makeWatcher = makeWatcher
        self.counters = counters
        self.send = send
        queue = DispatchQueue(label: "net.erchen.finderchen.search-\(id)", qos: .userInitiated)
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// Watch first, scan second: a change between the two is not lost. The hits the session started with (a search
    /// again) stay until the scan has read their folder, and go at its end when it did not.
    func start() {
        counters.addScans(1)
        queue.async { [self] in
            defer { counters.addScans(-1) }
            guard !isStopped else { return }
            let created = CountedWatcher(
                makeWatcher(root) { [weak self] change in self?.treeChanged(change) }, counters: counters)
            lock.lock()
            if stopped {
                lock.unlock()
                created.stop()
                return
            }
            watcher = created
            lock.unlock()
            device = DirectoryReader.device(of: root)
            takeWantedOrder()
            let ran = run(NameScan(
                root: root, query: query, showHidden: showHidden, limit: limit, reader: reader, now: now,
                deliver: { [weak self] batch in self?.absorb(batch, ofTheScan: true) }))
            guard ran, !isStopped else { return }
            // The scan was cancelled at the limit by the session itself: it sent no last batch.
            let endedHere = !scanEnded
            if endedHere { endScan(failure: nil) }
            if applyChanges(searchingNew: true) || endedHere { publish() }
        }
    }

    /// Safe to call more than once; never waits, also not for a read that hangs.
    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let scan = scan
        let watcher = watcher
        self.scan = nil
        self.watcher = nil
        lock.unlock()
        scan?.cancel()
        watcher?.stop()
    }

    func resort(to order: SortOrder) {
        lock.lock()
        wantedOrder = order
        lock.unlock()
        queue.async { [self] in
            guard !isStopped else { return }
            takeWantedOrder()
            publish()
        }
    }

    /// Reads these folders again (`location`s): between the scan's batches, or at once when it has ended. `request` is
    /// the window's number for it (0: not numbered), told in `SearchUpdate.reads`.
    func reconcile(_ locations: [String], request: Int = 0) {
        lock.lock()
        changes += locations.map { ($0, request) }
        lock.unlock()
        counters.addScans(1)
        queue.async { [self] in
            defer { counters.addScans(-1) }
            guard !isStopped else { return }
            if applyChanges(searchingNew: true), !isStopped { publish() }
        }
    }

    // MARK: - On the queue

    /// Runs `scan` on this thread, cancellable by `stop()`; false when the session stopped first.
    private func run(_ scan: NameScan) -> Bool {
        lock.lock()
        if stopped {
            lock.unlock()
            return false
        }
        self.scan = scan
        lock.unlock()
        scan.run()
        lock.lock()
        self.scan = nil
        lock.unlock()
        return true
    }

    private func treeChanged(_ change: TreeChange) {
        guard !isStopped else { return }
        if case let .folders(locations) = change {
            reconcile(locations)
        } else {
            send(.tree(change))
        }
    }

    private func takeWantedOrder() {
        lock.lock()
        let wanted = wantedOrder
        lock.unlock()
        if wanted != order {
            order = wanted
            results.resort(by: wanted)
        }
    }

    /// A batch of the search's scan or of a scan of new folders. Every folder it read holds exactly its hits now, as
    /// many as the limit lets in. A folder read on its way through one that was replaced or left meanwhile does not
    /// count: what is there now is read with that one, or gone.
    private func absorb(_ batch: ScanBatch, ofTheScan: Bool) {
        guard !isStopped else { return }
        takeWantedOrder()
        if let carriedSince, now() - carriedSince >= Self.carryTime { dropCarried() }
        var located = Set<String>()
        for location in batch.readFolders where noteRead(location, listing: batch.folderIDs[location]) {
            located.insert(location)
        }
        for location in batch.unreadable where isListed(location) { unreadable.insert(location) }
        waiting.removeAll { located.contains($0.location) }
        var hits = batch.hits
        if located.count < batch.readFolders.count { hits.removeAll { !located.contains($0.location) } }
        // Hits carried from before that the scan has not confirmed go first when the limit is near.
        if results.count + hits.count > limit { results.keepOnly(in: read) }
        let room = limit - (results.count - results.count(in: located))
        if hits.count > room {
            hits = Array(hits.prefix(max(0, room)))
            capped = true
        }
        results.replace(in: located, with: hits, by: order)
        foldersRead += located.count
        if batch.isCapped { capped = true }
        guard ofTheScan else {
            // A scan of new folders: changes do not wait for its end either; new folders they reveal wait for the next
            // round of `applyChanges`.
            _ = applyChanges(searchingNew: false)
            publish()
            return
        }
        if batch.isFinished {
            endScan(failure: batch.failure)
        } else if capped {
            // Further hits could not be shown: the scan ends here (`start` finishes it).
            lock.lock()
            let scan = scan
            lock.unlock()
            scan?.cancel()
        }
        _ = applyChanges(searchingNew: false)
        publish()
    }

    private func endScan(failure: ReadError?) {
        if let failure {
            phase = .failed(failure)
            read = []
            children = [:]
            unreadable = []
        } else {
            phase = capped ? .capped : .finished
        }
        // What the search started with and did not find again is gone.
        results.keepOnly(in: read)
        scanEnded = true
        // A folder the scan did not read holds no hit.
        waiting = []
    }

    /// Reads the waiting changes; with `searchingNew`, also searches the new subfolders found so far. True when there
    /// was something to do. Changes in folders the search has not read (hidden ones, packages, what lies below a link)
    /// are nothing to do, however many come: the hits stay as they are, and a folder still to be read is read as it is
    /// then. What was read before a change is in `read` by now: this runs after the batch that delivers it.
    private func applyChanges(searchingNew: Bool) -> Bool {
        lock.lock()
        let reported = changes
        changes = []
        lock.unlock()
        let matters = reported.contains { $0.request > 0 || read.contains($0.location) }
        if matters { reconcileNow(reported) }
        guard searchingNew else { return matters }
        var did = matters
        // Changes during a scan of new folders may reveal more new folders: one round after the other.
        while !fresh.isEmpty, !isStopped {
            var seen = Set<String>()
            // One whose parent was replaced or left meanwhile is found by the read of that one.
            let below = fresh.filter { isListed($0) && !read.contains($0) && seen.insert($0).inserted }
            fresh = []
            if below.isEmpty { break }
            did = true
            let confirmed = carriedSince == nil ? results.count : results.count(in: read)
            _ = run(NameScan(
                root: root, query: query, showHidden: showHidden, below: below, limit: max(0, limit - confirmed),
                reader: reader, now: now, deliver: { [weak self] batch in self?.absorb(batch, ofTheScan: false) }))
            if scanEnded, capped { phase = .capped }
        }
        // What the new read of a replaced folder did not find again is gone.
        if carriedSince != nil { dropCarried() }
        return did
    }

    /// Parents first, so that a folder its parent no longer holds is not read.
    private func reconcileNow(_ requested: [(location: String, request: Int)]) {
        for change in requested where change.request > 0 {
            lastRequest = max(lastRequest, change.request)
            // Not read yet: the scan reads it later or never (it ends then).
            if !scanEnded, !read.contains(change.location) { waiting.append(change) }
        }
        guard let device else { return }
        takeWantedOrder()
        let reported = requested.map(\.location)
        var seenReported = Set<String>()
        let ordered = reported.filter { seenReported.insert($0).inserted }
            .map { (location: $0, depth: SearchResults.parts($0).count) }
            .sorted { $0.depth < $1.depth }
        var replaced = Set<String>()
        var hits: [FileItem] = []
        var gone: [String] = []
        func leave(_ location: String) {
            if read.contains(location) { gone.append(location) }
            forgetRead(below: location)
        }
        for (reportedLocation, _) in ordered {
            // The stored form: a reported location may be the same in another Unicode form.
            guard let index = read.firstIndex(of: reportedLocation) else { continue }
            let location = read[index]
            let folder = location.isEmpty ? root : root.appendingPathComponent(location, isDirectory: true)
            // Every part again: a folder on the way may have become a link or a mount since it was read.
            let isSearchable = {
                location.isEmpty
                    || DirectoryReader.isSearchable(location, below: self.root, device: device, checkingFrom: 0)
            }
            guard isSearchable() else {
                leave(location)
                continue
            }
            let items: [FileItem]
            do {
                items = try reader(folder)
            } catch {
                if isStopped { return }
                // The start folder's fate is decided by its own load and the watcher's `.rootChanged`.
                if !location.isEmpty { leave(location) }
                continue
            }
            if isStopped { return }
            guard isSearchable() else {
                leave(location)
                continue
            }
            replaced.insert(location)
            let before = children[location] ?? [:]
            var listed: [String: UInt64] = [:]
            for var item in items where showHidden || !item.isHidden {
                if query.matches(item) {
                    item.location = location
                    hits.append(item)
                }
                if item.kind == .folder, !item.isSymlink, !item.isMountPoint {
                    let child = location.isEmpty ? item.name : location + "/" + item.name
                    listed[child] = item.fileID
                    if read.contains(child), let number = before[child], Self.isAnother(item.fileID, than: number) {
                        if scanEnded {
                            forgetRead(below: child)
                            if carriedSince == nil { carriedSince = now() }
                        } else {
                            // Read again only when the scan has ended: too long to show what is no longer there.
                            leave(child)
                        }
                    }
                    if !read.contains(child) { fresh.append(child) }
                }
            }
            for child in before.keys where listed[child] == nil { leave(child) }
            children[location] = listed
        }
        for location in gone { results.remove(inside: location) }
        // As in `absorb`.
        if results.count + hits.count > limit { results.keepOnly(in: read) }
        let room = limit - (results.count - results.count(in: replaced))
        if hits.count > room {
            hits = Array(hits.prefix(max(0, room)))
            capped = true
            if scanEnded { phase = .capped }
        }
        results.replace(in: replaced, with: hits, by: order)
    }

    /// Whether `number` tells another folder than `known`; 0 is no number and tells nothing.
    private static func isAnother(_ number: UInt64, than known: UInt64) -> Bool {
        number != 0 && known != 0 && number != known
    }

    /// `location` was read and listed these subfolders. False when it does not count: the folder above it does not list
    /// it (any more), or is itself not read (any more).
    private func noteRead(_ location: String, listing subfolders: [String: UInt64]?) -> Bool {
        guard location.isEmpty || isListed(location) else { return false }
        read.insert(location)
        children[location] = subfolders
        unreadable.remove(location)
        return true
    }

    private func isListed(_ location: String) -> Bool {
        children[Self.parent(of: location)]?[location] != nil
    }

    /// `location` and all below it count as not read; the folder above it goes on listing it.
    private func forgetRead(below location: String) {
        var pending = [location]
        while let next = pending.popLast() {
            read.remove(next)
            unreadable.remove(next)
            if let below = children.removeValue(forKey: next) { pending += below.keys }
        }
    }

    /// Hits of replaced folders that were not read again go.
    private func dropCarried() {
        carriedSince = nil
        results.keepOnly(in: read)
    }

    private static func parent(of location: String) -> String {
        SearchResults.parts(location).dropLast().joined(separator: "/")
    }

    private func publish() {
        let reads = RequestReads(
            before: requestsBefore, scanEnded: scanEnded, taken: lastRequest, waiting: Set(waiting.map(\.request)))
        send(.update(SearchUpdate(
            results: results, order: order, phase: phase, foldersRead: foldersRead, unreadable: unreadable.count,
            scanEnded: scanEnded, reads: reads)))
    }
}

extension FolderModel {
    /// The pause after the last typed letter before a search starts.
    public static let searchDelay: TimeInterval = 0.1

    /// `nil` when no search is shown.
    public var searchState: SearchState? {
        guard let search else { return nil }
        return SearchState(
            text: search.text, phase: search.phase, hits: rows.count, foldersRead: search.foldersRead,
            unreadable: search.unreadable, showsHitsOfText: search.shownText == search.text,
            limit: searchLimit)
    }

    /// Shows the hits of `text` below `folder` instead of the folder: `rows` are the hits, `selection` holds their
    /// keys, the filter is cleared. The scan starts `searchDelay` after the last call; until the new text's scan
    /// delivers hits or ends, the hits of the previous text stay. An empty text ends the search.
    public func search(for text: String) {
        if text.isEmpty {
            endSearch()
            return
        }
        if var mode = search {
            guard text != mode.text else { return }
            let before = searchState
            mode.session?.stop()
            mode.session = nil
            mode.text = text
            // A new text is the user's choice: a wish to select something goes.
            pendingSelection = nil
            mode.phase = .starting
            mode.foldersRead = 0
            mode.unreadable = 0
            search = mode
            if searchState != before { onChange?(.state) }
        } else {
            isSwitchingSearch = true
            filter = ""
            isSwitchingSearch = false
            search = SearchMode(text: text, resultsOrder: sort, folderSelection: storedSelection, folderSort: sort)
            pendingSelection = nil
            shownReads += 1
            rows = []
            totalCount = 0
            storedSelection = []
            onChange?(.replaced)
        }
        searchStartToken += 1
        let token = searchStartToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.searchDelay) { [weak self] in
            MainActor.assumeIsolated {
                self?.searchStartTurnsForTests += 1
                guard let self, token == self.searchStartToken, let mode = self.search, mode.session == nil else { return }
                self.startSearchSession(carrying: mode.shownText == mode.text)
            }
        }
    }

    /// Shows the folder again, with its selection and order from before the search. While searching, its own
    /// operations did not reload the folder's rows (the window hands those changes to the search), so the folder is
    /// read again at once, unless the caller opens a folder next (`readingFolder: false`): the rows shown first are
    /// the old ones, and the read replaces them as soon as it is in.
    public func endSearch(readingFolder: Bool = true) {
        guard search != nil else { return }
        leaveSearch()
        onChange?(.replaced)
        if readingFolder { reload() }
    }

    /// Ends the search without telling `onChange` and without reading: for a window that closes.
    public func abandonSearch() {
        leaveSearch()
    }

    /// The window changed these folders itself: their hits are read again at once, without waiting for the watcher.
    /// Folders outside the start folder are ignored, by whole path components ("/a/bc" is not below "/a/b"). Returns
    /// the number of the request, for `showsRead(of:)`; `nil` when nothing is read.
    @discardableResult
    public func searchFoldersChanged(_ folders: [URL]) -> Int? {
        guard search != nil else { return nil }
        let start = folder.standardizedFileURL
        let locations = folders.compactMap { url in
            let url = url.standardizedFileURL
            return url.isSamePlace(as: start) ? "" : FileItem.key(of: url, below: start)
        }
        guard !locations.isEmpty else { return nil }
        return request(reading: locations)
    }

    /// Whether the hits shown come from a read of the folders of `request` (a number of `searchFoldersChanged`); true
    /// when no search is shown.
    public func showsRead(of request: Int) -> Bool {
        search.map { !$0.unread.contains(request) } ?? true
    }

    /// For tests: scans and reconciles queued or running, also those of ended searches until their read returns.
    var liveScansForTests: Int { searchCounters.scans }

    /// For tests: tree watchers created and not yet told to stop.
    var liveWatchersForTests: Int { searchCounters.watchers }

    // MARK: - Internal

    /// Numbers a request to read `locations` again and hands it to the session. Without one (the typing has not
    /// paused yet), the session that starts reads every folder after it.
    func request(reading locations: [String]) -> Int {
        lastSearchRequest += 1
        let number = lastSearchRequest
        search?.unread.insert(number)
        search?.session?.reconcile(locations, request: number)
        return number
    }

    /// Ends the search without a report: the folder's rows, selection and order come back.
    func leaveSearch() {
        guard let mode = search else { return }
        searchStartToken += 1
        mode.session?.stop()
        search = nil
        isSwitchingSearch = true
        sort = mode.folderSort
        isSwitchingSearch = false
        storedSelection = mode.folderSelection
        // A wish made while searching names hits, not the folder's items.
        pendingSelection = nil
        shownReads += 1
        refilter()
    }

    /// Searches the same text again (hidden setting, reload, lost events). The hits stay and are corrected folder by
    /// folder; the selection stays as long as its hits do.
    func searchAgain() {
        guard let mode = search, let session = mode.session else { return }
        session.stop()
        startSearchSession(carrying: mode.shownText == mode.text)
    }

    func searchSortChanged() {
        search?.session?.resort(to: sort)
    }

    private func startSearchSession(carrying: Bool) {
        guard var mode = search else { return }
        let before = searchState
        searchSessions += 1
        let id = searchSessions
        let send: @Sendable (SearchSession.Event) -> Void = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.searchEvent(event, session: id) }
            }
        }
        // Carried hits are in the order they were shown in; the session sorts them into the current one first.
        let session = SearchSession(
            id: id, text: mode.text, root: folder, showHidden: showHidden, limit: searchLimit,
            results: carrying ? mode.results : SearchResults(), order: carrying ? mode.resultsOrder : sort, wanted: sort,
            requests: lastSearchRequest, reader: reader, now: searchNow, makeWatcher: makeTreeWatcher,
            counters: searchCounters, send: send)
        mode.session = session
        if carrying { mode.shown = (id, mode.results.version) }
        mode.phase = .starting
        mode.foldersRead = 0
        mode.unreadable = 0
        search = mode
        scansStartedForTests += 1
        session.start()
        if searchState != before { onChange?(.state) }
    }

    /// Decides only from state the main thread owns: an event of any session but the current one is dropped.
    private func searchEvent(_ event: SearchSession.Event, session id: Int) {
        searchTurnsForTests += 1
        guard let mode = search, mode.session?.id == id else { return }
        switch event {
        case let .update(update):
            applySearch(update, of: id)
        case .tree(.rootChanged):
            // The folder's own load decides: a vanished folder opens the nearest one above and ends the search.
            reload()
        case .tree:
            searchAgain()
        }
    }

    private func applySearch(_ update: SearchUpdate, of id: Int) {
        guard var mode = search else { return }
        let before = searchState
        let selectionBefore = storedSelection
        var rowsChanged = false
        let shows = mode.shown?.session == id || !update.results.items.isEmpty || update.scanEnded
        let isNew = mode.shown?.session != id || mode.shown?.version != update.results.version
        // Hits of another order wait for the session's resort, which follows.
        if shows && isNew && update.order == sort {
            mode.results = update.results
            mode.resultsOrder = update.order
            mode.shown = (id, update.results.version)
            mode.shownText = mode.text
            rows = update.results.items
            totalCount = rows.count
            storedSelection = storedSelection.filter { update.results.keys.contains($0) }
            rowsChanged = true
        }
        var wishSettled = false
        if mode.shown?.session == id, mode.shown?.version == update.results.version {
            // `rows` show what this update read: each request it read is done, whatever others still wait.
            mode.unread = mode.unread.filter { !update.reads.read($0) }
            if let (keys, after) = pendingSelection, !mode.unread.contains(after) {
                pendingSelection = nil
                wishSettled = true
                let shown = keys.filter { update.results.keys.contains($0) }
                if !shown.isEmpty { storedSelection = shown }
            }
        }
        mode.phase = update.phase
        mode.foldersRead = update.foldersRead
        mode.unreadable = update.unreadable
        search = mode
        // A settled wish is news also when nothing else changed: a rename waits for it to go on.
        if rowsChanged || storedSelection != selectionBefore || wishSettled {
            onChange?(.updated)
        } else if searchState != before {
            onChange?(.state)
        }
    }
}
