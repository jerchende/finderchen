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
        do {
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            return (result as URL?) ?? url
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain, error.code == NSFeatureUnsupportedError {
                throw FileFailure(url: url, reason: .noTrash)
            }
            if let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError), posix.domain == NSPOSIXErrorDomain {
                throw FileFailure(url: url, errno: Int32(posix.code))
            }
            switch error.code {
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError: throw FileFailure(url: url, reason: .gone)
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: throw FileFailure(url: url, reason: .noPermission)
            case NSFileWriteOutOfSpaceError: throw FileFailure(url: url, reason: .volumeFull)
            default: throw FileFailure(url: url, reason: .other(0))
            }
        }
    }
}
