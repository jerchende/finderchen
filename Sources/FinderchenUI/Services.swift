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

    nonisolated static let supportDirectoryVariable = "FINDERCHEN_SUPPORT_DIR"

    nonisolated static var defaultSupportDirectory: URL {
        if let path = ProcessInfo.processInfo.environment[supportDirectoryVariable], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/finderchen", isDirectory: true)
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

    private nonisolated static func isNetworkFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
    }
}

/// Opens files with NSWorkspace without waiting for it and tells the user when that fails.
@MainActor
enum Opener {
    static func open(_ url: URL) {
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            let message = error.localizedDescription
            DispatchQueue.main.async {
                MainActor.assumeIsolated { present(failure: message, for: url) }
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
