import Darwin
import Foundation

/// The only way finderchen renames or moves within one volume. It never overwrites, on any file system.
public enum FileMover {
    /// Moves `source` to `target` and fails with `.taken` if `target` exists. Symlinks are moved as links.
    /// Across volumes it fails with `.other(EXDEV)`; the caller copies instead.
    public static func move(_ source: URL, to target: URL) throws {
        let result = try withPaths(source, target) { from, to -> Int32 in
            if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
            let code = errno
            if code == ENOTSUP { return try moveWithoutExclusiveRename(from, to, source: source) }
            return code
        }
        if result != 0 { throw failure(code: result, source: source, target: target) }
    }

    /// For file systems without `RENAME_EXCL` (ExFAT, FAT32). Only a free name, or the very same file under a
    /// name that differs in case or Unicode form, may be renamed. Small race window: nothing better exists there.
    private static func moveWithoutExclusiveRename(
        _ from: UnsafePointer<CChar>, _ to: UnsafePointer<CChar>, source: URL
    ) throws -> Int32 {
        var targetInfo = stat()
        if lstat(to, &targetInfo) == 0 {
            var sourceInfo = stat()
            guard lstat(from, &sourceInfo) == 0 else { return errno }
            guard sourceInfo.st_dev == targetInfo.st_dev, sourceInfo.st_ino == targetInfo.st_ino else { return EEXIST }
        } else if errno != ENOENT {
            return errno
        }
        return rename(from, to) == 0 ? 0 : errno
    }

    private static func withPaths<T>(_ source: URL, _ target: URL, _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>) throws -> T) throws -> T {
        try source.withUnsafeFileSystemRepresentation { from in
            try target.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { throw FileFailure(url: source, reason: .invalidName) }
                return try body(from, to)
            }
        }
    }

    private static func failure(code: Int32, source: URL, target: URL) -> FileFailure {
        if code == EPERM || code == EACCES, isLockedOrInLockedFolder(source) || isLockedOrInLockedFolder(target, itself: false) {
            return FileFailure(url: source, reason: .locked)
        }
        // The message names the item that is in the way, which is the target.
        if code == EEXIST { return FileFailure(url: target, reason: .taken) }
        if code == EINVAL, isInside(target, folder: source) { return FileFailure(url: source, reason: .intoItself) }
        return FileFailure(url: source, errno: code)
    }

    /// `rename` answers EINVAL when a folder would end up inside itself.
    private static func isInside(_ url: URL, folder: URL) -> Bool {
        let base = folder.standardizedFileURL.pathComponents
        let other = url.standardizedFileURL.pathComponents
        return other.count > base.count && Array(other.prefix(base.count)) == base
    }

    /// Whether the item (when `itself`) or the folder around it carries an immutable flag. Shared with the Trash.
    static func isLockedOrInLockedFolder(_ url: URL, itself: Bool = true) -> Bool {
        (itself && isLocked(url)) || isLocked(url.deletingLastPathComponent())
    }

    /// Whether the item itself (not a link's target) carries an immutable flag.
    static func isLocked(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_flags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)) != 0
    }
}
