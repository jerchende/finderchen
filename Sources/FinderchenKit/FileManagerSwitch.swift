import Foundation
import UniformTypeIdentifiers

/// The user's standard file manager: the global setting `NSFileViewer`, which "Im Finder zeigen" of other apps
/// follows. A protocol so that no test reads or changes the user's. Only called off the main thread.
public protocol FileManagerRegistry: Sendable {
    /// The bundle identifier of the entry; `nil` when there is none, and the Finder is used.
    func fileViewer() -> String?
    /// `nil` removes the entry. Returns whether it reads back as wanted.
    func setFileViewer(_ bundleID: String?) -> Bool
}

/// The real entry, in the global domain of the user (the one of `defaults write -g`). Under XCTest it is neither read
/// nor written: every call counts in `reachedUnderTests`, which the test bundles check after every test.
public struct SystemFileViewer: FileManagerRegistry {
    private static let key = "NSFileViewer" as CFString
    private static let isUnderTests = NSClassFromString("XCTestCase") != nil
    private static let reached = ReachCounter()
    /// How often the real entry was asked for under XCTest.
    static var reachedUnderTests: Int { reached.value }

    public init() {}

    public func fileViewer() -> String? {
        guard !Self.countsUnderTests() else { return nil }
        return Self.read()
    }

    public func setFileViewer(_ bundleID: String?) -> Bool {
        guard !Self.countsUnderTests() else { return false }
        CFPreferencesSetValue(
            Self.key, bundleID as CFString?, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return Self.synchronize() && Self.read() == bundleID
    }

    /// True under XCTest, after counting: the caller then leaves the setting alone.
    private static func countsUnderTests() -> Bool {
        guard isUnderTests else { return false }
        reached.increment()
        return true
    }

    /// Synchronized first: another program may have changed the entry.
    private static func read() -> String? {
        _ = synchronize()
        return CFPreferencesCopyValue(
            key, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String
    }

    private static func synchronize() -> Bool {
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}

/// Puts finderchen in the Finder's place and back: as the application for folders, about which the system may ask the
/// user, and as the file viewer. What counts is what both places say afterwards, never an error alone.
public struct FileManagerSwitch: Sendable {
    /// Where finderchen is entered now.
    public struct State: Equatable, Sendable {
        /// Folders open with it.
        public var folders: Bool
        /// "Im Finder zeigen" of other apps leads to it.
        public var reveals: Bool
        public var isOn: Bool { folders && reveals }

        public init(folders: Bool, reveals: Bool) {
            self.folders = folders
            self.reveals = reveals
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// Both places are as wanted, perhaps already before.
        case done
        /// The user kept the application for folders, and nothing changed.
        case declined
        /// One place is as wanted, the other is not.
        case partly(State)
        /// Neither place is as wanted, and not only because the user said no.
        case failed(State)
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
    public func state() -> State {
        State(folders: apps.defaultApp(for: .folder)?.bundleID == bundleID, reveals: viewer.fileViewer() == bundleID)
    }

    /// Folders first: when the user keeps the old application for them, everything stays as it was. Returns after the
    /// user's answer.
    public func turnOn() async -> Outcome {
        await change.alone {
            let before = state()
            if !before.folders {
                let wasKept = await setFolders(to: app)
                let now = state()
                guard now.folders else { return wasKept ? .declined : now.reveals ? .partly(now) : .failed(now) }
            }
            if !before.reveals { _ = viewer.setFileViewer(bundleID) }
            let after = state()
            if after.isOn { return .done }
            return after.folders || after.reveals ? .partly(after) : .failed(after)
        }
    }

    /// Changes only what names finderchen; another file manager stays. The file viewer first: it needs no answer of the
    /// user, and goes also when the user keeps finderchen for folders.
    public func turnOff() async -> Outcome {
        await change.alone {
            let before = state()
            if before.reveals { _ = viewer.setFileViewer(nil) }
            let wasKept = before.folders ? await setFolders(to: Self.finder) : false
            let after = state()
            if !after.folders && !after.reveals { return .done }
            if wasKept && after == before && !after.reveals { return .declined }
            return after.folders && after.reveals ? .failed(after) : .partly(after)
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
