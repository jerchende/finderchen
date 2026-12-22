import UniformTypeIdentifiers
import XCTest

@testable import FinderchenKit

/// Answers from what the test put in and records what was asked. Never the system.
private final class FakeApps: AppRegistry, @unchecked Sendable {
    private let known: [UTType: [AppInfo]]
    private let defaults: [UTType: AppInfo]
    private let lock = NSLock()
    private var asked: [UTType] = []

    init(_ known: [UTType: [AppInfo]], defaults: [UTType: AppInfo] = [:]) {
        self.known = known
        self.defaults = defaults
    }

    var listed: [UTType] {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    func apps(for type: UTType) -> [AppInfo] {
        lock.lock()
        asked.append(type)
        lock.unlock()
        return known[type] ?? []
    }

    func defaultApp(for type: UTType) -> AppInfo? { defaults[type] }

    func info(of app: URL) -> AppInfo { AppInfo(url: app, bundleID: nil, name: app.lastPathComponent, version: nil) }

    func setDefault(_ app: URL, for type: UTType) async throws { XCTFail("listing apps must not change a default") }
}

final class AppChoicesTests: XCTestCase {
    private func item(_ name: String, _ kind: FileItem.Kind = .file) -> FileItem {
        FileItem(
            name: name, displayName: name, kind: kind, isSymlink: false, isHidden: false, size: nil,
            modified: .distantPast, fileID: 0)
    }

    private func app(_ name: String, version: String? = "1.0", in folder: String = "apps") -> AppInfo {
        AppInfo(
            url: URL(fileURLWithPath: "/nowhere/\(folder)/\(name).app", isDirectory: true),
            bundleID: "test.\(name.lowercased())", name: name, version: version)
    }

    func testTypesFollowTheExtension() throws {
        XCTAssertEqual(AppChoices.types(of: [item("a.pdf"), item("b.PDF"), item("c.txt")]), [.pdf, .plainText])
        XCTAssertNil(AppChoices.types(of: [item("a.pdf"), item("folder", .folder)]))
        XCTAssertNil(AppChoices.types(of: [item("a.pdf"), item("X.app", .package)]))
        XCTAssertNil(AppChoices.types(of: []))
        XCTAssertEqual(AppChoices.types(of: [item("README")]), [.data])
        let unknown = try XCTUnwrap(AppChoices.types(of: [item("x.fndnone")]))
        XCTAssertEqual(unknown.count, 1)
        XCTAssertTrue(unknown[0].isDynamic)
        for name in ["a.rtfd", "a.fndnone"] {
            let package = try XCTUnwrap(AppChoices.types(of: [item(name, .package)]))
            XCTAssertEqual(package.count, 1)
            XCTAssertTrue(package[0].conforms(to: .package), name)
        }
    }

    func testNoDefaultWithoutExtension() {
        XCTAssertFalse(AppChoices.canSetDefault(for: [item("README")]))
        XCTAssertFalse(AppChoices.canSetDefault(for: [item(".config")]))
        XCTAssertFalse(AppChoices.canSetDefault(for: [item("a.pdf"), item("README")]))
        XCTAssertFalse(AppChoices.canSetDefault(for: [item("folder", .folder)]))
        XCTAssertTrue(AppChoices.canSetDefault(for: [item("x.fndnone")]))
    }

    func testStandardComesFirstThenByName() {
        let preferred = app("Zeta")
        let apps = FakeApps(
            [.pdf: [preferred, app("Editor 10"), app("beta"), app("Editor 9"), app("Alpha")]], defaults: [.pdf: preferred])
        let choices = AppChoices.load([.pdf], from: apps)
        XCTAssertEqual(choices.standard, AppChoices.Entry(app: preferred, title: "Zeta"))
        XCTAssertEqual(choices.others.map(\.title), ["Alpha", "beta", "Editor 9", "Editor 10"])
    }

    func testSeveralTypesKeepOnlyCommonApps() {
        let both = app("Both")
        let other = app("Other")
        let apps = FakeApps(
            [.pdf: [both, app("Reader"), other], .plainText: [other, app("Writer"), both]],
            defaults: [.pdf: both, .plainText: other])
        let choices = AppChoices.load([.pdf, .plainText], from: apps)
        XCTAssertNil(choices.standard)
        XCTAssertEqual(choices.others.map(\.app), [both, other])
        XCTAssertEqual(apps.listed, [.pdf, .plainText])

        let shared = FakeApps(
            [.pdf: [both, other], .plainText: [other, both]], defaults: [.pdf: both, .plainText: both])
        XCTAssertEqual(AppChoices.load([.pdf, .plainText], from: shared).standard?.app, both)
        XCTAssertEqual(AppChoices.load([.pdf, .plainText], from: shared).others.map(\.app), [other])

        // One type has no default at all: the other one's is not the default of the selection.
        let half = FakeApps([.pdf: [both], .plainText: [both]], defaults: [.pdf: both])
        XCTAssertNil(AppChoices.load([.pdf, .plainText], from: half).standard)
    }

    func testEqualNamesAreToldApart() {
        let old = app("Editor", version: "1.0", in: "old")
        let new = app("Editor", version: "2.0", in: "new")
        let versions = AppChoices.load([.pdf], from: FakeApps([.pdf: [new, old]], defaults: [.pdf: new]))
        XCTAssertEqual(versions.standard?.title, "Editor (2.0)")
        XCTAssertEqual(versions.others.map(\.title), ["Editor (1.0)"])

        let first = app("Editor", version: "1.0", in: "first")
        let second = app("Editor", version: "1.0", in: "second")
        let unversioned = app("Editor", version: nil, in: "third")
        let folders = AppChoices.load([.pdf], from: FakeApps([.pdf: [second, unversioned, new, first]]))
        XCTAssertEqual(folders.others.map(\.title), ["Editor (2.0)", "Editor (first)", "Editor (second)", "Editor (third)"])
    }
}
