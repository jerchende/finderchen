import XCTest

@testable import FinderchenKit

/// No test may talk to the real Finder or let the system show its eject dialog: after every test, a request that
/// reached `SystemFinder`, or a real unmount asked for with the system's dialogs, during it fails that test. Neither
/// happens under XCTest (nothing is sent, the unmount gets `.withoutUI`); this makes the place that asked for it
/// visible. Installed with the first throwaway folder of the bundle.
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
        testCase.addTeardownBlock { [weak testCase] in
            let asked = SystemFinder.reachedUnderTests - finder
            if asked > 0 {
                testCase?.record(XCTIssue(type: .assertionFailure, compactDescription: "the real Finder was asked \(asked) times"))
            }
            let shown = Ejector.systemDialogsUnderTests - dialogs
            if shown > 0 {
                testCase?.record(
                    XCTIssue(type: .assertionFailure, compactDescription: "a real unmount allowed the system's dialogs \(shown) times"))
            }
        }
    }
}
