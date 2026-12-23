import Foundation
import os

/// A file operation that did not happen, with the reason in terms the UI can explain.
public struct FileFailure: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case taken, gone, noPermission, locked, readOnlyVolume, volumeFull, tooLargeForVolume
        case nameTooLong, invalidName, intoItself, containsSource, changed, noTrash, unsupportedKind
        /// The target folder of a transfer is not the folder that was checked when the job was made: it was
        /// renamed, replaced or swapped for a link meanwhile.
        case targetChanged
        /// Undo of a move: the folder at the item's old place (`url`) cannot be told to be the one the item came from
        /// (another identity, or none to read): replaced, or brought back as a copy from another volume (R47). The
        /// item stays at `itemAt`.
        case originChanged(itemAt: URL)
        /// `url` is a volume mounted in what was to be deleted for good; its contents never go with it.
        case mountedVolume
        /// The place lies on a volume that is being ejected; the volume's name.
        case ejecting(String)
        case other(Int32)
    }

    public var url: URL
    public var reason: Reason
    /// Set when the old item of a replacement on a volume without Trash waits under this visible name: the
    /// message says where it lies.
    public var heldAs: URL?
    /// With `heldAs`: whether the new item has its place already, so that only deleting the old one is left.
    public var newIsPlaced = true

    public init(url: URL, reason: Reason, heldAs: URL? = nil, newIsPlaced: Bool = true) {
        self.url = url
        self.reason = reason
        self.heldAs = heldAs
        self.newIsPlaced = newIsPlaced
    }

    /// Maps a POSIX error code; anything unknown is kept as `.other`. The step that failed is logged with the
    /// code: the call site from the default arguments.
    public init(url: URL, errno code: Int32, file: StaticString = #fileID, line: UInt = #line) {
        FailureLog.failed(file, line, errno: code, path: url.path)
        self.init(url: url, reason: Reason(errno: code))
    }
}

extension FileFailure.Reason {
    /// Maps a POSIX error code without logging it, for reads whose failure is no failure to the user.
    init(errno code: Int32) {
        switch code {
        case EEXIST, ENOTEMPTY: self = .taken
        case ENOENT: self = .gone
        case EACCES, EPERM: self = .noPermission
        case EROFS: self = .readOnlyVolume
        case ENOSPC, EDQUOT: self = .volumeFull
        case EFBIG: self = .tooLargeForVolume
        case ENAMETOOLONG: self = .nameTooLong
        case EINVAL, EILSEQ: self = .invalidName
        default: self = .other(code)
        }
    }
}

/// The unified log of failed file steps, so that a refusal the user saw can be traced to the call and its code
/// (`log show --predicate 'subsystem == "net.erchen.finderchen"'`). Only failures are logged, never successful
/// work. The path stays private.
enum FailureLog {
    private static let log = Logger(subsystem: "net.erchen.finderchen", category: "FileFailure")

    static func failed(_ file: StaticString, _ line: UInt, errno code: Int32, path: String) {
        log.error("\(file, privacy: .public):\(line, privacy: .public) errno \(code, privacy: .public) \(path, privacy: .private)")
    }

    /// One of our own steps was refused and will be tried again.
    static func refusedTry(_ step: StaticString, errno code: Int32, path: String) {
        log.error("\(step, privacy: .public) refused, trying again: errno \(code, privacy: .public) \(path, privacy: .private)")
    }
}
