import Foundation

/// The rows of one window: reads a folder in the background, keeps it up to date and applies
/// the filter, sort order and hidden setting. `folder` always names the folder the current
/// `rows` belong to; `requestedFolder` is the one being opened.
@MainActor
public final class FolderModel {
    public enum State: Equatable {
        case loading
        case loaded
        case failed(ReadError)
    }

    public enum Change: Equatable {
        /// Rows of another folder arrived.
        case replaced
        /// Rows of the same folder, their count or the selection changed.
        case updated
        /// Only the state changed.
        case state
    }

    public typealias Reader = @Sendable (URL) throws -> [FileItem]
    typealias WatcherFactory = @Sendable (URL, @escaping @Sendable () -> Void) -> FolderWatching
    typealias TreeWatcherFactory = @Sendable (URL, @escaping @Sendable (TreeChange) -> Void) -> FolderWatching

    public private(set) var folder: URL
    public private(set) var requestedFolder: URL
    /// See `open(_:sort:orElse:)`.
    private var openFallback: URL?
    public private(set) var state: State = .loaded
    public internal(set) var rows: [FileItem] = []
    /// Entries of the folder under the current hidden setting, ignoring the filter; while searching, the hits.
    public internal(set) var totalCount = 0
    /// `st_dev` of `folder` as the read found it, following links; `nil` while it is not known. Lets the window
    /// tell, without file access, that it shows a volume reached through a link.
    public private(set) var folderDevice: Int32?
    /// How the read finds `folderDevice`; tests replace it.
    public var deviceOf: @Sendable (URL) -> Int32? = { Volumes.nearestFolderDevice($0) }

    /// A non-empty filter selects its first match; clearing it keeps the selection. Empty while searching.
    public var filter: String = "" {
        didSet {
            guard !isOpening && !isSwitchingSearch && filter != oldValue else { return }
            if search != nil {
                filter = ""
                return
            }
            pendingSelection = nil  // the user typed: their choice from here on
            filterChanged()
        }
    }

    public var showHidden: Bool = false {
        didSet {
            guard showHidden != oldValue else { return }
            if !isTransitioning { recompute() }
            if search != nil { searchAgain() }
        }
    }

    /// While searching, the order of the hits; the folder keeps its own (`folderOrder`) and gets it back at the end.
    public var sort: SortOrder {
        didSet {
            guard !isOpening && !isSwitchingSearch && sort != oldValue else { return }
            if search != nil {
                searchSortChanged()
            } else if !isTransitioning {
                recompute()
            }
        }
    }

    /// The order a folder is shown in. Used when a folder vanished and its nearest existing
    /// parent opens in its place; without it the current order carries over.
    public var sortFor: ((URL) -> SortOrder)?

    /// Row keys (`FileItem.key`): file names in a folder, paths below the start folder while searching. Changes made
    /// by the view are not reported. Setting it is a choice of the user and drops a wish of `select(whenShown:)`.
    public var selection: Set<String> {
        get { storedSelection }
        set {
            storedSelection = newValue
            pendingSelection = nil
        }
    }

    /// The selection as the model changes it itself.
    var storedSelection: Set<String> = []
    /// Keys to select once a load shows them, with the last load started before the wish; while searching, with the
    /// number of the request that reads their folders again. See `select(whenShown:)`.
    var pendingSelection: (names: Set<String>, after: Int)?
    /// The load whose rows are being committed.
    var committingLoad = 0
    /// Grows whenever the rows shown come from a later read; see `shownLoad`.
    var shownReads = 0
    /// The number of the window's last request to read folders of a search again; never reused, also not by a later
    /// search.
    var lastSearchRequest = 0
    public var onChange: ((Change) -> Void)?
    /// The rows, or the error, of a read of the folder are in place, or the rows follow a new order or hidden setting;
    /// called also when nothing changed.
    public var onSettled: (() -> Void)?

    private struct Prepared: Sendable {
        var items: [FileItem] = []
        var folded = FoldedNames([])
        var sort: SortOrder
        var showHidden: Bool

        init(sort: SortOrder, showHidden: Bool) {
            self.sort = sort
            self.showHidden = showHidden
        }

        init(raw: [FileItem], sort: SortOrder, showHidden: Bool) {
            self.sort = sort
            self.showHidden = showHidden
            items = FinderchenKit.sorted(showHidden ? raw : raw.filter { !$0.isHidden }, by: sort)
            folded = FoldedNames(items)
        }
    }

    private enum Outcome: Sendable {
        case loaded(raw: [FileItem], prepared: Prepared, device: Int32?)
        case failed(ReadError)
        case vanished(nearest: URL)
    }

    private struct Snapshot {
        let folder: URL
        let rows: [FileItem]
        let totalCount: Int
        let selection: Set<String>
        let state: State
    }

    /// A read that hangs on a dead volume must not block later reads, so this is concurrent.
    private static let readQueue = DispatchQueue(
        label: "net.erchen.finderchen.folder-reader", qos: .userInitiated, attributes: .concurrent)

    /// Holds the watcher of one open. The watcher is created on a background queue, so the slot
    /// can be stopped before, during or after that; it never leaks a watcher.
    private final class WatcherSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var watcher: FolderWatching?
        private var stopped = false

        func install(_ make: () -> FolderWatching) {
            lock.lock()
            let alreadyStopped = stopped
            lock.unlock()
            if alreadyStopped { return }
            let created = make()
            lock.lock()
            if stopped {
                lock.unlock()
                created.stop()
            } else {
                watcher = created
                lock.unlock()
            }
        }

        func stop() {
            lock.lock()
            stopped = true
            let current = watcher
            watcher = nil
            lock.unlock()
            current?.stop()
        }
    }

    private struct Watch {
        let slot: WatcherSlot
        let onChange: @Sendable () -> Void
    }

    /// A queued reload by a file change starts no earlier than this multiple of the previous
    /// load's duration after that load, within these bounds.
    static let calmFactor = 5.0
    static let calmRange: ClosedRange<TimeInterval> = 0.2...3

    let reader: Reader
    private let loadingDelay: TimeInterval
    private let makeWatcher: WatcherFactory
    let makeTreeWatcher: TreeWatcherFactory

    /// The search shown instead of the folder; see `FolderModel+Search.swift`.
    var search: SearchMode?
    /// Guards the start of a search after the typing paused: only the newest call starts one.
    var searchStartToken = 0
    /// The number of the newest search session.
    var searchSessions = 0
    let searchCounters = SearchCounters()
    /// Set while entering or leaving a search changes filter and order, which must not act then.
    var isSwitchingSearch = false
    /// For tests: a lower limit of hits.
    var searchLimit = NameScan.hitLimit
    /// For tests: the clock that spaces the scan's batches.
    var searchNow: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// For tests: how many search sessions (scans of a text) have started.
    var scansStartedForTests = 0
    /// For tests: how many times the pause after the typing of a search text has run out, whether or not it started a scan.
    var searchStartTurnsForTests = 0
    /// For tests: how many times a search session has called the main thread.
    var searchTurnsForTests = 0
    /// For tests: a read of the folder is waiting for the one that runs (`reload()` while loading).
    var reloadQueuedForTests: Bool { reloadQueued }
    /// For tests: starts a read of the folder as its watcher does, unless one runs.
    func startLoadForTests() {
        guard !isLoading else { return }
        startLoad(of: requestedFolder, watch: nil)
    }

    private var raw: [FileItem] = []
    private var prepared: Prepared
    private var watcherSlot: WatcherSlot?
    private var watcherID = 0
    private var loadStarted: TimeInterval = 0
    private var lastLoadEnded: TimeInterval = -.infinity
    private var lastLoadDuration: TimeInterval = 0
    /// A reload asked for by the user: never delayed.
    private var externalReloadQueued = false
    private var calmToken = 0
    private var calmScheduledToken = -1
    /// Set by `open`, cleared when the first rows (or an error) take over.
    private var awaitingFirstRows = false
    private(set) var loadToken = 0
    /// The newest load that has ended, with rows or with an error.
    private(set) var endedLoad = 0
    /// For tests: how many answers of a read have come back to the main thread, used or dropped.
    private(set) var deliveriesForTests = 0
    private var isLoading = false
    private var reloadQueued = false
    /// Newest recompute wins; a commit of other data invalidates a running recompute.
    private var recomputeToken = 0
    private var dataVersion = 0
    private var isOpening = false
    /// From `open` until the new rows, the loading state or an error take over, the old rows
    /// stay untouched; filter, sort and hidden setting only apply to the new rows.
    private var isTransitioning = false

    public convenience init(reader: @escaping Reader = { try DirectoryReader.read($0) }) {
        self.init(reader: reader, loadingDelay: 1, makeWatcher: { folder, onChange in
            DirectoryWatcher(folder: folder, onChange: onChange)
        })
    }

    init(
        reader: @escaping Reader, loadingDelay: TimeInterval, makeWatcher: @escaping WatcherFactory,
        makeTreeWatcher: @escaping TreeWatcherFactory = { TreeWatcher(root: $0, onChange: $1) }
    ) {
        self.reader = reader
        self.loadingDelay = loadingDelay
        self.makeWatcher = makeWatcher
        self.makeTreeWatcher = makeTreeWatcher
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        folder = root
        requestedFolder = root
        sort = .byName
        prepared = Prepared(sort: .byName, showHidden: false)
    }

    deinit {
        watcherSlot?.stop()
        search?.session?.stop()
    }

    // MARK: - Commands

    /// The old rows stay until the new ones arrive (or loading takes longer than the delay).
    /// `sort` applies to the new rows only. `fallback` is opened instead of the nearest folder above when `target`
    /// turns out to be gone on this opening (the window at start goes home then); later it plays no part.
    public func open(_ target: URL, sort newSort: SortOrder? = nil, orElse fallback: URL? = nil) {
        // Every change of folder ends a search; the folder's rows stay until the new ones arrive, as always.
        if search != nil {
            leaveSearch()
            onChange?(.replaced)
        }
        requestedFolder = target
        openFallback = fallback
        isOpening = true
        if let newSort { sort = newSort }
        filter = ""
        isOpening = false
        recomputeToken += 1
        storedSelection = []
        pendingSelection = nil
        isTransitioning = true
        awaitingFirstRows = true
        reloadQueued = false
        externalReloadQueued = false
        startLoad(of: target, watch: startWatching(target))
    }

    /// While searching, searches again too.
    public func reload() {
        if isLoading {
            reloadQueued = true
        } else {
            startLoad(of: requestedFolder, watch: nil)
        }
        if search != nil { searchAgain() }
    }

    /// The order of the folder's rows: while searching, the one from before the search.
    var folderOrder: SortOrder { search?.folderSort ?? sort }

    // MARK: - Loading

    private func startLoad(of target: URL, watch: Watch?) {
        loadToken += 1
        calmToken += 1
        isLoading = true
        loadStarted = ProcessInfo.processInfo.systemUptime
        let token = loadToken
        let reader = reader
        let sort = folderOrder
        let showHidden = showHidden
        let makeWatcher = makeWatcher
        let deviceOf = deviceOf

        Self.readQueue.async { [weak self] in
            // Watch first, read second: a change between the two must not be lost.
            if let watch {
                watch.slot.install { makeWatcher(target, watch.onChange) }
            }
            let outcome: Outcome
            do {
                let raw = try reader(target)
                outcome = .loaded(
                    raw: raw, prepared: Prepared(raw: raw, sort: sort, showHidden: showHidden),
                    device: deviceOf(target))
            } catch let error as ReadError {
                outcome = error == .notFound ? .vanished(nearest: Self.nearestExistingFolder(above: target)) : .failed(error)
            } catch {
                outcome = .failed(.other(EIO))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.deliver(outcome, of: target, token: token) }
            }
        }

        if !target.isSamePlace(as: folder) {
            DispatchQueue.main.asyncAfter(deadline: .now() + loadingDelay) { [weak self] in
                MainActor.assumeIsolated { self?.loadingTookTooLong(token: token) }
            }
        }
    }

    private func deliver(_ outcome: Outcome, of target: URL, token: Int) {
        deliveriesForTests += 1
        guard token == loadToken else { return }
        switch outcome {
        case let .loaded(raw, prepared, device):
            if prepared.sort != folderOrder || prepared.showHidden != showHidden {
                prepareAgain(raw, of: target, device: device, token: token)
                return
            }
            committingLoad = token
            // The hits shown while searching did not come from this load.
            if search == nil { shownReads += 1 }
            openFallback = nil
            finishLoad {
                commit(folder: target, raw: raw, prepared: prepared, state: .loaded, device: device)
            }
        case let .failed(error):
            openFallback = nil
            finishLoad {
                commit(folder: target, raw: [], prepared: Prepared(sort: folderOrder, showHidden: showHidden), state: .failed(error))
            }
        case let .vanished(nearest):
            if let fallback = openFallback, !fallback.isSamePlace(as: target) {
                isLoading = false
                open(fallback, sort: sortFor?(fallback))
            } else if nearest.isSamePlace(as: target) {
                finishLoad {
                    commit(folder: target, raw: [], prepared: Prepared(sort: folderOrder, showHidden: showHidden), state: .failed(.notFound))
                }
            } else {
                isLoading = false
                open(nearest, sort: sortFor?(nearest))
            }
        }
    }

    /// Filter, sort or hidden setting changed while the read was running.
    private func prepareAgain(_ raw: [FileItem], of target: URL, device: Int32?, token: Int) {
        let sort = folderOrder
        let showHidden = showHidden
        Self.readQueue.async { [weak self] in
            let outcome = Outcome.loaded(
                raw: raw, prepared: Prepared(raw: raw, sort: sort, showHidden: showHidden), device: device)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.deliver(outcome, of: target, token: token) }
            }
        }
    }

    /// Runs `commit`, then starts the one queued follow-up load, if any.
    private func finishLoad(_ commit: () -> Void) {
        isLoading = false
        let now = ProcessInfo.processInfo.systemUptime
        lastLoadDuration = now - loadStarted
        lastLoadEnded = now
        endedLoad = loadToken
        commit()
        if reloadQueued {
            reloadQueued = false
            externalReloadQueued = false
            startLoad(of: requestedFolder, watch: nil)
        } else if externalReloadQueued {
            externalReloadQueued = false
            reloadAfterCalm()
        }
        onSettled?()
    }

    /// A reload caused by file changes: at once after a quiet phase, otherwise after the calm time.
    private func reloadAfterChange() {
        if isLoading {
            externalReloadQueued = true
            return
        }
        reloadAfterCalm()
    }

    private var calmTimerPending: Bool { calmScheduledToken == calmToken }

    private func reloadAfterCalm() {
        if calmTimerPending { return }
        let calm = min(max(lastLoadDuration * Self.calmFactor, Self.calmRange.lowerBound), Self.calmRange.upperBound)
        let wait = lastLoadEnded + calm - ProcessInfo.processInfo.systemUptime
        if wait <= 0 {
            startLoad(of: requestedFolder, watch: nil)
            return
        }
        calmToken += 1
        let token = calmToken
        calmScheduledToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, token == self.calmToken, !self.isLoading else { return }
                self.startLoad(of: self.requestedFolder, watch: nil)
            }
        }
    }

    private func loadingTookTooLong(token: Int) {
        guard token == loadToken, isLoading, !requestedFolder.isSamePlace(as: folder) else { return }
        // A search begun while the open was on its way ends with the folder it searched.
        leaveSearch()
        let before = snapshot()
        folder = requestedFolder
        folderDevice = nil
        raw = []
        prepared = Prepared(sort: sort, showHidden: showHidden)
        dataVersion += 1
        state = .loading
        storedSelection = []
        isTransitioning = false
        refilter()
        if !filter.isEmpty { selectFirstMatch() }
        report(since: before)
    }

    private func commit(
        folder newFolder: URL, raw newRaw: [FileItem], prepared newPrepared: Prepared, state newState: State,
        device: Int32? = nil
    ) {
        // A search begun while the open was on its way ends with the folder it searched.
        if !newFolder.isSamePlace(as: folder) { leaveSearch() }
        let before = snapshot()
        let replaced = !newFolder.isSamePlace(as: folder)
        let takesOver = replaced || isTransitioning || awaitingFirstRows
        isTransitioning = false
        awaitingFirstRows = false
        folder = newFolder
        folderDevice = device
        raw = newRaw
        prepared = newPrepared
        dataVersion += 1
        state = newState
        if replaced { storedSelection = [] }
        refilter()
        if takesOver && !filter.isEmpty { selectFirstMatch() }
        if newState == .loaded && search == nil { applyPendingSelection(raw: newRaw) }
        report(since: before)
    }

    // MARK: - Filter, sort and hidden setting

    private func filterChanged() {
        if isTransitioning { return }
        let before = snapshot()
        refilter()
        if !filter.isEmpty { selectFirstMatch() }
        report(since: before)
    }

    private func recompute() {
        recomputeToken += 1
        guard !raw.isEmpty else { return }
        let token = recomputeToken
        let version = dataVersion
        let raw = raw
        let sort = folderOrder
        let showHidden = showHidden
        Self.readQueue.async { [weak self] in
            let result = Prepared(raw: raw, sort: sort, showHidden: showHidden)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.applyRecomputed(result, token: token, version: version) }
            }
        }
    }

    private func applyRecomputed(_ result: Prepared, token: Int, version: Int) {
        guard token == recomputeToken, version == dataVersion else { return }
        let before = snapshot()
        prepared = result
        refilter()
        report(since: before)
        onSettled?()
    }

    /// Whether the loaded folder has an item of this name that the rows would show without the filter.
    public func holds(_ name: String) -> Bool { prepared.items.contains { $0.name == name } }

    /// False from a change of `showHidden` until the rows follow it; `onSettled` tells when they do.
    public var rowsFollowHiddenSetting: Bool { raw.isEmpty || prepared.showHidden == showHidden }

    public struct Found: Equatable {
        /// Those the rows show without the filter.
        public var listed: Set<String> = []
        /// Those the rows leave out because hidden files are off.
        public var hidden: Set<String> = []
        /// The filter does not let one of them through, hidden or not.
        public var isFiltered = false

        public init() {}
    }

    /// Which of `names` the last read of the folder found.
    public func found(_ names: Set<String>) -> Found {
        var found = Found()
        let query = filter.isEmpty ? nil : NameQuery(filter)
        for item in raw where names.contains(item.name) {
            if item.isHidden, !showHidden { found.hidden.insert(item.name) } else { found.listed.insert(item.name) }
            if let query, !query.isEmpty, !query.matches(item) { found.isFiltered = true }
        }
        return found
    }

    /// Rows from the prepared names; names that are gone or hidden by the filter leave the selection. While searching
    /// the rows are the hits and this does nothing.
    func refilter() {
        guard search == nil else { return }
        totalCount = prepared.items.count
        if filter.isEmpty {
            rows = prepared.items
        } else {
            let items = prepared.items
            rows = prepared.folded.indexes(matching: filter).map { items[$0] }
        }
        if !storedSelection.isEmpty {
            storedSelection.formIntersection(rows.map(\.name))
        }
    }

    private func selectFirstMatch() {
        storedSelection = rows.first.map { [$0.name] } ?? []
    }

    // MARK: - Watching

    /// Stops the old watcher at once; the new one is created by the background part of the load.
    private func startWatching(_ target: URL) -> Watch {
        watcherSlot?.stop()
        watcherID += 1
        let id = watcherID
        let slot = WatcherSlot()
        watcherSlot = slot
        return Watch(slot: slot) { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.externalChange(watcherID: id) }
            }
        }
    }

    private func externalChange(watcherID id: Int) {
        guard id == watcherID else { return }
        reloadAfterChange()
    }

    // MARK: - Reporting

    private func snapshot() -> Snapshot {
        Snapshot(folder: folder, rows: rows, totalCount: totalCount, selection: selection, state: state)
    }

    private func report(since before: Snapshot) {
        if !before.folder.isSamePlace(as: folder) {
            onChange?(.replaced)
        } else if before.rows != rows || before.totalCount != totalCount || before.selection != selection {
            onChange?(.updated)
        } else if before.state != state {
            onChange?(.state)
        }
    }

    // MARK: - Helpers

    /// Runs on the read queue, never on the main thread.
    private nonisolated static func nearestExistingFolder(above url: URL) -> URL {
        var current = url.standardizedFileURL
        while current.path != "/" {
            current = current.deletingLastPathComponent()
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: current.path, isDirectory: &isFolder), isFolder.boolValue {
                return current
            }
        }
        return URL(fileURLWithPath: "/", isDirectory: true)
    }
}
