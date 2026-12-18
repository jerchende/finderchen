import Darwin
import Foundation

/// The only way finderchen renames or moves within one volume. It never overwrites, on any file system.
public enum FileMover {
    /// Moves `source` to `target` and fails with `.taken` if `target` exists. Symlinks are moved as links.
    /// Across volumes it fails with `.other(EXDEV)`; the caller copies instead. URL paths are always in
    /// decomposed Unicode form, so the new name is stored decomposed; use the path form to keep a name's bytes.
    public static func move(_ source: URL, to target: URL, file: StaticString = #fileID, line: UInt = #line) throws {
        try move(source.path, to: target.path, naming: source, target, retry: nil, file: file, line: line)
    }

    /// Like the URL form, but the new name is stored with exactly the bytes of `targetPath`.
    public static func move(
        path sourcePath: String, to targetPath: String, file: StaticString = #fileID, line: UInt = #line
    ) throws {
        try move(
            sourcePath, to: targetPath, naming: URL(fileURLWithPath: sourcePath), URL(fileURLWithPath: targetPath),
            retry: nil, file: file, line: line)
    }

    /// The final rename of our own partial onto its free name: a refusal that may pass is tried again through
    /// `retry` (R46). Only the exclusive rename is repeated, never the fallback without `RENAME_EXCL`, and not
    /// where a lock flag is the reason.
    static func moveOwnPartial(
        path sourcePath: String, to targetPath: String, retry: OwnStepRetry, file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        try move(
            sourcePath, to: targetPath, naming: URL(fileURLWithPath: sourcePath), URL(fileURLWithPath: targetPath),
            retry: retry, file: file, line: line)
    }

    private static func move(
        _ from: String, to: String, naming source: URL, _ target: URL, retry: OwnStepRetry?, file: StaticString,
        line: UInt
    ) throws {
        // A C string ends at the first zero byte: such a name would reach the kernel cut short.
        guard !from.utf8.contains(0), !to.utf8.contains(0) else { throw FileFailure(url: source, reason: .invalidName) }
        let exclusive = { renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno }
        var result: Int32
        if let retry {
            result = try retry.run(
                "rename of a partial", path: from, canPass: { _ in
                    !isLockedOrInLockedFolder(source) && !isLockedOrInLockedFolder(target, itself: false)
                },
                exclusive)
        } else {
            result = exclusive()
        }
        if result == ENOTSUP { result = try moveWithoutExclusiveRename(from, to, source: source) }
        if result != 0 { throw failure(code: result, source: source, target: target, file: file, line: line) }
    }

    /// For file systems without `RENAME_EXCL` (ExFAT, FAT32). Only a free name, or the very same file under a
    /// name that differs in case or Unicode form, may be renamed. Small race window: nothing better exists there.
    private static func moveWithoutExclusiveRename(
        _ from: String, _ to: String, source: URL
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

    private static func failure(
        code: Int32, source: URL, target: URL, file: StaticString, line: UInt
    ) -> FileFailure {
        if code == EPERM || code == EACCES, isLockedOrInLockedFolder(source) || isLockedOrInLockedFolder(target, itself: false) {
            return FileFailure(url: source, reason: .locked)
        }
        // The message names the item that is in the way, which is the target.
        if code == EEXIST { return FileFailure(url: target, reason: .taken) }
        if code == EINVAL, isInside(target, folder: source) { return FileFailure(url: source, reason: .intoItself) }
        return FileFailure(url: source, errno: code, file: file, line: line)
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
