import AppKit
import XCTest
@testable import FinderchenUI

/// No test may make a sound: after every test, a real beep asked for during it fails that test. The sound itself
/// never plays under XCTest (`Sound`); this makes the place that asked for it visible. Installed with the first
/// throwaway folder or services of the bundle, like `TestFolders`, and by `SoundTests`.
final class SoundGuard: NSObject, XCTestObservation, @unchecked Sendable {
    private static let shared: SoundGuard = {
        let guardian = SoundGuard()
        XCTestObservationCenter.shared.addTestObserver(guardian)
        return guardian
    }()

    static func install() { _ = shared }

    /// Checked in a teardown block of the test itself: after it has finished, nothing can be recorded on it.
    func testCaseWillStart(_ testCase: XCTestCase) {
        let before = MainActor.assumeIsolated { Sound.reachedUnderTests }
        testCase.addTeardownBlock { @MainActor [weak testCase] in
            let now = Sound.reachedUnderTests
            guard now > before else { return }
            testCase?.record(XCTIssue(type: .assertionFailure, compactDescription: "the alert sound was asked for \(now - before) times"))
        }
    }
}

@MainActor
final class SoundTests: XCTestCase {
    override func setUp() {
        super.setUp()
        SoundGuard.install()
    }

    func testTheRealSoundStaysSilentUnderTestsAndIsCounted() {
        XCTAssertTrue(Sound.isUnderTests)
        let saved = Sound.play
        defer { Sound.play = saved }
        var played = 0
        Sound.play = { played += 1 }
        Sound.beep()
        XCTAssertEqual(played, 1, "every beep goes through the one place")
    }

    func testAKeyNothingTakesBeepsThroughTheOnePlace() throws {
        let saved = Sound.play
        defer { Sound.play = saved }
        var played = 0
        Sound.play = { played += 1 }
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12))
        window.sendEvent(event)
        XCTAssertEqual(played, 1)
    }
}

/// Beeps a test expects, counted at the app's one place for sounds instead of the real one; put back when the
/// test ends.
@MainActor
final class ExpectedBeeps {
    private(set) var count = 0

    init(_ testCase: XCTestCase) {
        let saved = Sound.play
        // Held by the seam until the teardown puts the saved sound back.
        Sound.play = { self.count += 1 }
        testCase.addTeardownBlock { @MainActor in Sound.play = saved }
    }
}
