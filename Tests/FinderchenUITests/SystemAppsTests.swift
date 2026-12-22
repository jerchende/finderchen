import XCTest

@testable import FinderchenKit
@testable import FinderchenUI

/// The switch of the services takes its turn with the other changes of default applications.
@MainActor
final class FileManagerSwitchWiringTests: XCTestCase {
    func testTheSwitchOfTheServicesWaitsForTheOtherChanges() async throws {
        let apps = FakeApps(asks: true)
        let viewer = FakeViewer("test.foreign")
        let services = try testServices(try Scratch(), apps: apps, viewer: viewer)
        let other = AppInfo(url: URL(fileURLWithPath: "/nowhere/X.app", isDirectory: true), bundleID: nil, name: "X", version: nil)
        let change = services.defaultAppChange
        let toggle = services.fileManagerSwitch
        let first = Task { await change.run(other, types: [.pdf], files: [], timeLimit: 30) }
        try await until { apps.isAsking }
        let second = Task { await toggle.turnOn() }
        // Either it waits its turn, or it has wrongly asked: then the test ends, as the fake holds one question only.
        try await until { await change.waitingCount == 1 || apps.changes.count > 1 }
        guard apps.changes.count == 1 else { return XCTFail("asked while another question was open") }
        apps.answer(accept: false)
        _ = await first.value
        try await until { apps.isAsking }
        XCTAssertEqual(apps.changes.map(\.app), [other.url, Bundle.main.bundleURL])
        apps.answer(accept: false)
        let outcome = await second.value
        XCTAssertEqual(outcome, .declined)
        let entry = await Task.detached { viewer.fileViewer() }.value
        XCTAssertEqual(entry, "test.foreign")
    }

    private func until(_ condition: () async -> Bool, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !(await condition()) {
            guard Date() < deadline else { return XCTFail("timed out", line: line) }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}

/// Under XCTest the real registry only counts: nothing is asked of Launch Services and no default changes.
/// `ReachGuard` fails any test that reaches it.
final class SystemAppsTests: XCTestCase {
    /// For the class, not the test: the guard must be there before the test starts, also when this class runs alone.
    override class func setUp() {
        super.setUp()
        ReachGuard.install()
    }

    func testUnderTestsTheRealRegistryOnlyCountsAndTheGuardSeesIt() {
        let nowhere = URL(fileURLWithPath: "/nowhere/X.app", isDirectory: true)
        var before = SystemApps.reachedUnderTests
        func assertCounted(_ call: String, line: UInt = #line) {
            XCTAssertEqual(SystemApps.reachedUnderTests, before + 1, call, line: line)
            before = SystemApps.reachedUnderTests
        }
        let apps = SystemApps()
        assertCounted("init")
        XCTAssertEqual(apps.apps(for: .pdf), [])
        assertCounted("apps")
        XCTAssertNil(apps.defaultApp(for: .pdf))
        assertCounted("defaultApp")
        XCTAssertEqual(apps.info(of: nowhere), AppInfo(url: nowhere, bundleID: nil, name: "", version: nil))
        assertCounted("info")
        let refused = expectation(description: "nothing was set, so this must not look like success")
        Task {
            do { try await apps.setDefault(nowhere, for: .pdf) } catch { refused.fulfill() }
        }
        wait(for: [refused], timeout: 30)
        assertCounted("setDefault")
        // The guard reports this test after its end: that report is the point of this test. Only that one: a failed
        // assertion above must stay a failure.
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { $0.compactDescription.hasPrefix("the real app registry was reached") }
        XCTExpectFailure("the guard reports the reach of the real app registry", options: options)
    }
}
