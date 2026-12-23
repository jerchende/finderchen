import Darwin
import Foundation

/// The user's answer to a failure of one item.
public enum FailureChoice: Sendable {
    case skip, retry, cancel
}

/// One item that was copied completely, with what `lstat` said about its source before copying.
/// A move removes an original only while it still matches this stamp.
public struct CopiedEntry: Equatable, Sendable {
    public let source: URL
    public let stamp: FileStamp
    public let isFolder: Bool
}

public struct CopyResult: Equatable, Sendable {
    /// Everything copied, parents before their children. Skipped items are not in here.
    public var entries: [CopiedEntry]
    /// Items that were skipped; the children of a skipped folder are covered by the folder.
    public var skipped: [URL]
    /// Lock flags of the root that the copy does not carry yet, because they would block renaming it.
    /// The caller sets them after the final rename; 0 when there are none.
    public var rootFlags: UInt32
}

/// Copies one file, link or folder tree. A failing item asks `onFailure` and does not end the rest.
/// Every item is created exclusively, nothing is ever overwritten. Whenever `copy` throws, nothing of the
/// target is left; it only ever deletes what it created itself in this call.
public struct TreeCopier {
    let control: OperationControl
    let onBytes: (Int64) -> Void
    let onFailure: (FileFailure) -> FailureChoice
    /// Off only in tests, to reach the progress of a real copy on one volume.
    var allowsCloning = true
    /// The item the caller planned to copy. Another one at the source path is `.changed`; a retry that still
    /// finds another one throws `SourceChanged`, so it is never copied under an answer given for the first.
    var expectedRoot: Identity?
    /// Tries the `mkdir` of the root again when it may pass (R46). The root is always our own partial.
    var retry: OwnStepRetry?
    /// The item the user knows, named in place of the root target: the root is our partial, whose name means
    /// nothing to the user.
    var shownRoot: URL?
    /// Finds a "._" file already copied that would be lost when its file or folder comes to lie beside it.
    var companions = Companions()
    /// Tests only: runs right before `copyfile` with the target, to stage a race.
    var beforeCopyfile: ((URL) -> Void)?

    /// `onBytes` gets increments of copied file data (regular files only); they add up to the size of what
    /// was copied in the end, so a retried or skipped file may give negative increments.
    public init(
        control: OperationControl, onBytes: @escaping (Int64) -> Void,
        onFailure: @escaping (FileFailure) -> FailureChoice
    ) {
        self.control = control
        self.onBytes = onBytes
        self.onFailure = onFailure
    }

    /// Copies `source` to `target`, which must not exist yet: then it throws `.taken` and touches nothing.
    /// Synchronous, for a background queue. Throws `Cancelled` after a cancel or a `.cancel` answer.
    public func copy(_ source: URL, to target: URL) throws -> CopyResult {
        var info = stat()
        if lstat(target.path, &info) == 0 { throw FileFailure(url: target, reason: .taken) }
        let run = CopyRun(self, root: target)
        do {
            try run.copy(source, to: target)
        } catch is TakenRoot {
            throw FileFailure(url: target, reason: .taken)
        } catch {
            run.removeCreatedRoot()
            throw error
        }
        return run.result
    }
}

/// The root's name got taken after the start: nothing was created, so nothing may be removed.
private struct TakenRoot: Error {}

/// The source is no longer the item the caller planned, also after a retry: the caller looks at it afresh.
struct SourceChanged: Error {}

/// An item by URL, for results and messages, and by path, for the system calls. A URL turns names into their
/// decomposed Unicode form, so paths of children are built from the names as the folder listed them.
private struct Place {
    let url: URL
    let path: String

    init(_ url: URL) {
        self.url = url
        path = url.path
    }

    private init(url: URL, path: String) {
        self.url = url
        self.path = path
    }

    func child(_ name: String) -> Place {
        Place(url: url.appendingPathComponent(name, isDirectory: false), path: path + "/" + name)
    }
}

/// Device and inode of an item this run created, so that only that very item is ever removed.
/// On ExFAT the inode number comes from the item's first cluster: it changes while attributes are written,
/// and a cluster freed by someone else can come back as the same number for another item. There the check
/// narrows the window rather than closing it.
struct Identity: Hashable {
    let device: Int32
    let inode: UInt64

    init(device: Int32, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    init(_ info: stat) {
        self.init(device: info.st_dev, inode: UInt64(info.st_ino))
    }

    /// What is at `path` now, without following a link.
    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }
}

/// Flags that make the kernel refuse a rename.
private let blockingFlags = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)

/// One call of `TreeCopier.copy`. Walks with its own stack, so depth costs no recursion and no open folders.
private final class CopyRun {
    private struct Folder {
        let source: Place
        let target: Place
        let stamp: FileStamp  // when it was listed; a folder replaced since then is not the one copied
        var created: Identity?  // the folder made for the copy; nil only if it could not be looked at
        var names: [String]  // still to copy, last first
        let isRoot: Bool
        let entryCount: Int  // entries and skipped before this folder, to undo it when it is skipped
        let skippedCount: Int
        let bytesBefore: Int64
    }

    private let copier: TreeCopier
    private let root: Place
    private var folders: [Folder] = []
    private var createdRoot: Identity?
    private var bytes: Int64 = 0
    private let progress: FileProgress
    private(set) var result = CopyResult(entries: [], skipped: [], rootFlags: 0)

    init(_ copier: TreeCopier, root: URL) {
        self.copier = copier
        self.root = Place(root)
        progress = FileProgress(control: copier.control)
        progress.report = { [unowned self] amount in report(amount) }
    }

    func copy(_ source: URL, to target: URL) throws {
        try copyItem(Place(source), to: root, isRoot: true)
        while !folders.isEmpty {
            if let name = folders[folders.count - 1].names.popLast() {
                let folder = folders[folders.count - 1]
                try copyItem(folder.source.child(name), to: folder.target.child(name), isRoot: false)
            } else {
                try finishFolder()
            }
        }
    }

    func removeCreatedRoot() {
        if let createdRoot { OwnTree.remove(root.path, created: createdRoot, isOwn: true) }
        createdRoot = nil
    }

    private func report(_ amount: Int64) {
        guard amount != 0 else { return }
        bytes += amount
        copier.onBytes(amount)
    }

    /// Runs `attempt` until it works (true), is skipped (false) or cancelled (throws).
    private func withAnswers(_ attempt: () throws -> Void) throws -> Bool {
        while true {
            try copier.control.checkpoint()
            do {
                try attempt()
                return true
            } catch var failure as FileFailure {
                if let shown = copier.shownRoot, failure.url.path == root.path { failure.url = shown }
                switch copier.onFailure(failure) {
                case .retry: continue
                case .skip: return false
                case .cancel: throw Cancelled()
                }
            }
        }
    }

    private func copyItem(_ source: Place, to target: Place, isRoot: Bool) throws {
        var askedChanged = false
        let done = try withAnswers {
            var info = stat()
            guard lstat(source.path, &info) == 0 else { throw FileFailure(url: source.url, errno: errno) }
            // Checked against the very stat the copy uses, at the start and on every retry.
            if isRoot, let expected = copier.expectedRoot, Identity(info) != expected {
                if askedChanged { throw SourceChanged() }
                askedChanged = true
                throw FileFailure(url: source.url, reason: .changed)
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: try startFolder(source, to: target, info: info, isRoot: isRoot)
            case S_IFREG, S_IFLNK: try copyFile(source, to: target, info: info, isRoot: isRoot)
            default: throw FileFailure(url: source.url, reason: .unsupportedKind)
            }
        }
        if !done { result.skipped.append(source.url) }
    }

    // MARK: - Files and links

    private func copyFile(_ source: Place, to target: Place, info: stat, isRoot: Bool) throws {
        try ensureFree(target, isRoot: isRoot)
        let before = FileStamp(info)
        copier.beforeCopyfile?(target.url)
        progress.start()
        var status = copyfile(source.path, target.path, progress.state, copyfile_flags_t(flags))
        var code = errno
        // Looked at right away when copyfile finished: it created the name exclusively a moment ago, and on
        // ExFAT the number a callback saw may have changed since.
        let created = status == 0 ? Identity(path: target.path) : progress.created
        // A quit at an attribute's start only skips that attribute: copyfile carries on and reports success.
        // A cancel or an error the callback saw is never a finished copy.
        if status == 0, progress.wasCancelled || progress.errorCode != 0 {
            status = -1
            code = progress.wasCancelled ? ECANCELED : progress.errorCode
        }
        if status != 0 {
            // Only a remainder that copyfile showed us as its own destination is removed; when that is
            // unknown it stays, because the name may belong to someone else by now.
            if let created { OwnTree.remove(target.path, created: created, isOwn: true) }
            report(-progress.reported)
            if progress.wasCancelled { throw Cancelled() }
            // After an error we answered with COPYFILE_QUIT, copyfile reports ECANCELED instead of the error.
            if code == ECANCELED, progress.errorCode != 0 { code = progress.errorCode }
            if code == EEXIST { throw isRoot ? TakenRoot() : FileFailure(url: target.url, reason: .taken) as Error }
            throw FileFailure(url: source.url, errno: code)
        }
        if isRoot { createdRoot = created }
        let size = info.st_mode & S_IFMT == S_IFREG ? before.size : 0
        report(size - progress.reported)  // a clone reports nothing on the way

        var after = stat()
        let changed = lstat(source.path, &after) != 0 ? FileFailure(url: source.url, errno: errno)
            : FileStamp(after) != before ? FileFailure(url: source.url, reason: .changed) : nil
        if let failure = changed ?? (isRoot ? unblockRoot(target, source: source) : nil) {
            if let created { OwnTree.remove(target.path, created: created, isOwn: true) }
            if isRoot { createdRoot = nil }
            report(-size)
            throw failure
        }
        result.entries.append(CopiedEntry(source: source.url, stamp: before, isFolder: false))
    }

    private var flags: Int32 {
        COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL | (copier.allowsCloning ? COPYFILE_CLONE : 0)
    }

    /// Two names can meet in one folder of the target (`A` and `a` on a case-insensitive drive).
    private func ensureFree(_ target: Place, isRoot: Bool) throws {
        var info = stat()
        guard lstat(target.path, &info) != 0 else {
            if isRoot { throw TakenRoot() }
            throw FileFailure(url: target.url, reason: .taken)
        }
        try ensureNoCompanion(of: target, isRoot: isRoot)
    }

    /// Where attributes are kept in files, `x` and the user's own "._x" cannot lie in one folder: making `x` would
    /// destroy the "._x" that was copied just before. The root is our partial, with a name of its own.
    private func ensureNoCompanion(of target: Place, isRoot: Bool) throws {
        guard !isRoot else { return }
        try copier.companions.requireNone(of: target.path, volume: UndoCheck.folder(of: root.path))
    }

    /// `copyfile` copied the root's lock; it moves into `rootFlags` so the copy can still be renamed.
    private func unblockRoot(_ target: Place, source: Place) -> FileFailure? {
        var info = stat()
        guard lstat(target.path, &info) == 0 else { return FileFailure(url: source.url, errno: errno) }
        let blocking = info.st_flags & blockingFlags
        guard blocking != 0 else { return nil }
        guard lchflags(target.path, info.st_flags & ~blocking) == 0 else { return FileFailure(url: source.url, errno: errno) }
        result.rootFlags = blocking
        return nil
    }

    // MARK: - Folders

    /// Lists the folder and creates its copy (`0700` until its own rights come last).
    private func startFolder(_ source: Place, to target: Place, info: stat, isRoot: Bool) throws {
        guard let names = OwnTree.names(in: source.path) else { throw FileFailure(url: source.url, errno: errno) }
        try ensureNoCompanion(of: target, isRoot: isRoot)
        let make = { mkdir(target.path, 0o700) == 0 ? 0 : errno }
        let code = isRoot ? try copier.retry?.run("mkdir of a partial", path: target.path, make) ?? make() : make()
        if code != 0 {
            if code == EEXIST { throw isRoot ? TakenRoot() : FileFailure(url: target.url, reason: .taken) as Error }
            throw FileFailure(url: isRoot ? target.url : source.url, errno: code)
        }
        let created = Identity(path: target.path)
        if isRoot { createdRoot = created }
        folders.append(
            Folder(
                source: source, target: target, stamp: FileStamp(info), created: created,
                names: names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.reversed(),
                isRoot: isRoot, entryCount: result.entries.count, skippedCount: result.skipped.count,
                bytesBefore: bytes))
        result.entries.append(CopiedEntry(source: source.url, stamp: FileStamp(info), isFolder: true))
    }

    /// After its contents: attributes, rights, dates, ACL and flags, so that none of them blocks filling it.
    /// When this is skipped, the copy of the whole folder goes away again.
    private func finishFolder() throws {
        let done = try withAnswers { try self.applyFolderMetadata(folders[folders.count - 1]) }
        let folder = folders.removeLast()
        guard !done else { return }
        if let created = folder.created { OwnTree.remove(folder.target.path, created: created, isOwn: true) }
        if folder.isRoot { createdRoot = nil }
        result.entries.removeSubrange(folder.entryCount...)
        result.skipped.removeSubrange(folder.skippedCount...)
        result.skipped.append(folder.source.url)
        report(folder.bytesBefore - bytes)
    }

    private func applyFolderMetadata(_ folder: Folder) throws {
        let fail = { (code: Int32) in FileFailure(url: folder.source.url, errno: code) }
        let changed = FileFailure(url: folder.source.url, reason: .changed)
        let from = open(folder.source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard from >= 0 else { throw [ENOTDIR, ELOOP].contains(errno) ? changed : fail(errno) }
        defer { close(from) }
        let to = open(folder.target.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard to >= 0 else { throw fail(errno) }
        // Our own folder, followed through its descriptor: on ExFAT attributes change its inode number.
        var own = stat()
        guard fstat(to, &own) == 0, Identity(own) == folder.created else {
            throw FileFailure(url: folder.target.url, reason: .taken)  // no longer the folder made here
        }
        defer {
            if fstat(to, &own) == 0 { updateCreated(Identity(own), isRoot: folder.isRoot) }
            close(to)
        }
        var info = stat()
        guard fstat(from, &info) == 0 else { throw fail(errno) }
        // Replaced by another folder or a link since it was listed: its children came from somewhere else.
        guard Identity(info) == Identity(device: folder.stamp.device, inode: folder.stamp.inode) else { throw changed }

        // Attributes need write access, which the folder's own rights may take away.
        guard fcopyfile(from, to, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0 else { throw fail(errno) }
        guard fchmod(to, info.st_mode & 0o7777) == 0 else { throw fail(errno) }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_ACCTIME)
        var times = (info.st_birthtimespec, info.st_mtimespec, info.st_atimespec)
        if fsetattrlist(to, &list, &times, MemoryLayout.size(ofValue: times), 0) != 0 {
            // Some file systems keep no creation date.
            var plain = [info.st_atimespec, info.st_mtimespec]
            guard futimens(to, &plain) == 0 else { throw fail(errno) }
        }
        guard fcopyfile(from, to, nil, copyfile_flags_t(COPYFILE_ACL)) == 0 else { throw fail(errno) }

        // UF_DATAVAULT needs an entitlement; setting it fails.
        let flags = info.st_flags & UInt32(UF_SETTABLE) & ~UInt32(UF_DATAVAULT)
        let kept = folder.isRoot ? flags & blockingFlags : 0
        if flags & ~kept != 0, fchflags(to, flags & ~kept) != 0, errno != ENOTSUP { throw fail(errno) }
        if folder.isRoot { result.rootFlags = kept }
    }

    private func updateCreated(_ identity: Identity, isRoot: Bool) {
        folders[folders.count - 1].created = identity
        if isRoot { createdRoot = identity }
    }
}

/// Listing and removal of trees finderchen made itself: copies, partial copies, and what the user agreed to
/// delete for good. Shared by the copier and transfers.
enum OwnTree {
    /// The names in a folder exactly as stored, read completely before anything below it is opened.
    /// `nil` with `errno` set when the folder cannot be read.
    static func names(in folder: String) -> [String]? {
        opendir(folder).flatMap(names(from:))
    }

    /// Through a folder just opened, which stays open: its place in the listing is used up.
    static func names(in folder: Int32) -> [String]? {
        let descriptor = fcntl(folder, F_DUPFD_CLOEXEC, 0)
        guard descriptor >= 0 else { return nil }
        guard let directory = fdopendir(descriptor) else {
            close(descriptor)
            return nil
        }
        return names(from: directory)
    }

    /// Closes `directory`.
    private static func names(from directory: UnsafeMutablePointer<DIR>) -> [String]? {
        defer {
            let code = errno
            closedir(directory)
            errno = code
        }
        var names: [String] = []
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
            errno = 0
        }
        return errno == 0 ? names : nil
    }

    /// A folder on the way down to what `remove` works on.
    private struct OpenFolder {
        let name: String  // in the folder before it
        var fd: Int32  // -1 while closed
        var identity: Identity?  // set while closed
        var names: [String]  // still to remove
    }

    /// How many folders `remove` holds open at most, besides the one around the root: depth must not use up the
    /// descriptors of the process.
    private static let maxOpen = 32

    /// Removes a tree, but only while `root` is still the item with the identity it had when it was created or
    /// agreed to. Never follows links: only the path of the folder around the root is resolved, once. From there
    /// every step takes one name in an open folder, so a folder that someone swaps for a link meanwhile leads nowhere
    /// else. Inside the root it removes everything, also an item another program put into it meanwhile, but nothing on
    /// another volume: one mounted at or below the root stays as it is, and with it the folders around it. `isOwn`: a
    /// tree finderchen created (a copy, a partial), whose locks and access lists are taken away too. Otherwise flags
    /// stay, and a file's access list is only cleared when no other link shares it.
    /// For tests only: `afterLook` runs with the name of each item between the look at it and its removal, to stage a
    /// race; `listing` stands in for a file server that lists what it likes, `deviceOf` for a mounted volume.
    static func remove(
        _ root: String, created: Identity, isOwn: Bool, afterLook: ((String) -> Void)? = nil,
        listing: (Int32) -> [String]? = { names(in: $0) }, deviceOf: (String, stat) -> dev_t = { $1.st_dev }
    ) {
        guard let rootName = root.utf8.split(separator: UInt8(ascii: "/")).last else { return }
        let around = UndoCheck.folder(of: root)
        var start = open(around, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if start < 0 { start = open(around, O_SEARCH | O_CLOEXEC) }  // a folder that may only be written
        guard start >= 0 else { return }
        var aroundInfo = stat()
        guard fstat(start, &aroundInfo) == 0 else {
            close(start)
            return
        }
        var folders = [OpenFolder(name: "", fd: start, names: [String(decoding: rootName, as: UTF8.self)])]
        defer { for folder in folders where folder.fd >= 0 { close(folder.fd) } }
        while let last = folders.indices.last {
            let parent = folders[last].fd
            guard let name = folders[last].names.popLast() else {
                guard last > 0 else { return }
                let emptied = folders.removeLast()
                if folders[last - 1].fd < 0 { reopen(&folders[last - 1], from: emptied.fd) }
                close(emptied.fd)
                // Moved out of its folder meanwhile: there is no safe way back up, the rest stays.
                guard folders[last - 1].fd >= 0 else { return }
                unlinkat(folders[last - 1].fd, emptied.name, AT_REMOVEDIR)
                continue
            }
            // A file server may list "../x" or "link/x", which would lead out of the open folder. Such an entry stays,
            // and with it the folders around it.
            guard !name.utf8.contains(UInt8(ascii: "/")) else { continue }
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, last > 0 || Identity(info) == created else {
                continue
            }
            guard deviceOf(name, info) == aroundInfo.st_dev else { continue }
            afterLook?(name)
            if info.st_mode & S_IFMT != S_IFDIR {
                removeFile(name, in: parent, info: info, isOwn: isOwn)
            } else if let fd = openFolder(name, in: parent, info: info, isOwn: isOwn) {
                folders.append(OpenFolder(name: name, fd: fd, names: listing(fd) ?? []))
                // Never the folder around the root: it may not be readable, and then could not be opened again.
                if last + 1 - maxOpen > 0 { suspend(&folders[last + 1 - maxOpen]) }
            } else {
                unlinkat(parent, name, AT_REMOVEDIR)  // works for an empty one that may not be looked into
            }
        }
    }

    private static func removeFile(_ name: String, in parent: Int32, info: stat, isOwn: Bool) {
        if isOwn, info.st_flags != 0 { clearFlags(name, in: parent) }
        if unlinkat(parent, name, 0) != 0, isOwn || info.st_nlink <= 1 {
            clearACL(name, in: parent)
            unlinkat(parent, name, 0)
        }
    }

    /// Opens the folder `info` was read of, and makes sure through its descriptor that it can be emptied. `nil` also
    /// when something else has its name by now.
    private static func openFolder(_ name: String, in parent: Int32, info: stat, isOwn: Bool) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(parent, name, flags)
        if fd < 0, errno == EACCES || errno == EPERM {
            // Its own rights keep it closed, and without a descriptor they can only be changed by name.
            if isOwn, info.st_flags != 0 { clearFlags(name, in: parent) }
            fchmodat(parent, name, 0o700, AT_SYMLINK_NOFOLLOW)
            clearACL(name, in: parent)
            fd = openat(parent, name, flags)
        }
        guard fd >= 0 else { return nil }
        var own = stat()
        guard fstat(fd, &own) == 0, Identity(own) == Identity(info) else {
            close(fd)
            return nil
        }
        if isOwn, own.st_flags != 0 { fchflags(fd, 0) }
        fchmod(fd, 0o700)
        if let empty = acl_init(0) {  // a "deny delete" entry would keep its children
            acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED)
            acl_free(UnsafeMutableRawPointer(empty))
        }
        return fd
    }

    /// Closes a folder that is far up, remembering which one it is.
    private static func suspend(_ folder: inout OpenFolder) {
        var info = stat()
        guard fstat(folder.fd, &info) == 0 else { return }  // stays open
        folder.identity = Identity(info)
        close(folder.fd)
        folder.fd = -1
    }

    /// Opens a suspended folder again from the one inside it, unless that one lies in another folder by now.
    private static func reopen(_ folder: inout OpenFolder, from inside: Int32) {
        let fd = openat(inside, "..", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        var info = stat()
        guard fstat(fd, &info) == 0, Identity(info) == folder.identity else {
            close(fd)
            return
        }
        folder.fd = fd
    }

    /// `lchflags` for a name in an open folder.
    private static func clearFlags(_ name: String, in folder: Int32) {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_FLAGS)
        var none: UInt32 = 0
        setattrlistat(folder, name, &list, &none, MemoryLayout<UInt32>.size, UInt32(FSOPT_NOFOLLOW))
    }

    /// `acl_set_link_np` with an empty list for a name in an open folder.
    private static func clearACL(_ name: String, in folder: Int32) {
        struct Value {
            var reference = attrreference_t()
            var security = kauth_filesec()  // no entries
        }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_EXTENDED_SECURITY)
        var value = Value()
        value.security.fsec_magic = UInt32(KAUTH_FILESEC_MAGIC)
        value.reference.attr_dataoffset = Int32(MemoryLayout<attrreference_t>.size)
        // Up to where the entries would begin; the kernel refuses any other length for a list without entries.
        value.reference.attr_length = UInt32(MemoryLayout<kauth_filesec>.offset(of: \.fsec_acl.acl_ace)!)
        setattrlistat(folder, name, &list, &value, MemoryLayout<Value>.size, UInt32(FSOPT_NOFOLLOW))
    }
}

/// Progress and pause for one `copyfile` call, reached from its C callback through the context pointer.
private final class FileProgress {
    let control: OperationControl
    var report: (Int64) -> Void = { _ in }
    private(set) var reported: Int64 = 0
    private(set) var wasCancelled = false
    /// errno of the last error copyfile showed the callback.
    private(set) var errorCode: Int32 = 0
    /// The file copyfile created, as the latest callback saw it: ExFAT changes the inode number of a file
    /// while its attributes are written.
    private(set) var created: Identity?
    private(set) var state: copyfile_state_t?

    init(control: OperationControl) {
        self.control = control
    }

    deinit { if let state { copyfile_state_free(state) } }

    /// A fresh state for the next file.
    func start() {
        if let state { copyfile_state_free(state) }
        state = copyfile_state_alloc()
        reported = 0
        wasCancelled = false
        errorCode = 0
        created = nil
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(progressCallback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque())
    }

    fileprivate func handle(what: Int32, stage: Int32, state: copyfile_state_t?) -> Int32 {
        let code = errno  // set by copyfile for COPYFILE_ERR, before anything here changes it
        var descriptor: Int32 = -1
        var info = stat()
        if copyfile_state_get(state, UInt32(COPYFILE_STATE_DST_FD), &descriptor) == 0, descriptor >= 0,
            fstat(descriptor, &info) == 0
        {
            created = Identity(info)
        }
        // Quitting lets copyfile fail; going on would retry a failing write forever.
        if stage == COPYFILE_ERR {
            errorCode = code
            return COPYFILE_QUIT
        }
        // Blocks here while paused, also in the middle of a large file.
        guard control.waitWhilePaused() else {
            wasCancelled = true
            return COPYFILE_QUIT
        }
        if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0, copied > reported {
                let amount = Int64(copied) - reported
                reported = Int64(copied)
                report(amount)
            }
        }
        return COPYFILE_CONTINUE
    }
}

private let progressCallback: copyfile_callback_t = { what, stage, state, _, _, context in
    guard let context else { return COPYFILE_CONTINUE }
    return Unmanaged<FileProgress>.fromOpaque(context).takeUnretainedValue().handle(what: what, stage: stage, state: state)
}
