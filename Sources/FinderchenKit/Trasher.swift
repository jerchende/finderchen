import Foundation

/// Moves an item to the Trash. A protocol so tests never touch the user's Trash.
public protocol Trasher: Sendable {
    /// Returns where the item landed in the Trash.
    func trash(_ url: URL) throws -> URL
}

/// The real Trash. No automatic test calls it.
public struct SystemTrasher: Trasher {
    public init() {}

    public func trash(_ url: URL) throws -> URL {
        var result: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        } catch let error as NSError {
            throw SystemTrasher.failure(for: error, url: url)
        }
        if let place = result as URL? { return place }
        // The system did not say where the item went. Returning `url` would make undo trash or restore the
        // wrong thing, so this is an error either way: `.other(0)` means "outcome unknown". A caller that needs
        // to know whether the item moved can look at `url`.
        throw FileFailure(url: url, reason: .other(0))
    }

    /// Translates the errors of `trashItem`. Static and internal so tests can feed made-up errors.
    static func failure(for error: NSError, url: URL) -> FileFailure {
        if error.domain == NSCocoaErrorDomain, error.code == NSFeatureUnsupportedError {
            return FileFailure(url: url, reason: .noTrash)
        }
        let reason: FileFailure.Reason
        if let posix = error.userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain {
            let code = Int32(clamping: posix.code)
            if code == EPERM || code == EACCES, FileMover.isLockedOrInLockedFolder(url) {
                return FileFailure(url: url, reason: .locked)
            }
            return FileFailure(url: url, errno: code)
        }
        switch error.code {
        case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return FileFailure(url: url, reason: .gone)
        case NSFileWriteOutOfSpaceError: return FileFailure(url: url, reason: .volumeFull)
        case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: reason = .noPermission
        default: reason = .other(Int32(clamping: error.code))
        }
        if FileMover.isLockedOrInLockedFolder(url) { return FileFailure(url: url, reason: .locked) }
        return FileFailure(url: url, reason: reason)
    }
}
