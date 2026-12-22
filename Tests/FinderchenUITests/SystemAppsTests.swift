import XCTest

@testable import FinderchenKit
@testable import FinderchenUI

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
