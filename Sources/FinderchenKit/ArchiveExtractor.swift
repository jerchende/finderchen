import Darwin
import Foundation

/// Writes the items of an `ArchivePlan` into a fresh folder of ours. Everything is reached from the folder's
/// descriptor, name by name, no link is ever followed, and everything is created exclusively: whatever the archive
/// says and other programs do meanwhile, nothing that is there already is written to.
///
/// One limit: a folder cannot be created and opened in one step. A program of the same user that puts another
/// folder, also his and `0700`, in the place of ours between the two would get the files meant for ours, and its
/// rights and date changed. On volumes that do not keep owner, rights and inode numbers any folder would do.
struct ArchiveExtractor {
    let control: OperationControl
    let onBytes: (Int64) -> Void
    /// Tests only: runs after each item was created, before the next.
    let afterItem: (@Sendable () -> Void)?
    /// Tests only: runs right after each `mkdirat`, to stage a race.
    var afterMkdir: (@Sendable () -> Void)?
    /// Tests only: instead of `symlinkat`, to stage a volume that cannot make links.
    var makeLink: @Sendable (UnsafePointer<CChar>, Int32, UnsafePointer<CChar>) -> Int32 = { symlinkat($0, $1, $2) }

    /// The volume cannot make links (`ENOTSUP` from `symlinkat`); `path` is the entry in the archive.
    struct LinkNotStorable: Error {
        let path: String
    }

    /// `onBytes` gets increments of written data; they add up to the plan's `totalBytes`.
    init(control: OperationControl, onBytes: @escaping (Int64) -> Void, afterItem: (@Sendable () -> Void)? = nil) {
        self.control = control
        self.onBytes = onBytes
        self.afterItem = afterItem
    }

    /// `archive`: the archive the plan was made of. `folder`: our fresh, empty folder, made with `0700`; neither is
    /// closed.
    /// `quarantine`: the archive's `com.apple.quarantine`, put on every file and folder (not on links, which run
    /// nothing, and not on `folder` itself).
    ///
    /// Throws `ZipDamage` for data that does not unpack, `POSIXError` when a step fails and `Cancelled`. When an item
    /// could not be made under its name, the error has the item's path in the archive as `NSFilePathErrorKey`. On a
    /// throw `folder` holds what was made until then; removing it is the caller's job. Folders there are `0700`, or
    /// have the archive's rights when they were finished already, always with `u+rwx`: each can be listed and emptied.
    func extract(_ plan: ArchivePlan, archive: Int32, into folder: Int32, quarantine: Data?) throws {
        try checkReach(of: plan, from: folder)
        let needsUsualMode = plan.items.contains { $0.entry == nil || $0.entry?.kind == .folder && $0.entry?.mode == nil }
        let run = ExtractRun(
            self, archive: archive, root: folder, quarantine: quarantine,
            usualFolderMode: needsUsualMode ? try FileChecks.usualFolderMode(in: folder) : 0o700)
        // Links last: while files are written, the tree holds none.
        for item in plan.items where item.entry?.kind != .link { try run.create(item) }
        for item in plan.items where item.entry?.kind == .link { try run.create(item) }
        // Inside before outside, after everything is in: creating an item changes its folder's date.
        for item in plan.items.reversed() where (item.entry?.kind ?? .folder) == .folder { try run.finishFolder(item) }
    }

    /// Descriptors would reach deeper than the system's paths do, but nobody could open, copy or delete what lies
    /// there: not the user, and not our own cleaning up. So such an archive fails before anything is written.
    private func checkReach(of plan: ArchivePlan, from folder: Int32) throws {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let base = fcntl(folder, F_GETPATH, &buffer) == 0 ? strlen(buffer) : 0
        for item in plan.items {
            guard !item.components.isEmpty, item.components.allSatisfy(ArchivePlan.isSafe) else {
                throw POSIXError(.EINVAL)  // no plan of `ArchivePlan.make`
            }
            let length = item.components.reduce(base) { $0 + 1 + $1.utf8.count }
            guard length < Int(PATH_MAX) else { throw POSIXError(.ENAMETOOLONG, of: item) }
        }
    }
}

extension POSIXError {
    fileprivate init(_ code: POSIXErrorCode, of item: ArchivePlan.Item) {
        self.init(code, userInfo: [NSFilePathErrorKey: item.components.joined(separator: "/")])
    }
}

/// An item could not be made under its name; every later step of an item fails with a plain `POSIXError`.
private struct NameRefused: Error {
    let code: POSIXErrorCode
    var isLink = false
}

/// One call of `extract`. Besides the caller's descriptors it holds at most `maxOpen` folders on the way to the one
/// last used, and the item being made or the next folder on the way down, however deep the archive goes.
private final class ExtractRun {
    /// A folder made here, by the number of its parent and its name.
    private struct FolderKey: Hashable {
        let parent: Int
        let name: String
    }

    private struct MadeFolder {
        let number: Int
        /// `nil` where the volume's inode numbers do not last (ExFAT).
        let identity: Identity?
    }

    private struct OpenFolder {
        let path: ArraySlice<String>
        let number: Int
        let fd: Int32
    }

    private let extractor: ArchiveExtractor
    private let archive: Int32
    private let root: Int32
    private let quarantine: Data?
    private let keepsIdentities: Bool
    private let keepsOwnerAndMode: Bool
    private let usualFolderMode: mode_t
    private var made: [FolderKey: MadeFolder] = [:]
    /// The deepest folders on the way to the one last used, each inside the one before.
    private var open: [OpenFolder] = []
    /// Enough that real archives never open a folder twice in a row, and that a hostile chain of hundreds of
    /// folders is not walked from the top again for each of them.
    private static let maxOpen = 32

    init(_ extractor: ArchiveExtractor, archive: Int32, root: Int32, quarantine: Data?, usualFolderMode: mode_t) {
        self.extractor = extractor
        self.archive = archive
        self.root = root
        self.quarantine = quarantine
        self.usualFolderMode = usualFolderMode
        keepsIdentities = Self.keepsIdentities(root)
        // The root was made with `0700` like every folder here. Where it shows another owner or other rights (a
        // server or volume that makes them up), so would ours, and neither says whose a folder is.
        var info = stat()
        keepsOwnerAndMode = fstat(root, &info) == 0 && Self.isOwnAndPrivate(info)
    }

    deinit { open.forEach { close($0.fd) } }

    func create(_ item: ArchivePlan.Item) throws {
        try extractor.control.checkpoint()
        let parent = try folder(item.components.dropLast())
        guard let name = item.components.last else { throw POSIXError(.EINVAL) }  // checked by `checkReach`
        do {
            switch item.entry {
            case let entry? where entry.kind == .file: try createFile(entry, name, in: parent.fd)
            case let entry? where entry.kind == .link: try createLink(entry, name, in: parent.fd)
            default: try createFolder(name, in: parent)
            }
        } catch let refused as NameRefused {
            // Only that call and that code: the volume has no links, which is the fault of this archive.
            if refused.isLink, refused.code == .ENOTSUP { throw ArchiveExtractor.LinkNotStorable(path: item.components.joined(separator: "/")) }
            throw POSIXError(refused.code, of: item)
        }
        extractor.afterItem?()
    }

    // MARK: - Files and links

    /// Quarantined before it has content, and executable only after that: no program can start it unchecked.
    private func createFile(_ entry: ZipEntry, _ name: String, in parent: Int32) throws {
        // Without rights of its own the kernel applies the umask to the usual ones.
        let fd = openat(
            parent, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, entry.mode == nil ? 0o666 : 0o600)
        guard fd >= 0 else { throw NameRefused(code: failure().code) }
        var isOpen = true
        defer { if isOpen { close(fd) } }
        try setQuarantine(fd)
        try ZipData.extract(entry, from: archive, to: fd, control: extractor.control, onBytes: extractor.onBytes)
        if let mode = entry.mode, fchmod(fd, mode_t(mode & 0o777)) != 0 { throw failure() }
        var times = Self.times(entry.modified)
        guard futimens(fd, &times) == 0 else { throw failure() }
        isOpen = false
        guard close(fd) == 0 else { throw failure() }  // network volumes report a failed write only here
    }

    /// The link with exactly the archive's text, wherever that leads: nothing here ever looks.
    private func createLink(_ entry: ZipEntry, _ name: String, in parent: Int32) throws {
        let text = try ZipData.contents(of: entry, from: archive, limit: ArchivePlan.maxLinkLength)
        guard !text.isEmpty, !text.contains(0) else { throw ZipDamage.badData }
        let target = text.map { CChar(bitPattern: $0) } + [0]
        guard extractor.makeLink(target, parent, name) == 0 else { throw NameRefused(code: failure().code, isLink: true) }
        extractor.onBytes(Int64(text.count))
        // Not every volume can date a link itself. Nobody misses that date, so it never fails a whole archive.
        var times = Self.times(entry.modified)
        utimensat(parent, name, &times, AT_SYMLINK_NOFOLLOW)
    }

    // MARK: - Folders

    /// `0700` until everything is in it.
    private func createFolder(_ name: String, in parent: OpenFolder) throws {
        guard mkdirat(parent.fd, name, 0o700) == 0 else { throw NameRefused(code: failure().code) }
        extractor.afterMkdir?()
        let fd = try openFolder(name, in: parent.fd)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure() }
        // Not the folder just made: someone put another one there before it was open.
        if keepsOwnerAndMode, !Self.isOwnAndPrivate(info) { throw POSIXError(.ESTALE) }
        try setQuarantine(fd)
        made[FolderKey(parent: parent.number, name: name)] = MadeFolder(
            number: made.count + 1, identity: keepsIdentities ? Identity(info) : nil)
    }

    private static func isOwnAndPrivate(_ info: stat) -> Bool {
        info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700
    }

    /// Rights and date of a folder whose contents are complete. It stays usable for its owner, so that its own
    /// folders could be finished before and the whole can be moved or removed after.
    func finishFolder(_ item: ArchivePlan.Item) throws {
        try extractor.control.checkpoint()
        guard let name = item.components.last else { throw POSIXError(.EINVAL) }  // checked by `checkReach`
        let parent = try folder(item.components.dropLast())
        let (fd, _) = try openMade(name, in: parent.fd, number: parent.number)
        defer { close(fd) }
        let mode = item.entry?.mode.map { mode_t($0) } ?? usualFolderMode
        guard fchmod(fd, mode & 0o777 | 0o700) == 0 else { throw failure() }
        guard let entry = item.entry else { return }
        var times = Self.times(entry.modified)
        guard futimens(fd, &times) == 0 else { throw failure() }
    }

    /// The folder at `path`, open until the next call. Goes down from the deepest open folder on the way to it.
    private func folder(_ path: ArraySlice<String>) throws -> OpenFolder {
        let shared = zip(open.last?.path ?? [], path).prefix { sameBytes($0, $1) }.count
        while let last = open.last, last.path.count > shared {
            close(last.fd)
            open.removeLast()
        }
        var folder = open.last ?? OpenFolder(path: [], number: 0, fd: root)
        while folder.path.count < path.count {
            let depth = folder.path.count
            let next = try openMade(path[path.startIndex + depth], in: folder.fd, number: folder.number)
            folder = OpenFolder(path: path.prefix(depth + 1), number: next.number, fd: next.fd)
            open.append(folder)
            if open.count > Self.maxOpen { close(open.removeFirst().fd) }
        }
        return folder
    }

    /// Opens a folder this run made. Another folder or a link in its place was put there by someone else.
    private func openMade(_ name: String, in parent: Int32, number: Int) throws -> (fd: Int32, number: Int) {
        guard let expected = made[FolderKey(parent: number, name: name)] else { throw POSIXError(.ENOENT) }
        let fd = try openFolder(name, in: parent)
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = failure()
            close(fd)
            throw error
        }
        if let identity = expected.identity, identity != Identity(info) {
            close(fd)
            throw POSIXError(.ESTALE)
        }
        return (fd, expected.number)
    }

    private func openFolder(_ name: String, in parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        return fd
    }

    // MARK: - Metadata

    /// A volume that cannot keep it gets nothing: without it Gatekeeper would not look at the programs.
    private func setQuarantine(_ fd: Int32) throws {
        guard let quarantine else { return }
        let status = quarantine.withUnsafeBytes { fsetxattr(fd, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) }
        guard status == 0 else { throw failure() }
    }

    /// The access date stays the time of unpacking.
    private static func times(_ modified: Date) -> [timespec] {
        [
            timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
            timespec(tv_sec: time_t(modified.timeIntervalSince1970.rounded(.down)), tv_nsec: 0),
        ]
    }

    /// Whether inode numbers stay with their items. ExFAT makes them up from where the data lies.
    private static func keepsIdentities(_ fd: Int32) -> Bool {
        guard let volume = FileChecks.capabilities(fd) else { return false }
        return volume.valid.0 & volume.capabilities.0 & UInt32(VOL_CAP_FMT_PERSISTENTOBJECTIDS) != 0
    }

    private func failure(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
