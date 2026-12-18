import AppKit
import XCTest
@testable import FinderchenUI

/// No test may make a sound: a real beep or an effect asked for during a test fails that test at once, on the test
/// that is running (`Sound.onReachUnderTests`), however early in the run the guard was installed: it does not depend
/// on having seen the test start. The sound itself never plays under XCTest (`Sound`); this makes the place that
/// asked for it visible. Installed with the first throwaway folder or services of the bundle, like `TestFolders`,
/// by `ExpectedEffects` and by `SoundTests`; a reach before that stops the app (`Sound`).
enum SoundGuard {
    @MainActor private static var installed = false

    static func install() {
        func set() {
            MainActor.assumeIsolated {
                guard !installed else { return }
                installed = true
                Sound.onReachUnderTests = { XCTFail(message(for: $0)) }
            }
        }
        if Thread.isMainThread { set() } else { DispatchQueue.main.sync(execute: set) }
    }

    /// What a test did wrong, in words.
    static func message(for reach: Sound.Reach) -> String {
        switch reach {
        case .beep: "the alert sound was asked for"
        case let .effect(effect): "the sound \"\(effect.fileName)\" was asked for without the test expecting it"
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
/// the real one; put back when the test ends. With `expecting`, the test fails at its end unless exactly these were
/// played, in this order. An effect a test did not expect with `ExpectedEffects` reaches the real one and fails it.
@MainActor
final class ExpectedEffects {
    private(set) var played: [Sound.Effect] = []

    init(_ testCase: XCTestCase, expecting: [Sound.Effect]? = nil) {
        SoundGuard.install()
        let saved = Sound.playEffect
        // Held by the seam until the teardown puts the saved sound back.
        Sound.playEffect = { self.played.append($0) }
        testCase.addTeardownBlock { @MainActor [weak testCase] in
            Sound.playEffect = saved
            if let expecting, self.played != expecting {
                testCase?.record(
                    XCTIssue(type: .assertionFailure, compactDescription: "effects played \(self.played), expected \(expecting)"))
            }
        }
    }
}
