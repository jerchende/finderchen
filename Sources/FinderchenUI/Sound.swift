import AppKit

/// The one place where finderchen makes a sound: every beep of the app goes through `beep()`, also the one AppKit
/// gives for a key that nothing takes (the windows hand it here). Under XCTest the real sound is never played;
/// reaching it counts in `reachedUnderTests`, which the test bundle checks after every test.
@MainActor
enum Sound {
    /// What a beep does; a test may count here instead.
    static var play: () -> Void = { playReal() }
    /// How often the real sound was asked for under XCTest, where it stays silent.
    private(set) static var reachedUnderTests = 0

    static let isUnderTests = NSClassFromString("XCTestCase") != nil

    static func beep() { play() }

    private static func playReal() {
        guard !isUnderTests else {
            reachedUnderTests += 1
            return
        }
        NSSound.beep()
    }
}
