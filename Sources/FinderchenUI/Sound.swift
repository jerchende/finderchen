import AppKit
import AudioToolbox
import FinderchenKit

/// The one place where finderchen makes a sound: every beep of the app goes through `beep()`, also the one AppKit
/// gives for a key that nothing takes (the windows hand it here); the two sounds of the Finder for deleting go
/// through `effect(_:)`. Under XCTest the real sound is never played; reaching it counts in `reachedUnderTests` and
/// `reachedEffectsUnderTests`, which the test bundle checks after every test.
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
    /// The same for the effects.
    private(set) static var reachedEffectsUnderTests = 0

    static let isUnderTests = NSClassFromString("XCTestCase") != nil

    static func beep() { play() }

    static func effect(_ effect: Effect) { playEffect(effect) }

    /// What the end of a job the user started to trash items sounds like, once per kind however many items: our own
    /// Trash call put something there, and/or something was deleted for good after the question. What only the
    /// Finder trashed (it plays its own), a job that did nothing, a cancel before the first item: silence.
    static func effects(afterTrashJob outcome: OperationOutcome) -> [Effect] {
        var effects: [Effect] = []
        if !outcome.trashed.isEmpty { effects.append(.movedToTrash) }
        if !outcome.deletedForGood.isEmpty { effects.append(.deleted) }
        return effects
    }

    private static func playReal() {
        guard !isUnderTests else {
            reachedUnderTests += 1
            return
        }
        NSSound.beep()
    }

    /// The system sound ids, made on first use; `nil` after a failure, which stays silence.
    private static var soundIDs: [Effect: SystemSoundID?] = [:]

    private static func playRealEffect(_ effect: Effect) {
        guard !isUnderTests else {
            reachedEffectsUnderTests += 1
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
