import AppKit
import FinderchenKit

/// The answers of one drop; only touched on the main thread.
private final class DropBatch: @unchecked Sendable {
    var results: [URL?]
    var pending: Int
    var timedOut = 0
    init(count: Int) {
        results = [URL?](repeating: nil, count: count)
        pending = count
    }
}

/// What the sidebars of all windows show: the favorites with their state and the mounted volumes.
/// One instance serves every window, so N windows do not ask the file system N times. Everything
/// that touches the file system runs in the background; the lists show what is known meanwhile.
///
/// Windows register with `observe`; the source only holds their handlers weakly (by owner), so it
/// never keeps a closed window alive.
@MainActor
final class SidebarSource {
    struct Favorite: Equatable {
        let url: URL
        let name: String
        /// False once a check found the folder gone; true while unknown.
        let exists: Bool
    }

    enum EjectOutcome: Equatable {
        case ejected(names: [String], isNetwork: Bool, isDiskImage: Bool)
        case failed(EjectError)
        /// A window did not leave the volume in time, so nothing was ejected.
        case stillInUse
        /// A job or a reception uses the volume; nothing was ejected and no window left it.
        case busy(volumeName: String, VolumeUse)
    }

    /// What a job or a reception does with a volume, for the sentence that refuses the eject.
    enum VolumeUse: Equatable {
        case copying, moving, trashing, renaming, creatingFolder, receiving, undoing, packing, unpacking

        /// By what the window asked for when it is known (an undo, a receive), else by the job's action.
        init(_ action: UndoEntry.Action, kind: JobKind? = nil) {
            switch kind {
            case .undo:
                self = .undoing
                return
            case .transfer(.receive):
                self = .receiving
                return
            default:
                break
            }
            switch action {
            case .copy: self = .copying
            case .move: self = .moving
            case .trash: self = .trashing
            case .rename: self = .renaming
            case .newFolder: self = .creatingFolder
            case .pack: self = .packing
            case .unpack: self = .unpacking
            }
        }
    }

    private struct Observer {
        weak var owner: AnyObject?
        let handler: () -> Void
    }

    private static let nameSlot = "sidebar.favorites"

    private(set) var favorites: [Favorite] = []
    private(set) var volumes: [Volume] = []
    /// Paths of the volumes that are being ejected right now.
    private(set) var ejecting: Set<String> = []
    /// Sends every window on the volume (path, and `st_dev` when known) to the home folder; false when one did not
    /// let go. The window manager sets this.
    var leaveVolume: (URL, Int32?) async -> Bool = { _, _ in true }
    /// Whether a window shows or requests a folder on the volume (path, and `st_dev` when known). The window
    /// manager sets this.
    var isUsingVolume: (URL, Int32?) -> Bool = { _, _ in false }

    private let services: Services
    private var observers: [Observer] = []
    private var names: [String] = []
    private var existence: [String: Bool] = [:]
    private var existenceCancels: [String: () -> Void] = [:]
    private var volumesRunning = false
    private var volumesAgain = false
    /// For tests: whether a volume query is running or about to run again.
    var isQueryingVolumesForTests: Bool { volumesRunning || volumesAgain }
    /// The running query started before a volume was ejected: its answer may still list it.
    private var runningQueryIsStale = false
    private var ejectingNames: [String: String] = [:]
    /// `st_dev` of the volumes being ejected, where it could be read, with their names.
    private var ejectingDevices: [Int32: String] = [:]
    private var tokens: [NSObjectProtocol] = []

    init(services: Services, observeSystem: Bool = true) {
        self.services = services
        reloadFavorites()
        refreshVolumes()
        guard observeSystem else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            tokens.append(
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshVolumes() }
                })
        }
        tokens.append(
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
    }

    deinit {
        for token in tokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Observing

    /// `handler` runs on the main thread whenever something changed. It lives as long as `owner`.
    func observe(_ owner: AnyObject, _ handler: @escaping () -> Void) {
        observers.removeAll { $0.owner == nil }
        observers.append(Observer(owner: owner, handler: handler))
    }

    /// For tests: how many live owners are registered.
    var observerCount: Int { observers.filter { $0.owner != nil }.count }

    private func changed() {
        observers.removeAll { $0.owner == nil }
        for observer in observers { observer.handler() }
    }

    // MARK: - Refreshing

    func refresh() {
        refreshVolumes()
        reloadFavorites()
    }

    /// At most one query runs; a request that arrives meanwhile runs once more afterwards.
    func refreshVolumes() {
        if volumesRunning {
            volumesAgain = true
            return
        }
        volumesRunning = true
        let read = services.volumes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let list = read()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.volumesRunning = false
                    if self.runningQueryIsStale {
                        self.runningQueryIsStale = false
                        self.volumesAgain = true
                    } else if list != self.volumes {
                        self.volumes = list
                        self.changed()
                    }
                    if self.volumesAgain {
                        self.volumesAgain = false
                        self.refreshVolumes()
                    }
                }
            }
        }
    }

    private func reloadFavorites() {
        let urls = services.favorites.value.folders
        names = services.names.names(for: urls, slot: Self.nameSlot) { [weak self] resolved in
            guard let self, self.services.favorites.value.folders == urls else { return }
            self.names = resolved
            self.rebuildFavorites()
        }
        rebuildFavorites()
        checkExistence(of: urls)
    }

    private func rebuildFavorites() {
        let urls = services.favorites.value.folders
        let list = zip(urls, names).map { Favorite(url: $0, name: $1, exists: existence[Self.key($0)] ?? true) }
        guard list != favorites else { return }
        favorites = list
        changed()
    }

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    /// One lookup per folder; a hung folder keeps its last known state and blocks nothing else.
    private func checkExistence(of urls: [URL]) {
        let exists = services.folderExists
        let checks = services.folderChecks
        for url in urls {
            let key = Self.key(url)
            existenceCancels[key]?()
            existenceCancels[key] = checks.request("folder:" + key, work: { exists(url) }) { [weak self] outcome in
                guard case let .value(found) = outcome else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.existence[key] != found else { return }
                        self.existence[key] = found
                        self.rebuildFavorites()
                    }
                }
            }
        }
    }

    // MARK: - Editing the favorites

    /// Adds folders above the favorite that is at `position` now (counted before the drop, like the
    /// table does); the place is kept relative to that neighbour if the list changes meanwhile.
    /// Folders that are already there are moved. Files and packages are left out; that is checked in
    /// the background with a time limit, so `completion` runs when the answers are in, with the number
    /// of items that were refused and how many of those ran into the time limit. Nothing on disk is touched.
    func addFavorites(_ urls: [URL], at position: Int, completion: ((_ refused: Int, _ timedOut: Int) -> Void)? = nil) {
        let neighbour = services.favorites.value.folders.indices.contains(position)
            ? services.favorites.value.folders[position] : nil
        let fallback = position
        let checks = services.dropChecks
        let timeout = services.checkTimeout
        let check = services.isDroppableFolder
        let batch = DropBatch(count: urls.count)
        guard !urls.isEmpty else {
            completion?(0, 0)
            return
        }
        for (index, url) in urls.enumerated() {
            checks.request(
                "drop:" + url.absoluteString, timeout: timeout,
                work: {
                    // The resolving of file reference URLs may touch the file system too.
                    let resolved = (url as NSURL).filePathURL ?? url
                    return check(resolved) ? resolved.standardizedFileURL : nil
                }
            ) { outcome in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in
                        switch outcome {
                        case let .value(folder): batch.results[index] = folder
                        case .timedOut: batch.timedOut += 1
                        }
                        batch.pending -= 1
                        guard batch.pending == 0, let self else { return }
                        let folders = batch.results.compactMap { $0 }
                        self.insert(folders, before: neighbour, fallback: fallback)
                        completion?(urls.count - folders.count, batch.timedOut)
                    }
                }
            }
        }
    }

    private func insert(_ folders: [URL], before neighbour: URL?, fallback: Int) {
        guard !folders.isEmpty else { return }
        var list = services.favorites.value
        var next: Int
        if let neighbour {
            next = list.folders.firstIndex { Self.key($0) == Self.key(neighbour) } ?? min(fallback, list.folders.count)
        } else {
            next = list.folders.count
        }
        for url in folders {
            let path = Self.key(url)
            if let existing = list.folders.firstIndex(where: { Self.key($0) == path }), existing < next { next -= 1 }
            list.insert(url, at: next)
            next += 1
        }
        services.favorites.value = list
        reloadFavorites()
    }

    /// Moves the favorite above `neighbour` (nil: to the end). Both are looked up now, not by index.
    func moveFavorite(_ url: URL, before neighbour: URL?) {
        var list = services.favorites.value
        guard let from = list.folders.firstIndex(where: { Self.key($0) == Self.key(url) }) else { return }
        let before: Int
        if let neighbour {
            guard let found = list.folders.firstIndex(where: { Self.key($0) == Self.key(neighbour) }) else { return }
            before = found
        } else {
            before = list.folders.count
        }
        let to = before > from ? before - 1 : before
        guard to != from else { return }
        list.move(from: from, to: to)
        services.favorites.value = list
        reloadFavorites()
    }

    /// Removes the entry from the list only; the folder stays untouched.
    func removeFavorite(_ url: URL) {
        var list = services.favorites.value
        guard let index = list.folders.firstIndex(where: { Self.key($0) == Self.key(url) }) else { return }
        list.remove(at: index)
        services.favorites.value = list
        existence.removeValue(forKey: Self.key(url))
        reloadFavorites()
    }

    // MARK: - Volumes

    /// The volume a folder lies on, found by path.
    func volume(containing folder: URL) -> Volume? {
        volumes.filter { $0.url.contains(folder) }.max {
            $0.url.standardizedFileURL.path.count < $1.url.standardizedFileURL.path.count
        }
    }

    func isEjecting(_ volume: Volume) -> Bool { ejecting.contains(Self.key(volume.url)) }

    /// The reason a window may not open or change `folder` right now: it lies on a volume that is being ejected, by
    /// its path or by `device`, the `st_dev` of the folder where the caller knows it already (the folder on screen).
    /// nil when it is fine. A quick answer without file access, for menus and dragging; the jobs check for themselves.
    func ejectionRefusal(for folder: URL, device: Int32? = nil) -> String? {
        for (key, name) in ejectingNames where URL(fileURLWithPath: key, isDirectory: true).contains(folder) {
            return Strings.leavingVolume(name)
        }
        if let device, let name = ejectingDevices[device] { return Strings.leavingVolume(name) }
        return nil
    }

    /// Ejects the volume and the other volumes of its device. First the center marks them, so that from then on no
    /// job starts on them; then the places of every job and open reception are compared with them, by path and by
    /// `st_dev` in the background (no answer in time: the path decides). One in use refuses the eject before any
    /// window moves. Else windows on any of them go to the home folder, and nothing opens on them meanwhile; only if
    /// all have let go (checked once more right before the call) is anything ejected. The marks go at the end,
    /// however it ends. Returns nil when this volume is being ejected already.
    func eject(_ volume: Volume) async -> EjectOutcome? {
        guard !isEjecting(volume) else { return nil }
        let targets = [volume] + Volumes.sharingDevice(with: volume, in: volumes)
        let keys = targets.map { Self.key($0.url) }
        let center = services.operations
        ejecting.formUnion(keys)
        for target in targets { ejectingNames[Self.key(target.url)] = target.name }
        changed()
        var marked: [Int32] = []
        defer {
            for target in targets { center.unmarkEjecting(target.url) }
            for device in marked { ejectingDevices.removeValue(forKey: device) }
            ejecting.subtract(keys)
            for key in keys { ejectingNames.removeValue(forKey: key) }
            changed()
            refreshVolumes()
        }
        let deviceOf = services.folderDevice
        let timeout = services.checkTimeout
        let devices = await Self.devices(of: targets.map(\.url), deviceOf, timeout: timeout)
        for (target, device) in zip(targets, devices) {
            center.markEjecting(target.url, device: device, name: target.name)
            if let device {
                ejectingDevices[device] = target.name
                marked.append(device)
            }
        }
        // In the same turn as the marks: a job that is not among these checks after them.
        let dialogs = services.dialogs
        let uses = center.jobs.flatMap { job in
            job.places.map { (place: $0, use: VolumeUse(job.action, kind: dialogs.kind(of: job.id))) }
        }
            + services.receptions.entries.map { (place: $0.target, use: VolumeUse.receiving) }
        if !uses.isEmpty {
            let found = await Self.devices(of: uses.map(\.place), deviceOf, timeout: timeout)
            for (index, use) in uses.enumerated() {
                for (target, device) in zip(targets, devices) {
                    let onIt = target.url.contains(use.place) || (device != nil && found[index] == device)
                    if onIt { return .busy(volumeName: target.name, use.use) }
                }
            }
        }
        for (target, device) in zip(targets, devices) {
            guard await leaveVolume(target.url, device) else { return .stillInUse }
        }
        // A window may have been told to go back there while the others were leaving.
        guard !zip(targets, devices).contains(where: { isUsingVolume($0.url, $1) }) else { return .stillInUse }
        do {
            try await services.eject(volume)
            // Gone for good: no second click on it, and an answer that was already on its way
            // must not bring it back.
            volumes.removeAll { keys.contains(Self.key($0.url)) }
            if volumesRunning { runningQueryIsStale = true }
            return .ejected(names: targets.map(\.name), isNetwork: volume.isNetwork, isDiskImage: volume.isDiskImage)
        } catch let error as EjectError {
            return .failed(error)
        } catch {
            return .failed(
                EjectError(volumeName: volume.name, reason: .systemRefused, systemMessage: error.localizedDescription))
        }
    }

    /// The `st_dev` of each place, read in the background; a place whose answer has not come within `timeout` is
    /// nil, so a hanging volume holds nothing up. Each distinct place is read once. A lookup that times out leaves
    /// its background thread waiting in `stat` until the volume answers; nothing waits for it.
    private static func devices(
        of places: [URL], _ deviceOf: @escaping @Sendable (URL) -> Int32?, timeout: TimeInterval
    ) async -> [Int32?] {
        let keys = places.map(key)
        let distinct = Array(Set(keys))
        let answers = DeviceAnswers()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = DeviceAnswers.Once(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                for path in distinct { answers.set(path, deviceOf(URL(fileURLWithPath: path))) }
                once.resume()
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) { once.resume() }
        }
        let known = answers.snapshot()
        return keys.map { known[$0] ?? nil }
    }
}

/// Devices as they come in from the background; read once the answers are in or the time is up.
private final class DeviceAnswers: @unchecked Sendable {
    /// Resumes a continuation once, whoever comes first.
    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }

        func resume() {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }

    private let lock = NSLock()
    private var devices: [String: Int32?] = [:]

    func set(_ path: String, _ device: Int32?) {
        lock.lock()
        devices[path] = device
        lock.unlock()
    }

    func snapshot() -> [String: Int32?] {
        lock.lock()
        defer { lock.unlock() }
        return devices
    }
}
