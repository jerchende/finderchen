import AppKit
import Darwin
import Foundation

/// Why a volume could not be ejected.
public struct EjectError: Error, Equatable {
    public let volumeName: String
    /// Display names of the programs that block the eject; empty when the system names none.
    public let blockers: [String]
    /// The message of the underlying system error, if there was one.
    public let systemMessage: String?

    public init(volumeName: String, blockers: [String], systemMessage: String? = nil) {
        self.volumeName = volumeName
        self.blockers = blockers
        self.systemMessage = systemMessage
    }
}

public enum Ejector {
    /// Unmounts `volume` (and ejects its disk unless it is a network volume). Never forces the unmount.
    public static func eject(_ volume: Volume) async throws {
        guard volume.isEjectable else {
            throw EjectError(volumeName: volume.name, blockers: [], systemMessage: "Volume is not ejectable")
        }
        let options: FileManager.UnmountOptions = volume.isNetwork ? [] : [.allPartitionsAndEjectDisk]
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            FileManager.default.unmountVolume(at: volume.url, options: options) { error in
                if let error {
                    continuation.resume(throwing: makeError(error as NSError, volumeName: volume.name))
                } else {
                    continuation.resume()
                }
            }
        }
    }

    static func makeError(_ error: NSError, volumeName: String) -> EjectError {
        var blockers: [String] = []
        if let pid = error.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? Int,
            let name = displayName(forProcess: pid_t(pid))
        {
            blockers.append(name)
        }
        return EjectError(volumeName: volumeName, blockers: blockers, systemMessage: error.localizedDescription)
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
