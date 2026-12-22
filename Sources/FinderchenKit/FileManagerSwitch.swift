import Foundation
import UniformTypeIdentifiers

/// What the setting for the standard file manager says.
public enum FileViewerEntry: Equatable, Sendable {
    /// There is no entry, and the Finder is used.
    case absent
    /// The bundle identifier of the entry.
    case app(String)
    /// It could not be read.
    case unknown
}

/// The user's standard file manager: the global setting `NSFileViewer`, which "Im Finder zeigen" of other apps
/// follows. A protocol so that no test reads or changes the user's. Only called off the main thread.
public protocol FileManagerRegistry: Sendable {
    func fileViewer() -> FileViewerEntry
    /// `nil` removes the entry. False when that was not stored; what `fileViewer` says then may be wrong.
    func setFileViewer(_ bundleID: String?) -> Bool
}

/// The real entry, in the global domain of the user (the one of `defaults write -g`). Under XCTest it is neither read
/// nor written: making one and every attempt to reach it count in `reachedUnderTests`, which the test bundles check
/// after every test; tests of the logic give it a `Store` of their own.
public struct SystemFileViewer: FileManagerRegistry {
    /// The setting as the system's preferences offer it: values are read from and written to a cache in the process.
    struct Store: Sendable {
        /// Stores what was set and drops the cache. False: what was set is still only in the cache.
        var synchronize: @Sendable () -> Bool
        var value: @Sendable () -> CFPropertyList?
        /// `nil` removes the entry.
        var set: @Sendable (CFPropertyList?) -> Void
    }

    private static let reached = ReachCounter()
    /// How often the real entry was asked for under XCTest.
    static var reachedUnderTests: Int { reached.value }

    private static let real = Store(
        synchronize: { CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) },
        value: {
            CFPreferencesCopyValue(
                "NSFileViewer" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        },
        set: {
            CFPreferencesSetValue(
                "NSFileViewer" as CFString, $0, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        })
    /// Refuses and counts. Reading and writing begin with `synchronize`, so nothing else is reached.
    private static let refusing = Store(
        synchronize: {
            reached.increment()
            return false
        }, value: { nil }, set: { _ in })

    private let store: Store

    public init() {
        let isUnderTests = NSClassFromString("XCTestCase") != nil
        if isUnderTests { Self.reached.increment() }
        self.init(store: isUnderTests ? Self.refusing : Self.real)
    }

    init(store: Store) {
        self.store = store
    }

    /// Synchronized first: another program may have changed the entry, and after a failure the cache may say something
    /// that is not stored.
    public func fileViewer() -> FileViewerEntry {
        guard store.synchronize() else { return .unknown }
        return (store.value() as? String).map(FileViewerEntry.app) ?? .absent
    }

    public func setFileViewer(_ bundleID: String?) -> Bool {
        // Without the value from before nothing could be taken back.
        guard store.synchronize() else { return false }
        let before = store.value()
        store.set(bundleID as CFString?)
        guard store.synchronize() else {
            // The wanted value would be stored by any later synchronizing, also one that only wants to read.
            store.set(before)
            _ = store.synchronize()
            return false
        }
        return store.value() as? String == bundleID
    }
}

/// Puts finderchen in the Finder's place and back: as the application for folders, about which the system may ask the
/// user, and as the file viewer. What counts is what both places say afterwards, not an
/// error about folders; only an entry that was not stored counts as unchanged, whatever it reads as.
public struct FileManagerSwitch: Sendable {
    /// Where finderchen is entered now.
    public struct State: Equatable, Sendable {
        /// Folders open with it.
        public var folders: Bool
        /// "Im Finder zeigen" of other apps leads to it.
        public var reveals: Bool
        /// False: the entry for "Im Finder zeigen" could not be read, and `reveals` is false only for that reason.
        public var isRevealsKnown: Bool
        public var isOn: Bool { folders && reveals }

        public init(folders: Bool, reveals: Bool, isRevealsKnown: Bool = true) {
            self.folders = folders
            self.reveals = reveals
            self.isRevealsKnown = isRevealsKnown
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// Both places are as wanted, perhaps already before.
        case done
        /// The user kept the application for folders, nothing was changed, and both places read as before. When turning
        /// on, that includes an entry for "Im Finder zeigen" that could not be read either time.
        case declined
        /// One place is as wanted, the other is not or could not be read.
        case partly(State)
        /// Neither place is known to be as wanted, and not only because the user said no: a change failed, the entry
        /// for "Im Finder zeigen" could not be changed or read, or another program changed a place meanwhile.
        case failed(State)
        /// The app does not lie in "Programme" or has no identifier. Nothing was asked or changed.
        case notInstalled
    }

    static let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)

    private let app: URL
    private let bundleID: String
    private let apps: any AppRegistry
    private let viewer: any FileManagerRegistry
    private let change: DefaultAppChange

    /// `app` and `bundleID` are finderchen's own. `change` makes the other changes of default applications: the switch
    /// takes its turn with them, so that the system never has two questions open.
    public init(
        app: URL, bundleID: String, apps: any AppRegistry, viewer: any FileManagerRegistry, change: DefaultAppChange
    ) {
        self.app = app
        self.bundleID = bundleID
        self.apps = apps
        self.viewer = viewer
        self.change = change
    }

    /// Whether the app lies in "Programme" of the Mac or of the user, at any depth: the system does not offer apps from
    /// temporary folders, and a trial copy must not change anything. Compares paths only.
    public var isInstalled: Bool {
        let path = app.standardized.pathComponents
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [URL(fileURLWithPath: "/Applications", isDirectory: true), home.appendingPathComponent("Applications", isDirectory: true)]
            .contains { path.count > $0.pathComponents.count && path.starts(with: $0.pathComponents) }
    }

    /// Asks the system: only called off the main thread. By identifier alone: an update is still the same app.
    public func state() -> State { state(viewer.fileViewer()) }

    private func state(_ entry: FileViewerEntry) -> State {
        State(
            folders: apps.defaultApp(for: .folder)?.bundleID == bundleID, reveals: entry == .app(bundleID),
            isRevealsKnown: entry != .unknown)
    }

    /// Folders first: when the user keeps the old application for them, the file viewer is not touched. Returns after
    /// the user's answer.
    public func turnOn() async -> Outcome {
        guard isInstalled, !bundleID.isEmpty else { return .notInstalled }
        return await change.alone {
            let before = state()
            let wasKept = before.folders ? false : await setFolders(to: app)
            // Read again: the question may have been open for long.
            let entry = viewer.fileViewer()
            var now = state(entry)
            if now.folders && !now.reveals {
                let isStored = viewer.setFileViewer(bundleID)
                now = isStored ? state() : state(entry)
            }
            if now.isOn { return .done }
            if wasKept && now == before { return .declined }
            return now.folders || now.reveals ? .partly(now) : .failed(now)
        }
    }

    /// Like turning on only for an installed app: a trial copy must not take away what the installed one entered.
    /// Changes only what names finderchen; another file manager stays, and so does an entry that cannot be read. The
    /// file viewer first: it needs no answer of the user, and goes also when the user keeps finderchen for folders.
    public func turnOff() async -> Outcome {
        guard isInstalled, !bundleID.isEmpty else { return .notInstalled }
        return await change.alone {
            let entry = viewer.fileViewer()
            let before = state(entry)
            let isStored = before.reveals ? viewer.setFileViewer(nil) : true
            let wasKept = before.folders ? await setFolders(to: Self.finder) : false
            let after = isStored ? state() : state(entry)
            let isGone = after.isRevealsKnown && !after.reveals
            if !after.folders && isGone { return .done }
            if wasKept && after == before && isGone { return .declined }
            return !after.folders || isGone ? .partly(after) : .failed(after)
        }
    }

    /// Returns whether the system reports that the user kept the old application. What is true is read afterwards.
    private func setFolders(to app: URL) async -> Bool {
        do {
            try await apps.setDefault(app, for: .folder)
            return false
        } catch {
            return Self.isRefusal(error as NSError)
        }
    }

    /// The user's "Behalten" in the system's question.
    private static func isRefusal(_ error: NSError) -> Bool {
        guard error.domain == NSCocoaErrorDomain, error.code == CocoaError.Code.fileReadUnknown.rawValue,
            let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
        else { return false }
        return cause.domain == NSOSStatusErrorDomain && cause.code == -128
    }
}
