import AppKit
import FinderchenKit
import UniformTypeIdentifiers

/// Everything the windows share: the settings stores and the parts that reach outside the app.
/// Tests replace the parts that would touch the user's files, applications or pasteboard.
@MainActor
struct Services {
    var sorts: JSONStore<FolderSorts>
    var favorites: JSONStore<Favorites>
    var windows: JSONStore<[SavedWindow]>
    var view: JSONStore<ViewSettings>
    var icons: IconProvider
    /// Every file operation of every window. No default: whoever makes services names the Trash it uses, so that
    /// no test can reach the user's own.
    var operations: OperationCenter
    /// Where the questions of running jobs and their after-job sheets are shown, one at a time per window.
    var dialogs: DialogQueue
    /// The copied and cut files, one for all windows. Tests give it a pasteboard of their own.
    var clipboard: FileClipboard
    var names = DisplayNames()
    var home = FileManager.default.homeDirectoryForCurrentUser
    /// Where a window opens at start, and with ⌘N or the Dock icon without a window: the setting "Neue Fenster
    /// öffnen in", by default Downloads. When it is gone, the window goes home.
    var startFolder: URL { view.value.newWindowFolder ?? downloads }
    var downloads: URL { home.appendingPathComponent("Downloads", isDirectory: true) }
    var pasteboard: NSPasteboard { clipboard.pasteboard }
    /// The bubble at a rename field; tests put a recorder in its place.
    var renameBubble: () -> RenameBubble = { PopoverBubble() }
    /// Which applications open which type. No default, as for the Trash: no test reaches the user's defaults.
    var apps: any AppRegistry
    /// Changes the default applications, for all windows one after the other: a second change waits until the user has
    /// answered the system's question about the first.
    var defaultAppChange: DefaultAppChange
    /// Lets "Im Finder zeigen" of other apps lead to finderchen, and back.
    var fileManagerSwitch: FileManagerSwitch
    /// finderchen's own identifier: files are never opened with it, it would only be asked to show them.
    var ownBundleID: String?
    /// Opens a file or package with its application.
    var opener: (URL) -> Void = Opener.open
    /// Which of the items would start code that their rows do not show, in the same order; answers later, on the main
    /// thread. Tests answer at once.
    var launchCheck: (_ items: [URL], _ answer: @escaping @MainActor ([LaunchCheck.Disguise?]) -> Void) -> Void = { items, answer in
        DispatchQueue.global(qos: .userInitiated).async {
            let found = items.map(LaunchCheck.disguise)
            DispatchQueue.main.async { MainActor.assumeIsolated { answer(found) } }
        }
    }
    /// Opens files with the application the user chose.
    var openWith: ([URL], URL) -> Void = Opener.open(_:with:)
    /// Asks the user for an application, as a sheet of the window; `nil` when the user cancels.
    var chooseApp: (NSWindow?, @escaping (URL?) -> Void) -> Void = AppChooser.choose
    /// Asks the user for the folder of new windows, as a sheet of the window; `nil` when the user cancels.
    var chooseFolder: (NSWindow?, @escaping (URL?) -> Void) -> Void = FolderChooser.choose
    /// The icon of an application as the system has it, not yet drawn: only called off the main thread.
    var appIcon: @Sendable (URL) -> NSImage = { NSWorkspace.shared.icon(forFile: $0.path) }
    /// Reads a folder for the windows and their searches: only called off the main thread. Tests put in one that
    /// holds.
    var folderReader: FolderModel.Reader = { try DirectoryReader.read($0) }
    /// Whether Full Disk Access is granted: only called off the main thread.
    var diskAccess: @Sendable () -> Bool = { DiskAccess.isGranted() }
    /// Opens a URL with the system (the page of the system settings); tests only record it.
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var eject: (Volume) async throws -> Void = { try await Ejector.eject($0) }
    /// Reads the file system: only called off the main thread.
    var volumes: @Sendable () -> [Volume] = { Volumes.mounted() }
    /// Free bytes of the volume holding a folder, read in the background.
    var freeSpace: @Sendable (URL) -> Int64? = { Volumes.freeBytes(of: $0) }
    /// Whether a folder is on a network volume, read in the background.
    var isNetwork: @Sendable (URL) -> Bool = { Services.isNetworkFolder($0) }
    /// Whether a folder still exists, asked in the background before Back and Forward.
    var folderExists: @Sendable (URL) -> Bool = { Services.isFolder($0) }
    /// Whether a dropped item may become a favorite: a folder, not a package. Read in the background.
    var isDroppableFolder: @Sendable (URL) -> Bool = { Services.isPlainFolder($0) }
    /// A check that takes longer counts as "folder gone", so a hung mount never blocks Back.
    var checkTimeout: TimeInterval = 1
    /// Lookups shared by all windows: a second caller for the same path waits for the running one.
    var folderChecks = Lookups<Bool>()
    var freeSpaceLookups = Lookups<Int64?>()
    var networkChecks = Lookups<Bool>()
    /// Resolves and checks dropped items: the folder to use, or nil.
    var dropChecks = Lookups<URL?>()
    /// Reads of the standard file manager for the settings; they ask the system, which may hang as well.
    var fileManagerReads = Lookups<FileManagerSwitch.State>()
    /// Says a text through VoiceOver, for an element on screen.
    var announce: (_ text: String, _ element: Any) -> Void = { text, element in
        NSAccessibility.post(element: element, notification: .announcementRequested, userInfo: StatusBar.announcement(text))
    }
    /// What a reveal of files by another app means in folders and names: only called off the main thread.
    var revealTargets: @Sendable ([URL]) -> [RevealTarget] = { RevealTarget.targets(for: $0) }
    var revealLookups = Lookups<[RevealTarget]>()
    /// Promised files on their way, by target folder; one for all windows.
    var receptions = OpenReceptions()
    /// Closed from the decision to quit on: no new job starts then.
    var quitGate = QuitGate()
    /// `st_dev` of the nearest existing folder at or above a place, following links; nil when it cannot be read.
    /// Only called off the main thread.
    var folderDevice: @Sendable (URL) -> Int32? = { Volumes.nearestFolderDevice($0) }
    /// Whether an item (first, a link as itself) lies on the volume of a folder (second); nil when either cannot be
    /// read. Only called off the main thread.
    var sameVolume: @Sendable (URL, URL) -> Bool? = { item, folder in
        var itemInfo = stat()
        var folderInfo = stat()
        guard lstat(item.path, &itemInfo) == 0, stat(folder.path, &folderInfo) == 0 else { return nil }
        return itemInfo.st_dev == folderInfo.st_dev
    }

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

    /// The small settings files are read here, once at start. `trasher` is the Trash the operations use, `finder`
    /// what they ask to trash items the Trash refused for missing rights (`nil`: such a refusal is a question), `apps`
    /// knows which applications open what, `viewer` which one is the standard file manager, and `pasteboard` is the one
    /// the clipboard works on. No defaults: only the app passes the real ones. `app` and `bundleID` are finderchen's own.
    static func make(
        supportDirectory: URL = Services.defaultSupportDirectory, trasher: any Trasher, finder: (any FinderTrasher)?,
        apps: any AppRegistry, viewer: any FileManagerRegistry, pasteboard: NSPasteboard,
        app: URL = Bundle.main.bundleURL, bundleID: String? = Bundle.main.bundleIdentifier
    ) -> Services {
        func file(_ name: String) -> URL { supportDirectory.appendingPathComponent(name) }
        let partials = PartialNames(installation: PartialNames.installation(in: supportDirectory))
        let quitGate = QuitGate()
        let operations = OperationCenter(
            environment: OperationEnvironment(
                trasher: trasher, partials: partials, finder: finder, mayAskFinder: { !quitGate.isClosed }))
        operations.receivedFolderName = Strings.receivedFolder
        // Only a program without a bundle has no identifier (the measuring tool), and that one is not installed.
        let fileManagerSwitch = FileManagerSwitch(app: app, bundleID: bundleID ?? "", viewer: viewer)
        var services = Services(
            sorts: JSONStore(file: file("sorts.json"), default: FolderSorts()),
            favorites: JSONStore(file: file("favorites.json"), default: .initial),
            windows: JSONStore(file: file("windows.json"), default: []),
            view: JSONStore(file: file("view.json"), default: ViewSettings()),
            icons: IconProvider(),
            operations: operations,
            dialogs: DialogQueue.shared, clipboard: FileClipboard(pasteboard: pasteboard), apps: apps,
            defaultAppChange: DefaultAppChange(registry: apps), fileManagerSwitch: fileManagerSwitch)
        services.quitGate = quitGate
        services.ownBundleID = bundleID
        return services
    }

    /// Whether an application is finderchen, this copy or another one.
    func isOwn(_ app: AppInfo) -> Bool { app.bundleID != nil && app.bundleID == ownBundleID }

    /// Waits until every settings file is written.
    func flushStores() {
        sorts.flush()
        favorites.flush()
        windows.flush()
        view.flush()
    }

    nonisolated static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    nonisolated static func isPlainFolder(_ url: URL) -> Bool {
        guard isFolder(url) else { return false }
        return (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage != true
    }

    private nonisolated static func isNetworkFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
    }
}

/// The panel of "Anderes Programm…": applications only, starting in "Programme".
@MainActor
enum AppChooser {
    static func choose(on window: NSWindow?, answer: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.ask(on: window, answer: answer)
    }
}

/// The panel of "Anderer Ordner…" in the settings: one folder, which may be made there.
@MainActor
enum FolderChooser {
    static func choose(on window: NSWindow?, answer: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = Strings.chooseFolder
        panel.ask(on: window, answer: answer)
    }
}

extension NSOpenPanel {
    /// As a sheet of the window, else on its own; `nil` when the user cancels.
    fileprivate func ask(on window: NSWindow?, answer: @escaping (URL?) -> Void) {
        let finish = { (response: NSApplication.ModalResponse) in answer(response == .OK ? self.url : nil) }
        if let window {
            beginSheetModal(for: window, completionHandler: finish)
        } else {
            begin(completionHandler: finish)
        }
    }
}

/// App-modal alerts. One that runs inside a block of the main queue or a task of the main actor holds back every later
/// one until it is closed: answers of jobs, rows of windows, reveals.
@MainActor
enum ModalTurn {
    /// Runs `work` soon, from the run loop itself, so that the main queue goes on behind an alert it opens. While
    /// another modal session is up it waits for its end.
    static func run(_ work: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { work() } }
    }
}

/// Opens files with NSWorkspace without waiting for it and tells the user when that fails.
@MainActor
enum Opener {
    static func open(_ url: URL) {
        // Off the main thread: finding the application may touch slow volumes.
        DispatchQueue.global(qos: .userInitiated).async {
            NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                report(error, opening: [url])
            }
        }
    }

    /// The same with the application the user chose.
    static func open(_ urls: [URL], with app: URL) {
        DispatchQueue.global(qos: .userInitiated).async {
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                report(error, opening: urls)
            }
        }
    }

    /// Called by NSWorkspace on a thread of its own.
    private nonisolated static func report(_ error: Error?, opening urls: [URL]) {
        guard let error else { return }
        let message = error.localizedDescription
        DispatchQueue.main.async {
            MainActor.assumeIsolated { present(failure: message, for: urls) }
        }
    }

    /// The window a failure is shown on. While the app is not in front it may have neither a key nor a main window.
    static var sheetWindow: NSWindow? { NSApp.keyWindow ?? NSApp.mainWindow ?? DialogQueue.shared.frontWindow() }

    private static func present(failure message: String, for urls: [URL]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = urls.count == 1 ? Strings.openFailed(urls[0].lastPathComponent) : Strings.openFailed(count: urls.count)
        alert.informativeText = message
        alert.addButton(withTitle: Strings.ok)
        if let window = sheetWindow {
            alert.beginSheetModal(for: window)
        } else {
            ModalTurn.run {
                // A window may have opened meanwhile.
                if let window = sheetWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
            }
        }
    }
}
