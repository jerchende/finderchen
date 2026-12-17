import Darwin

/// Whether finderchen has Full Disk Access. The system's own protected file is opened for reading
/// and closed again at once; not a byte is read.
enum DiskAccess {
    static let probePath = "/Library/Application Support/com.apple.TCC/TCC.db"

    /// Blocking: call it off the main thread.
    static func isGranted() -> Bool {
        isGranted(probing: probePath)
    }

    static func isGranted(probing path: String) -> Bool {
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        if descriptor >= 0 {
            Darwin.close(descriptor)
            return true
        }
        return verdict(forError: errno)
    }

    /// Only "not permitted" and "access denied" mean the access is missing; any other error counts
    /// as granted, so nobody is bothered without a reason.
    static func verdict(forError code: Int32) -> Bool {
        code != EPERM && code != EACCES
    }
}
