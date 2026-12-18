import XCTest

@testable import FinderchenKit

/// No test may talk to the real Finder: after every test, a request that reached `SystemFinder` during it fails that
/// test. The request itself is never sent under XCTest; this makes the place that asked for it visible. Installed
/// with the first throwaway folder of the bundle and by the tests of `SystemFinder`.
final class FinderGuard: NSObject, XCTestObservation, @unchecked Sendable {
    private static let shared: FinderGuard = {
        let guardian = FinderGuard()
        XCTestObservationCenter.shared.addTestObserver(guardian)
        return guardian
    }()

    static func install() { _ = shared }

    /// Checked in a teardown block of the test itself: after it has finished, nothing can be recorded on it.
    func testCaseWillStart(_ testCase: XCTestCase) {
        let before = SystemFinder.reachedUnderTests
        testCase.addTeardownBlock { [weak testCase] in
            let now = SystemFinder.reachedUnderTests
            guard now > before else { return }
            testCase?.record(XCTIssue(type: .assertionFailure, compactDescription: "the real Finder was asked \(now - before) times"))
        }
    }
}
