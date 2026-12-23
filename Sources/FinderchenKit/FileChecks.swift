import Darwin
import Foundation

/// An item by path, for the system calls, and by URL, for results and messages. A URL turns names into their
/// decomposed Unicode form, so paths below a known place are built from names exactly as they are stored.
struct ItemPath {
    let path: String
    let url: URL

    init(_ url: URL) {
        path = url.path
        self.url = url
    }

    init(path: String, url: URL) {
        self.path = path
        self.url = url
    }

    func child(_ name: String) -> ItemPath {
        ItemPath(path: path + "/" + name, url: url.appendingPathComponent(name, isDirectory: false))
    }
}

/// One entry of a folder listing: the stored name and what `lstat` said about it.
struct ListedItem {
    let name: String
    let info: stat
}

/// The folder a job puts its results into, bound to what its path named when the job was made: the job may wait in the
/// queue for minutes, and nothing goes into another folder that lies there by then.
struct TargetFolder {
    let item: ItemPath
    /// What the path names itself, and the folder that is reached through it. They differ only when the path is a
    /// link to a folder.
    let entry: Identity
    let folder: Identity

    init?(_ item: ItemPath) {
        var info = stat()
        guard let entry = Identity(path: item.path), stat(item.path, &info) == 0 else { return nil }
        self.item = item
        self.entry = entry
        folder = Identity(info)
    }

    /// Looked at without following a link at its name. Throws `.targetChanged`.
    func require() throws {
        var info = stat()
        guard Identity(path: item.path) == entry, stat(item.path, &info) == 0, FileChecks.isFolder(info),
            Identity(info) == folder
        else { throw FileFailure(url: item.url, reason: .targetChanged) }
    }
}

/// Small questions to the file system that transfers ask before and while they change anything.
enum FileChecks {
    /// `lstat`: never follows a link.
    static func info(_ path: String) -> stat? {
        var result = stat()
        return lstat(path, &result) == 0 ? result : nil
    }

    static func info(_ url: URL) -> stat? { info(url.path) }

    static func isFolder(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFDIR }

    /// The rights a new folder gets from this process, as this volume keeps them, always with `u+rwx`. Throws
    /// `POSIXError`. The kernel tells by a folder made in `folder` (one of ours, never one the user sees) and
    /// removed at once: `umask` can only be read by changing it, for every thread of the process. Throws also when
    /// that folder cannot be removed: it would end up hidden in what the user gets.
    static func usualFolderMode(in folder: Int32) throws -> mode_t {
        let name = ".finderchen-rights-\(UUID().uuidString)"
        guard mkdirat(folder, name, 0o777) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        let lookError = fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno
        guard unlinkat(folder, name, AT_REMOVEDIR) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard lookError == 0 else { throw POSIXError(POSIXErrorCode(rawValue: lookError) ?? .EIO) }
        return info.st_mode & 0o777 | 0o700
    }

    /// What the volume of an open item can do; `nil` when it does not say.
    static func capabilities(_ fd: Int32) -> vol_capabilities_attr_t? {
        capabilities { fgetattrlist(fd, $0, $1, $2, 0) }
    }

    private static func capabilities(
        _ ask: (UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int) -> Int32
    ) -> vol_capabilities_attr_t? {
        struct Answer {
            var length: UInt32 = 0
            var capabilities = vol_capabilities_attr_t()
        }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var answer = Answer()
        guard ask(&list, &answer, MemoryLayout<Answer>.size) == 0 else { return nil }
        return answer.capabilities
    }

    /// Whether the volume keeps no extended attributes itself (ExFAT, FAT): the kernel then puts those of `x` into a
    /// file `._x` beside it. It does so on every volume that does not say it keeps them, so silence counts as "in files".
    static func keepsAttributesInFiles(_ fd: Int32) -> Bool { keepsAttributesInFiles(capabilities(fd)) }

    /// By path, which needs no right to read the folder.
    static func keepsAttributesInFiles(folder: String) -> Bool {
        keepsAttributesInFiles(capabilities { getattrlist(folder, $0, $1, $2, 0) })
    }

    static func keepsAttributesInFiles(_ volume: vol_capabilities_attr_t?) -> Bool {
        guard let volume else { return true }
        return volume.valid.1 & volume.capabilities.1 & UInt32(VOL_CAP_INT_EXTENDED_ATTR) == 0
    }

    /// The `._x` among the names of a folder that only hold the attributes of their `x`, on a volume that keeps them so.
    static func attributeFiles(in folder: String, among names: [String]) -> Set<String> {
        attributeFiles(in: folder, among: names) {
            let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            return keepsAttributesInFiles(fd)
        }
    }

    /// The volume is only asked about when a name starts with "._".
    static func attributeFiles(
        in folder: String, among names: [String], areFiles: () -> Bool
    ) -> Set<String> {
        let candidates = names.filter { $0.utf8.starts(with: "._".utf8) }
        guard !candidates.isEmpty, areFiles() else { return [] }
        let present = Set(names)
        return Set(
            candidates.filter {
                present.contains(String(decoding: $0.utf8.dropFirst(2), as: UTF8.self))
                    && TreeStamp.isAppleDouble(folder + "/" + $0)
            })
    }

    static func isLocked(_ info: stat) -> Bool { info.st_flags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)) != 0 }

    /// The folder and every folder above it, as the kernel walks `..` (physically, after links), up to the root.
    static func chain(ofFolder path: String) -> [Identity] {
        var result: [Identity] = []
        var current = path
        for _ in 0..<1024 {
            var info = stat()
            guard stat(current, &info) == 0 else { break }
            let identity = Identity(info)
            if result.last == identity { break }  // ".." of the root is the root
            result.append(identity)
            current += "/.."
        }
        return result
    }

    /// The name of the item itself as the file system stores it, in its own Unicode form. Never follows a link.
    static func storedName(_ path: String) -> String? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var buffer = [UInt8](repeating: 0, count: 4 + MemoryLayout<attrreference_t>.size + 1024 * 4)
        let count = buffer.count
        guard getattrlist(path, &list, &buffer, count, UInt32(FSOPT_NOFOLLOW)) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> String? in
            let reference = raw.loadUnaligned(fromByteOffset: 4, as: attrreference_t.self)
            let start = 4 + Int(reference.attr_dataoffset)
            let length = Int(reference.attr_length) - 1  // without the closing zero
            guard length > 0, start + length <= raw.count else { return nil }
            return String(decoding: raw[start..<start + length], as: UTF8.self)
        }
    }

    static func kind(named name: String, info: stat) -> FileItem.Kind {
        isFolder(info) ? DirectoryReader.folderKind(named: name) : .file
    }

    static func facts(_ url: URL, info: stat) -> FileFacts {
        let isRegular = info.st_mode & S_IFMT == S_IFREG
        let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return FileFacts(
            url: url, kind: kind(named: url.lastPathComponent, info: info), size: isRegular ? Int64(info.st_size) : nil,
            modified: Date(timeIntervalSince1970: seconds))
    }

    /// Only two real folders can be merged; a package counts as a file.
    static func pair(_ source: FileFacts, _ target: FileFacts) -> Conflict.Pair {
        switch (source.kind == .folder, target.kind == .folder) {
        case (true, true): return .folders
        case (false, false): return .files
        default: return .mixed
        }
    }

    /// `nil` with `errno` set when the folder cannot be read. Sorted by the bytes of the names.
    static func names(atPath path: String) -> [String]? {
        OwnTree.names(in: path)?.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// Lists a real folder (never through a link) that must still be the item with `expected`, through one
    /// descriptor, so its entries cannot come from anywhere else. Sorted by the bytes of the names.
    static func list(_ folder: ItemPath, expected: Identity) throws -> [ListedItem] {
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            let code = errno
            throw [ENOTDIR, ELOOP].contains(code) ? FileFailure(url: folder.url, reason: .changed)
                : FileFailure(url: folder.url, errno: code)
        }
        var own = stat()
        guard fstat(descriptor, &own) == 0, Identity(own) == expected, let directory = fdopendir(descriptor) else {
            close(descriptor)
            throw FileFailure(url: folder.url, reason: .changed)
        }
        defer { closedir(directory) }
        var items: [ListedItem] = []
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." {
                var info = stat()
                // Gone in the meantime: not listed.
                if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { items.append(ListedItem(name: name, info: info)) }
            }
            errno = 0
        }
        if errno != 0 { throw FileFailure(url: folder.url, errno: errno) }
        return items.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    }

    /// Data of the regular files in a tree, as `TreeCopier` reports it. Unreadable parts count nothing.
    /// The bytes of the regular files at or below `path`; stops counting once past `limit`.
    static func regularBytes(_ path: String, limit: Int64 = .max) -> Int64 {
        var total: Int64 = 0
        var pending = [path]
        while total <= limit, let next = pending.popLast() {
            guard let info = info(next) else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFREG: total += Int64(info.st_size)
            case S_IFDIR: pending += (OwnTree.names(in: next) ?? []).map { next + "/" + $0 }
            default: break
            }
        }
        return total
    }

    /// The volume of a folder as the user chose it: `stat` follows a link and needs no read permission (a
    /// target folder may be writable only). A swap after the look only syncs another path; the copy's own
    /// device is compared anyway.
    static func folderDevice(_ path: String) -> Int32? {
        var info = stat()
        return stat(path, &info) == 0 ? info.st_dev : nil
    }

    /// Throws unless new items can be created in `folder` (`url` is the item named in the failure).
    static func requireWritable(_ folder: String, naming url: URL) throws {
        var info = stat()
        guard stat(folder, &info) == 0 else { throw FileFailure(url: url, errno: errno) }
        guard isFolder(info) else { throw FileFailure(url: url, errno: ENOTDIR) }
        var volume = statfs()
        if statfs(folder, &volume) == 0, volume.f_flags & UInt32(MNT_RDONLY) != 0 {
            throw FileFailure(url: url, reason: .readOnlyVolume)
        }
        if isLocked(info) { throw FileFailure(url: url, reason: .locked) }
        guard access(folder, W_OK) == 0 else { throw FileFailure(url: url, errno: errno) }
    }

    /// Removes a tree finderchen made, or one the user agreed to delete, while it is still `identity`.
    /// Answers whether nothing lies at the path any more.
    @discardableResult
    static func removeOwn(_ path: String, identity: Identity) -> Bool {
        OwnTree.remove(path, created: identity, isOwn: true)
        return info(path) == nil
    }

    /// Deletes for good what the user agreed to lose, after `deletionObstacle` found none in it. Unlike our own
    /// trees it never takes a flag away. Access lists: a file whose unlink is refused loses its access list (and is
    /// unlinked again) only when it has no other hard link, since a link elsewhere shares that list; a file with
    /// more links stays. Every folder in it is set to mode 0700 and its access list cleared before its contents go,
    /// so that a "deny delete" entry cannot keep them. True when it is gone.
    static func removeAgreed(_ path: String, identity: Identity) -> Bool {
        OwnTree.remove(path, created: identity, isOwn: false)
        return info(path) == nil
    }

    /// Why nothing at or below `path` may be deleted for good, never following a link: a locked item (the lock is the
    /// user's protection, and finderchen never takes it away), or a volume mounted there, whose contents are not the
    /// folder's. For tests only: `deviceOf` stands in for a mounted volume.
    static func deletionObstacle(in path: String, deviceOf: (String, stat) -> dev_t = { $1.st_dev }) -> FileFailure? {
        let device = folderDevice(UndoCheck.folder(of: path))
        var pending = [path]
        while let next = pending.popLast() {
            guard let info = info(next) else { continue }
            if let device, deviceOf(next, info) != device {
                return FileFailure(url: URL(fileURLWithPath: next), reason: .mountedVolume)
            }
            if isLocked(info) { return FileFailure(url: URL(fileURLWithPath: next), reason: .locked) }
            if isFolder(info) { pending += (OwnTree.names(in: next) ?? []).map { next + "/" + $0 } }
        }
        return nil
    }
}
