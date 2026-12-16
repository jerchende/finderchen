import AppKit
import FinderchenKit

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
        case ejected(names: [String], isNetwork: Bool)
        case failed(EjectError)
        /// A window did not leave the volume in time, so nothing was ejected.
        case stillInUse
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
    /// Sends every window on the volume to the home folder; false when one did not let go.
    /// The window manager sets this.
    var leaveVolume: (URL) async -> Bool = { _ in true }

    private let services: Services
    private var observers: [Observer] = []
    private var names: [String] = []
    private var existence: [String: Bool] = [:]
    private var existenceCancels: [String: () -> Void] = [:]
    private var volumesRunning = false
    private var volumesAgain = false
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
                    if list != self.volumes {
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

    /// Adds folders at `position` (counted before the drop, like the table does). Folders that are
    /// already there are moved. Files and packages are left out; that is checked in the
    /// background, so `completion` runs when the answer is in. Nothing on disk is touched.
    func addFavorites(_ urls: [URL], at position: Int, completion: (() -> Void)? = nil) {
        let check = services.isDroppableFolder
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let folders = urls.filter { check($0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.insert(folders, at: position)
                    completion?()
                }
            }
        }
    }

    private func insert(_ folders: [URL], at position: Int) {
        guard !folders.isEmpty else { return }
        var list = services.favorites.value
        var next = position
        for url in folders {
            let path = Self.key(url)
            if let existing = list.folders.firstIndex(where: { Self.key($0) == path }), existing < next { next -= 1 }
            list.insert(url, at: next)
            next += 1
        }
        services.favorites.value = list
        reloadFavorites()
    }

    /// `to` is the index the favorite has afterwards.
    func moveFavorite(from: Int, to: Int) {
        var list = services.favorites.value
        guard from != to else { return }
        list.move(from: from, to: to)
        guard list != services.favorites.value else { return }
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

    /// Ejects the volume and the other volumes of its device. Windows on any of them go to the home
    /// folder first; only if all have let go is anything ejected. Returns nil when this volume is
    /// being ejected already.
    func eject(_ volume: Volume) async -> EjectOutcome? {
        guard !isEjecting(volume) else { return nil }
        let targets = [volume] + Volumes.sharingDevice(with: volume, in: volumes)
        let keys = targets.map { Self.key($0.url) }
        ejecting.formUnion(keys)
        changed()
        defer {
            ejecting.subtract(keys)
            changed()
            refreshVolumes()
        }
        for target in targets {
            guard await leaveVolume(target.url) else { return .stillInUse }
        }
        do {
            try await services.eject(volume)
            return .ejected(names: targets.map(\.name), isNetwork: volume.isNetwork)
        } catch let error as EjectError {
            return .failed(error)
        } catch {
            return .failed(
                EjectError(volumeName: volume.name, reason: .systemRefused, systemMessage: error.localizedDescription))
        }
    }
}
