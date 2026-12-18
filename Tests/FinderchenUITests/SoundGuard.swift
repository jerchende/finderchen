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

    /// What a test did wrong, in words: nothing when no real sound was asked for.
    static func issues(beeps: Int, effects: Int) -> [String] {
        var issues: [String] = []
        if beeps > 0 { issues.append("the alert sound was asked for \(beeps) times") }
        if effects > 0 { issues.append("a delete sound was asked for \(effects) times without the test expecting it") }
        return issues
    }

    /// Checked in a teardown block of the test itself: after it has finished, nothing can be recorded on it.
    func testCaseWillStart(_ testCase: XCTestCase) {
        let (beepsBefore, effectsBefore) = MainActor.assumeIsolated { (Sound.reachedUnderTests, Sound.reachedEffectsUnderTests) }
        testCase.addTeardownBlock { @MainActor [weak testCase] in
            let issues = Self.issues(
                beeps: Sound.reachedUnderTests - beepsBefore, effects: Sound.reachedEffectsUnderTests - effectsBefore)
            for issue in issues {
                testCase?.record(XCTIssue(type: .assertionFailure, compactDescription: issue))
            }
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

/// Effects (the Finder's sounds for deleting) a test expects, collected at the app's one place for sounds instead of
/// the real one; put back when the test ends. An effect a test did not expect reaches the real one and fails it.
@MainActor
final class ExpectedEffects {
    private(set) var played: [Sound.Effect] = []

    init(_ testCase: XCTestCase) {
        SoundGuard.install()
        let saved = Sound.playEffect
        // Held by the seam until the teardown puts the saved sound back.
        Sound.playEffect = { self.played.append($0) }
        testCase.addTeardownBlock { @MainActor in Sound.playEffect = saved }
    }
}
