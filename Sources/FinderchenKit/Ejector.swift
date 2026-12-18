import AppKit
import Darwin
import Foundation

/// Why a volume could not be ejected.
public struct EjectError: Error, Equatable {
    public enum Reason: Equatable {
        /// The volume is not allowed to be ejected (startup volume, internal drive, unknown device).
        case notEjectable
        /// The volume at that path is no longer the one the user chose.
        case volumeChanged
        /// The system tried and refused, for example because a program uses the volume.
        case systemRefused
    }

    public let volumeName: String
    public let reason: Reason
    /// Display names of the programs that block the eject; empty when the system names none.
    public let blockers: [String]
    /// The message of the underlying system error, if there was one.
    public let systemMessage: String?

    public init(volumeName: String, reason: Reason, blockers: [String] = [], systemMessage: String? = nil) {
        self.volumeName = volumeName
        self.reason = reason
        self.blockers = blockers
        self.systemMessage = systemMessage
    }
}

public enum Ejector {
    /// Unmounts `volume` (and ejects its disk unless it is a network volume). Never forces the unmount.
    /// Looks the volume up again right before unmounting and refuses when it is no longer the same volume.
    /// `systemDialogs` false keeps the system's own dialog for a refused unmount off the screen; tests always pass
    /// it, the app keeps the dialog (it offers "Sofort auswerfen", which finderchen does not).
    public static func eject(_ volume: Volume, systemDialogs: Bool = true) async throws {
        try await eject(
            volume, systemDialogs: systemDialogs, resolve: { Volumes.volume(at: $0, startupDeviceID: $1) },
            startupDevice: { Volumes.startupDeviceID() }, unmount: unmount)
    }

    /// The testable core: `resolve`, `startupDevice` and `unmount` are injected so tests never unmount anything.
    static func eject(
        _ volume: Volume, systemDialogs: Bool = true,
        resolve: @escaping @Sendable (URL, String?) -> Volume?,
        startupDevice: @escaping @Sendable () -> String?,
        unmount: (URL, FileManager.UnmountOptions) async throws -> Void
    ) async throws {
        guard volume.isEjectable else { throw EjectError(volumeName: volume.name, reason: .notEjectable) }
        let url = volume.url
        // Fresh lookup off the caller's thread; mount paths are reused, so the stale value proves nothing.
        let fresh = await Task.detached { resolve(url, startupDevice()) }.value
        guard let fresh else { throw EjectError(volumeName: volume.name, reason: .volumeChanged) }
        guard fresh.isEjectable else { throw EjectError(volumeName: volume.name, reason: .notEjectable) }
        guard sameVolume(volume, fresh) else { throw EjectError(volumeName: volume.name, reason: .volumeChanged) }
        var options: FileManager.UnmountOptions = fresh.isNetwork ? [] : [.allPartitionsAndEjectDisk]
        if !systemDialogs { options.insert(.withoutUI) }
        do {
            try await unmount(fresh.url, options)
        } catch {
            throw makeError(error as NSError, volumeName: volume.name)
        }
    }

    /// With an identity on both sides it must match; otherwise everything that is known must be equal.
    private static func sameVolume(_ old: Volume, _ fresh: Volume) -> Bool {
        guard old.url == fresh.url, old.isNetwork == fresh.isNetwork, old.deviceID == fresh.deviceID else {
            return false
        }
        if let a = old.identity, let b = fresh.identity { return a == b }
        return old.identity == fresh.identity && old.name == fresh.name
    }

    private static func unmount(_ url: URL, _ options: FileManager.UnmountOptions) async throws {
        let options = realOptions(options)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            FileManager.default.unmountVolume(at: url, options: options) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    private static let isUnderTests = NSClassFromString("XCTestCase") != nil
    private static let dialogs = ReachCounter()
    /// How often a real unmount under XCTest asked for the system's dialogs; it got `.withoutUI` all the same.
    static var systemDialogsUnderTests: Int { dialogs.value }

    /// The options of the real unmount. Under XCTest never with the system's dialogs: they would show on the
    /// user's screen. Such a request is counted, and the test bundles fail the test that made it.
    static func realOptions(_ options: FileManager.UnmountOptions) -> FileManager.UnmountOptions {
        guard isUnderTests, !options.contains(.withoutUI) else { return options }
        dialogs.increment()
        return options.union(.withoutUI)
    }

    static func makeError(_ error: NSError, volumeName: String) -> EjectError {
        var blockers: [String] = []
        if let pid = error.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? Int,
            let name = displayName(forProcess: pid_t(pid))
        {
            blockers.append(name)
        }
        return EjectError(
            volumeName: volumeName, reason: .systemRefused, blockers: blockers, systemMessage: error.localizedDescription)
    }

    /// Running app name first, otherwise the process name.
    static func displayName(forProcess pid: pid_t) -> String? {
        if let name = NSRunningApplication(processIdentifier: pid)?.localizedName, !name.isEmpty { return name }
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let name = String(cString: buffer)
        return name.isEmpty ? nil : name
    }
}
