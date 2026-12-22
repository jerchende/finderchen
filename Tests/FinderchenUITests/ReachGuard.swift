import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// No test may talk to the real Finder, reach the real Trash, ask for or change the user's default applications or
/// standard file manager, or let the system show its eject dialog: after every test, a request that reached
/// `SystemFinder`, `SystemTrasher`, `SystemApps` or `SystemFileViewer`, or a real unmount asked for with the system's
/// dialogs, during it fails that test. None happens under XCTest (nothing is sent, moved, asked, read or written, the
/// unmount gets `.withoutUI`); this makes the place that asked for it visible. Installed with the first throwaway
/// folder of the bundle, or by a test class that needs it without one.
final class ReachGuard: NSObject, XCTestObservation, @unchecked Sendable {
    private static let shared: ReachGuard = {
        let guardian = ReachGuard()
        XCTestObservationCenter.shared.addTestObserver(guardian)
        return guardian
    }()

    static func install() { _ = shared }

    /// Checked in a teardown block of the test itself: after it has finished, nothing can be recorded on it.
    func testCaseWillStart(_ testCase: XCTestCase) {
        let finder = SystemFinder.reachedUnderTests
        let dialogs = Ejector.systemDialogsUnderTests
        let trash = SystemTrasher.reachedUnderTests
        let viewer = SystemFileViewer.reachedUnderTests
        let apps = SystemApps.reachedUnderTests
        testCase.addTeardownBlock { [weak testCase] in
            let asked = SystemFinder.reachedUnderTests - finder
            if asked > 0 {
                testCase?.record(XCTIssue(type: .assertionFailure, compactDescription: "the real Finder was asked \(asked) times"))
            }
            let trashed = SystemTrasher.reachedUnderTests - trash
            if trashed > 0 {
                testCase?.record(XCTIssue(type: .assertionFailure, compactDescription: "the real Trash was asked \(trashed) times"))
            }
            let listed = SystemApps.reachedUnderTests - apps
            if listed > 0 {
                testCase?.record(
                    XCTIssue(type: .assertionFailure, compactDescription: "the real app registry was reached \(listed) times"))
            }
            let viewed = SystemFileViewer.reachedUnderTests - viewer
            if viewed > 0 {
                testCase?.record(
                    XCTIssue(type: .assertionFailure, compactDescription: "the real NSFileViewer was reached \(viewed) times"))
            }
            let shown = Ejector.systemDialogsUnderTests - dialogs
            if shown > 0 {
                testCase?.record(
                    XCTIssue(type: .assertionFailure, compactDescription: "a real unmount allowed the system's dialogs \(shown) times"))
            }
        }
    }
}
