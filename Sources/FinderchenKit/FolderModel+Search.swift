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
    /// The hits `rows` show, with the session and version they came from.
    var results = SearchResults()
    var shown: (session: Int, version: Int)?
    /// The text of the hits `rows` show; `nil` before the first hits of the search.
    var shownText: String?
    /// The folder's selection and order when the search began; both come back when it ends.
    let folderSelection: Set<String>
    let folderSort: SortOrder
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

/// What a session hands to the main thread: its whole state, so that a dropped update loses nothing.
struct SearchUpdate: Sendable {
    var results: SearchResults
    var order: SortOrder
    var phase: SearchState.Phase
    var foldersRead: Int
    var unreadable: Int
    var scanEnded: Bool
}

/// One scan of one text below one folder, with the tree watcher that keeps its hits current. Scan, sorting, merging
/// and every reconcile run on its own serial queue, so a read that hangs holds only this session; the main thread only
/// swaps what it is handed. `stop()` may come from any thread and returns at once; whatever the session still sends
/// after it, the main thread drops by the session's `id`.
final class SearchSession: @unchecked Sendable {
    enum Event: Sendable {
        case update(SearchUpdate)
        /// `.rescan` or `.rootChanged`: for the main thread to decide.
        case tree(TreeChange)
    }

    let id: Int
    let text: String
    private let root: URL
    private let query: NameQuery
    private let showHidden: Bool
    private let limit: Int
    private let reader: FolderModel.Reader
    private let makeWatcher: FolderModel.TreeWatcherFactory
    private let counters: SearchCounters
    private let send: @Sendable (Event) -> Void
    private let queue: DispatchQueue

    private let lock = NSLock()
    private var stopped = false
    private var scan: NameScan?
    private var watcher: FolderWatching?
    private var wantedOrder: SortOrder

    // Only touched on `queue`.
    private var results: SearchResults
    private var order: SortOrder
    /// Every folder the search has read, and the read subfolders of each.
    private var read = Set<String>()
    private var children: [String: Set<String>] = [:]
    private var phase: SearchState.Phase = .searching
    private var foldersRead = 0
    private var unreadable = 0
    private var scanEnded = false

    init(
        id: Int, text: String, root: URL, showHidden: Bool, limit: Int, order: SortOrder, results: SearchResults,
        reader: @escaping FolderModel.Reader, makeWatcher: @escaping FolderModel.TreeWatcherFactory,
        counters: SearchCounters, send: @escaping @Sendable (Event) -> Void
    ) {
        self.id = id
        self.text = text
        self.root = root
        query = NameQuery(text)
        self.showHidden = showHidden
        self.limit = limit
        self.order = order
        wantedOrder = order
        self.results = results
        self.reader = reader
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
            let created = makeWatcher(root) { [weak self] change in self?.treeChanged(change) }
            lock.lock()
            if stopped {
                lock.unlock()
                created.stop()
                return
            }
            watcher = created
            counters.addWatchers(1)
            lock.unlock()
            _ = run(NameScan(
                root: root, query: query, showHidden: showHidden, limit: limit, reader: reader,
                deliver: { [weak self] batch in self?.absorb(batch, ofTheScan: true) }))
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
        if watcher != nil { counters.addWatchers(-1) }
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

    /// Reads these folders again (`location`s) once the scan has ended.
    func reconcile(_ locations: [String]) {
        counters.addScans(1)
        queue.async { [self] in
            defer { counters.addScans(-1) }
            guard !isStopped else { return }
            reconcileNow(locations)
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

    /// A batch of the search's scan or of a scan of new folders. Every folder it read holds exactly its hits now.
    private func absorb(_ batch: ScanBatch, ofTheScan: Bool) {
        guard !isStopped else { return }
        takeWantedOrder()
        results.replace(in: Set(batch.readFolders), with: batch.hits, by: order)
        for location in batch.readFolders { noteRead(location) }
        foldersRead += batch.readFolders.count
        unreadable += batch.unreadable
        if batch.isCapped { phase = .capped }
        guard ofTheScan else { return }
        if batch.isFinished {
            if let failure = batch.failure {
                phase = .failed(failure)
                read = []
                children = [:]
            } else if !batch.isCapped {
                phase = .finished
            }
            // What the search started with and did not find again is gone.
            results.keepOnly(in: read)
            scanEnded = true
        }
        publish()
    }

    private func reconcileNow(_ reported: [String]) {
        takeWantedOrder()
        var replaced = Set<String>()
        var hits: [FileItem] = []
        var gone: [String] = []
        var fresh: [String] = []
        for reportedLocation in reported {
            // The stored form: a reported location may be the same in another Unicode form.
            guard let index = read.firstIndex(of: reportedLocation) else { continue }
            let location = read[index]
            let folder = location.isEmpty ? root : root.appendingPathComponent(location, isDirectory: true)
            let items: [FileItem]
            do {
                items = try reader(folder)
            } catch {
                if isStopped { return }
                // The start folder's fate is decided by its own load and the watcher's `.rootChanged`.
                if !location.isEmpty { gone.append(location) }
                continue
            }
            if isStopped { return }
            replaced.insert(location)
            var present = Set<String>()
            for var item in items where showHidden || !item.isHidden {
                if query.matches(item) {
                    item.location = location
                    hits.append(item)
                }
                if item.kind == .folder, !item.isSymlink, !item.isMountPoint {
                    let child = location.isEmpty ? item.name : location + "/" + item.name
                    present.insert(child)
                    if !read.contains(child) { fresh.append(child) }
                }
            }
            for child in children[location] ?? [] where !present.contains(child) { gone.append(child) }
        }
        for location in gone {
            results.remove(inside: location)
            forgetRead(below: location)
        }
        results.replace(in: replaced, with: hits, by: order)
        if !fresh.isEmpty {
            _ = run(NameScan(
                root: root, query: query, showHidden: showHidden, below: fresh, limit: max(0, limit - results.count),
                reader: reader, deliver: { [weak self] batch in self?.absorb(batch, ofTheScan: false) }))
        }
        if isStopped { return }
        publish()
    }

    private func noteRead(_ location: String) {
        guard read.insert(location).inserted, !location.isEmpty else { return }
        children[Self.parent(of: location), default: []].insert(location)
    }

    private func forgetRead(below location: String) {
        var pending = [location]
        while let next = pending.popLast() {
            read.remove(next)
            if let below = children.removeValue(forKey: next) { pending += below }
        }
        children[Self.parent(of: location)]?.remove(location)
    }

    private static func parent(of location: String) -> String {
        SearchResults.parts(location).dropLast().joined(separator: "/")
    }

    private func publish() {
        send(.update(SearchUpdate(
            results: results, order: order, phase: phase, foldersRead: foldersRead, unreadable: unreadable,
            scanEnded: scanEnded)))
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
            unreadable: search.unreadable)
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
            mode.phase = .starting
            mode.foldersRead = 0
            mode.unreadable = 0
            search = mode
            if searchState != before { onChange?(.state) }
        } else {
            isSwitchingSearch = true
            filter = ""
            isSwitchingSearch = false
            search = SearchMode(text: text, folderSelection: storedSelection, folderSort: sort)
            pendingSelection = nil
            rows = []
            totalCount = 0
            storedSelection = []
            onChange?(.replaced)
        }
        searchStartToken += 1
        let token = searchStartToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.searchDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, token == self.searchStartToken, let mode = self.search, mode.session == nil else { return }
                self.startSearchSession(carrying: mode.shownText == mode.text)
            }
        }
    }

    /// Shows the folder again, with its selection and order from before the search.
    public func endSearch() {
        guard search != nil else { return }
        leaveSearch()
        onChange?(.replaced)
    }

    /// The window changed these folders itself: their hits are read again at once, without waiting for the watcher.
    public func searchFoldersChanged(_ folders: [URL]) {
        guard let session = search?.session else { return }
        let locations = folders.compactMap { url in
            url.isSamePlace(as: folder) ? "" : FileItem.key(of: url, below: folder)
        }
        if !locations.isEmpty { session.reconcile(locations) }
    }

    /// For tests: scans and reconciles queued or running, also those of ended searches until their read returns.
    var liveScansForTests: Int { searchCounters.scans }

    /// For tests: tree watchers created and not stopped.
    var liveWatchersForTests: Int { searchCounters.watchers }

    // MARK: - Internal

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
        searchSessions += 1
        let id = searchSessions
        let send: @Sendable (SearchSession.Event) -> Void = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.searchEvent(event, session: id) }
            }
        }
        let session = SearchSession(
            id: id, text: mode.text, root: folder, showHidden: showHidden, limit: searchLimit, order: sort,
            results: carrying ? mode.results : SearchResults(), reader: reader, makeWatcher: makeTreeWatcher,
            counters: searchCounters, send: send)
        mode.session = session
        if carrying { mode.shown = (id, mode.results.version) }
        mode.phase = .starting
        mode.foldersRead = 0
        mode.unreadable = 0
        search = mode
        scansStartedForTests += 1
        session.start()
    }

    /// Decides only from state the main thread owns: an event of any session but the current one is dropped.
    private func searchEvent(_ event: SearchSession.Event, session id: Int) {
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
            mode.shown = (id, update.results.version)
            mode.shownText = mode.text
            rows = update.results.items
            totalCount = rows.count
            storedSelection = storedSelection.filter { update.results.keys.contains($0) }
            rowsChanged = true
        }
        mode.phase = update.phase
        mode.foldersRead = update.foldersRead
        mode.unreadable = update.unreadable
        search = mode
        if rowsChanged || storedSelection != selectionBefore {
            onChange?(.updated)
        } else if searchState != before {
            onChange?(.state)
        }
    }
}
