import AppKit
import AudioToolbox
import FinderchenKit

/// The one place where finderchen makes a sound: every beep of the app goes through `beep()`, also the one AppKit
/// gives for a key that nothing takes (the windows hand it here); the two sounds of the Finder for deleting go
/// through `effect(_:)`. Under XCTest the real sound is never played; reaching it counts in `reachedUnderTests` and
/// `reachedEffectsUnderTests` and is told to `onReachUnderTests`, which fails the running test.
@MainActor
enum Sound {
    /// The system's sounds for what a job did to files, as the Finder plays them.
    enum Effect: CaseIterable {
        case movedToTrash
        case deleted

        /// Under the system's sounds folder, in `finder`.
        var fileName: String {
            switch self {
            case .movedToTrash: "move to trash.aif"
            case .deleted: "empty trash.aif"
            }
        }
    }

    /// What a beep does; a test may count here instead.
    static var play: () -> Void = { playReal() }
    /// What an effect does; a test may count here instead.
    static var playEffect: (Effect) -> Void = { playRealEffect($0) }
    /// How often the real sound was asked for under XCTest, where it stays silent.
    private(set) static var reachedUnderTests = 0
    /// The same for the effects, each one by kind.
    private(set) static var reachedEffectsUnderTests: [Effect] = []

    /// What reached the real sound under XCTest.
    enum Reach {
        case beep
        case effect(Effect)
    }

    /// Told at once, on the running test, when the real sound is asked for under XCTest: set by the test bundle's
    /// guard. Without one the app stops, so that no sound can go unnoticed because a guard came too late.
    static var onReachUnderTests: ((Reach) -> Void)?

    private static func reachedUnderXCTest(_ reach: Reach) {
        guard let onReachUnderTests else { fatalError("the real sound was asked for under XCTest and no guard is installed: \(reach)") }
        onReachUnderTests(reach)
    }

    static let isUnderTests = NSClassFromString("XCTestCase") != nil

    static func beep() { play() }

    static func effect(_ effect: Effect) { playEffect(effect) }

    /// What the end of a job the user started to trash items sounds like, one sound per job: "empty trash" when
    /// something was deleted for good after the question (it marks what cannot be taken back, also when other items
    /// were trashed in the same job), else "move to trash" when our own Trash call took something. What only the
    /// Finder trashed (it plays its own), a job that did nothing, a cancel before the first item: silence.
    static func effect(afterTrashJob outcome: OperationOutcome) -> Effect? {
        if !outcome.deletedForGood.isEmpty { return .deleted }
        if !outcome.trashed.isEmpty { return .movedToTrash }
        return nil
    }

    private static func playReal() {
        guard !isUnderTests else {
            reachedUnderTests += 1
            reachedUnderXCTest(.beep)
            return
        }
        NSSound.beep()
    }

    /// The system sound ids, made on first use; `nil` after a failure, which stays silence.
    private static var soundIDs: [Effect: SystemSoundID?] = [:]

    private static func playRealEffect(_ effect: Effect) {
        guard !isUnderTests else {
            reachedEffectsUnderTests.append(effect)
            reachedUnderXCTest(.effect(effect))
            return
        }
        let id: SystemSoundID?
        if let known = soundIDs[effect] {
            id = known
        } else {
            id = makeSoundID(for: effect)
            soundIDs[effect] = .some(id)
        }
        guard let id else { return }
        AudioServicesPlaySystemSoundWithCompletion(id, nil)
    }

    /// A user-interface sound: silent when the user turned the interface sound effects off, at their volume.
    private static func makeSoundID(for effect: Effect) -> SystemSoundID? {
        let url = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/finder")
            .appendingPathComponent(effect.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var id: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &id) == kAudioServicesNoError else { return nil }
        var isUISound: UInt32 = 1
        let status = AudioServicesSetProperty(
            kAudioServicesPropertyIsUISound, UInt32(MemoryLayout<SystemSoundID>.size), &id,
            UInt32(MemoryLayout<UInt32>.size), &isUISound)
        guard status == kAudioServicesNoError else {
            // Not known to be silent when the user wants it: better no sound.
            AudioServicesDisposeSystemSoundID(id)
            return nil
        }
        return id
    }
}
