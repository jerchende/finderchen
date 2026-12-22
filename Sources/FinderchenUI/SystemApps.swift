import AppKit
import FinderchenKit
import UniformTypeIdentifiers
import os

/// The user's applications and default applications, from NSWorkspace. Under XCTest nothing is asked or changed:
/// making one and every call count in `reachedUnderTests`, which the test bundle checks after every test.
final class SystemApps: AppRegistry {
    private static let isUnderTests = NSClassFromString("XCTestCase") != nil
    private static let reached = OSAllocatedUnfairLock(initialState: 0)
    /// How often the real registry was reached under XCTest.
    static var reachedUnderTests: Int { reached.withLock { $0 } }

    init() {
        _ = Self.countsUnderTests()
    }

    /// True under XCTest, after counting: the caller then leaves the system alone.
    private static func countsUnderTests() -> Bool {
        guard isUnderTests else { return false }
        reached.withLock { $0 += 1 }
        return true
    }

    func apps(for type: UTType) -> [AppInfo] {
        guard !Self.countsUnderTests() else { return [] }
        return NSWorkspace.shared.urlsForApplications(toOpen: type).map(Self.read)
    }

    func defaultApp(for type: UTType) -> AppInfo? {
        guard !Self.countsUnderTests() else { return nil }
        return NSWorkspace.shared.urlForApplication(toOpen: type).map(Self.read)
    }

    func info(of app: URL) -> AppInfo {
        guard !Self.countsUnderTests() else { return AppInfo(url: app, bundleID: nil, name: "", version: nil) }
        return Self.read(app)
    }

    func setDefault(_ app: URL, for type: UTType) async throws {
        guard !Self.countsUnderTests() else { throw CocoaError(.featureUnsupported) }
        try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type)
    }

    /// The name as the Finder shows it, without ".app"; identifier and version from the bundle.
    private static func read(_ app: URL) -> AppInfo {
        var name = FileManager.default.displayName(atPath: app.path)
        if name.hasSuffix(".app") { name.removeLast(4) }
        let bundle = Bundle(url: app)
        return AppInfo(
            url: app, bundleID: bundle?.bundleIdentifier, name: name,
            version: bundle?.infoDictionary?["CFBundleShortVersionString"] as? String)
    }
}
