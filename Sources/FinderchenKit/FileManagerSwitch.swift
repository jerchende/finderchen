import Foundation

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

/// Puts finderchen in the Finder's place for "Im Finder zeigen" of other apps, and back. Folders that are opened
/// directly stay with the Finder: macOS protects their type and refuses every other application for it (seen with
/// 27.2). What counts is what the entry says afterwards, but one that was not stored is never as wanted, whatever it
/// reads as.
///
/// Everything here asks the system: only called off the main thread, and one change at a time, which the settings
/// window sees to.
public struct FileManagerSwitch: Sendable {
    /// Whether "Im Finder zeigen" of other apps leads to finderchen.
    public enum State: Equatable, Sendable {
        case on, off
        /// The entry could not be read.
        case unknown
    }

    public enum Outcome: Equatable, Sendable {
        /// The entry is as wanted, perhaps already before.
        case done
        /// The entry could not be changed or read, or another program changed it meanwhile. With what is true now.
        case failed(State)
        /// The app does not lie in "Programme" or has no identifier. Nothing was changed.
        case notInstalled
    }

    private let app: URL
    private let bundleID: String
    private let viewer: any FileManagerRegistry

    /// `app` and `bundleID` are finderchen's own.
    public init(app: URL, bundleID: String, viewer: any FileManagerRegistry) {
        self.app = app
        self.bundleID = bundleID
        self.viewer = viewer
    }

    /// Whether the app lies in "Programme" of the Mac or of the user, at any depth: a trial copy must not change
    /// anything. Compares paths only, so it may be asked on the main thread.
    public var isInstalled: Bool {
        let path = app.standardized.pathComponents
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [URL(fileURLWithPath: "/Applications", isDirectory: true), home.appendingPathComponent("Applications", isDirectory: true)]
            .contains { path.count > $0.pathComponents.count && path.starts(with: $0.pathComponents) }
    }

    /// By identifier alone: an update is still the same app.
    public func state() -> State {
        switch viewer.fileViewer() {
        case .app(bundleID): .on
        case .app, .absent: .off
        case .unknown: .unknown
        }
    }

    /// Writes unless the entry is finderchen's already: also over another file manager, and over an entry that cannot
    /// be read.
    public func turnOn() -> Outcome {
        guard isInstalled, !bundleID.isEmpty else { return .notInstalled }
        let before = state()
        return before == .on ? .done : change(to: bundleID, from: before, wanted: .on)
    }

    /// Like turning on only for an installed app: a trial copy must not take away what the installed one entered.
    /// Removes only an entry that names finderchen; another file manager stays, and so does an entry that cannot be
    /// read.
    public func turnOff() -> Outcome {
        guard isInstalled, !bundleID.isEmpty else { return .notInstalled }
        switch state() {
        case .off: return .done
        case .unknown: return .failed(.unknown)
        case .on: return change(to: nil, from: .on, wanted: .off)
        }
    }

    private func change(to entry: String?, from before: State, wanted: State) -> Outcome {
        guard viewer.setFileViewer(entry) else { return .failed(before) }
        let now = state()
        return now == wanted ? .done : .failed(now)
    }
}
