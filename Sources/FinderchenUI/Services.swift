import AppKit
import FinderchenKit

/// Everything the windows share: the settings stores and the parts that reach outside the app.
/// Tests replace the parts that would touch the user's files, applications or pasteboard.
@MainActor
struct Services {
    var sorts: JSONStore<FolderSorts>
    var favorites: JSONStore<Favorites>
    var windows: JSONStore<[SavedWindow]>
    var view: JSONStore<ViewSettings>
    var icons: IconProvider
    var names = DisplayNames()
    var home = FileManager.default.homeDirectoryForCurrentUser
    var pasteboard: NSPasteboard = .general
    /// Opens a file or package with its application.
    var opener: (URL) -> Void = Opener.open
    var eject: (Volume) async throws -> Void = { try await Ejector.eject($0) }
    /// Reads the file system: only called off the main thread.
    var volumes: () -> [Volume] = { Volumes.mounted() }
    /// Free bytes of the volume holding a folder, read in the background.
    var freeSpace: @Sendable (URL) -> Int64? = { Services.freeBytes($0) }
    /// Whether a folder is on a network volume, read in the background.
    var isNetwork: @Sendable (URL) -> Bool = { Services.isNetworkFolder($0) }
    /// Whether a folder still exists, asked in the background before Back and Forward.
    var folderExists: @Sendable (URL) -> Bool = { Services.isFolder($0) }
    /// A check that takes longer counts as "folder gone", so a hung mount never blocks Back.
    var checkTimeout: TimeInterval = 1
    /// Background lookups that may hang are never started twice for the same path.
    var inFlight = InFlight()

    nonisolated static let supportDirectoryVariable = "FINDERCHEN_SUPPORT_DIR"

    nonisolated static var defaultSupportDirectory: URL {
        supportDirectory(environment: ProcessInfo.processInfo.environment)
    }

    nonisolated static func supportDirectory(environment: [String: String], home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let path = environment[supportDirectoryVariable], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return home.appendingPathComponent("Library/Application Support/finderchen", isDirectory: true)
    }

    /// The small settings files are read here, once at start.
    static func make(supportDirectory: URL = Services.defaultSupportDirectory) -> Services {
        func file(_ name: String) -> URL { supportDirectory.appendingPathComponent(name) }
        return Services(
            sorts: JSONStore(file: file("sorts.json"), default: FolderSorts()),
            favorites: JSONStore(file: file("favorites.json"), default: .initial),
            windows: JSONStore(file: file("windows.json"), default: []),
            view: JSONStore(file: file("view.json"), default: ViewSettings()),
            icons: IconProvider())
    }

    private nonisolated static func freeBytes(_ url: URL) -> Int64? {
        guard let values = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    nonisolated static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    private nonisolated static func isNetworkFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
    }
}

/// Keys of lookups that are running. A lookup on a hung volume may never return, so the same one
/// is not started again while it runs.
final class InFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: Set<String> = []

    /// False when the key is already running.
    func begin(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return keys.insert(key).inserted
    }

    func end(_ key: String) {
        lock.lock()
        keys.remove(key)
        lock.unlock()
    }
}

/// Opens files with NSWorkspace without waiting for it and tells the user when that fails.
@MainActor
enum Opener {
    static func open(_ url: URL) {
        // Off the main thread: finding the application may touch slow volumes.
        DispatchQueue.global(qos: .userInitiated).async {
            NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                guard let error else { return }
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { present(failure: message, for: url) }
                }
            }
        }
    }

    private static func present(failure message: String, for url: URL) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Strings.openFailed(url.lastPathComponent)
        alert.informativeText = message
        alert.addButton(withTitle: Strings.ok)
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}
