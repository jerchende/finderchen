import Foundation

/// A file operation that did not happen, with the reason in terms the UI can explain.
public struct FileFailure: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case taken, gone, noPermission, locked, readOnlyVolume, volumeFull, tooLargeForVolume
        case nameTooLong, invalidName, intoItself, containsSource, changed, noTrash, unsupportedKind
        /// The place lies on a volume that is being ejected; the volume's name.
        case ejecting(String)
        case other(Int32)
    }

    public var url: URL
    public var reason: Reason

    public init(url: URL, reason: Reason) {
        self.url = url
        self.reason = reason
    }

    /// Maps a POSIX error code; anything unknown is kept as `.other`.
    public init(url: URL, errno code: Int32) {
        self.url = url
        switch code {
        case EEXIST, ENOTEMPTY: reason = .taken
        case ENOENT: reason = .gone
        case EACCES, EPERM: reason = .noPermission
        case EROFS: reason = .readOnlyVolume
        case ENOSPC, EDQUOT: reason = .volumeFull
        case EFBIG: reason = .tooLargeForVolume
        case ENAMETOOLONG: reason = .nameTooLong
        case EINVAL, EILSEQ: reason = .invalidName
        default: reason = .other(code)
        }
    }
}
