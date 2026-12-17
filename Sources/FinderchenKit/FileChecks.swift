import Darwin
import Foundation

/// Device and inode: what makes two paths the same item, whatever case, Unicode form or links they use.
struct ItemIdentity: Hashable {
    let device: Int32
    let inode: UInt64

    init(_ info: stat) {
        device = info.st_dev
        inode = UInt64(info.st_ino)
    }

    /// The item itself, a link as the link.
    init?(item url: URL) {
        guard let info = FileChecks.info(url) else { return nil }
        self.init(info)
    }
}

/// Small questions to the file system that transfers ask before and while they change anything.
enum FileChecks {
    /// `lstat`: never follows a link.
    static func info(_ url: URL) -> stat? {
        var result = stat()
        return lstat(url.path, &result) == 0 ? result : nil
    }

    static func isFolder(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFDIR }

    /// The folder and every folder above it, as the kernel walks `..` (physically, after links), up to the root.
    static func chain(ofFolder url: URL) -> [ItemIdentity] {
        var result: [ItemIdentity] = []
        var path = url.path
        for _ in 0..<1024 {
            var info = stat()
            guard stat(path, &info) == 0 else { break }
            let identity = ItemIdentity(info)
            if result.last == identity { break }  // ".." of the root is the root
            result.append(identity)
            path += "/.."
        }
        return result
    }

    /// The item and everything above it.
    static func chain(ofItem url: URL) -> [ItemIdentity] {
        (ItemIdentity(item: url).map { [$0] } ?? []) + chain(ofFolder: url.deletingLastPathComponent())
    }

    static func kind(of url: URL, info: stat) -> FileItem.Kind {
        isFolder(info) ? DirectoryReader.folderKind(named: url.lastPathComponent) : .file
    }

    static func facts(_ url: URL, info: stat) -> FileFacts {
        let isRegular = info.st_mode & S_IFMT == S_IFREG
        let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return FileFacts(
            url: url, kind: kind(of: url, info: info), size: isRegular ? Int64(info.st_size) : nil,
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

    /// Names in a folder exactly as stored, sorted by their bytes.
    static func names(in folder: URL) throws -> [String] {
        guard let names = names(atPath: folder.path) else { throw FileFailure(url: folder, errno: errno) }
        return names
    }

    /// `nil` with `errno` set when the folder cannot be read. Paths keep the Unicode form of stored names.
    static func names(atPath path: String) -> [String]? {
        guard let directory = opendir(path) else { return nil }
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
        if errno != 0 { return nil }
        return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// Data of the regular files in a tree, as `TreeCopier` reports it. Unreadable parts count nothing.
    static func regularBytes(_ url: URL) -> Int64 {
        var total: Int64 = 0
        var pending = [url]
        while let next = pending.popLast() {
            guard let info = info(next) else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFREG: total += Int64(info.st_size)
            case S_IFDIR: pending += ((try? names(in: next)) ?? []).map { next.appendingPathComponent($0, isDirectory: false) }
            default: break
            }
        }
        return total
    }

    /// Throws unless new items can be created in `folder` (`url` is the item named in the failure).
    static func requireWritable(_ folder: URL, naming url: URL) throws {
        var info = stat()
        guard stat(folder.path, &info) == 0 else { throw FileFailure(url: url, errno: errno) }
        guard isFolder(info) else { throw FileFailure(url: url, errno: ENOTDIR) }
        var volume = statfs()
        if statfs(folder.path, &volume) == 0, volume.f_flags & UInt32(MNT_RDONLY) != 0 {
            throw FileFailure(url: url, reason: .readOnlyVolume)
        }
        if info.st_flags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)) != 0 { throw FileFailure(url: url, reason: .locked) }
        guard access(folder.path, W_OK) == 0 else { throw FileFailure(url: url, errno: errno) }
    }
}

/// Removes a tree that finderchen made itself (a partial copy) or that the user agreed to delete for good,
/// including locked and read-only items, but only while `path` is still the item with `identity`. Never
/// follows links. Answers whether nothing is left.
enum OwnTree {
    @discardableResult
    static func remove(_ url: URL, identity: ItemIdentity) -> Bool {
        guard ItemIdentity(item: url) == identity else { return ItemIdentity(item: url) == nil }
        let root = url.path
        var pending: [(path: String, emptied: Bool)] = [(root, false)]
        while let (path, emptied) = pending.popLast() {
            if emptied {
                if rmdir(path) != 0 {
                    clearACL(path)
                    rmdir(path)
                }
                continue
            }
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            if info.st_flags != 0 { lchflags(path, 0) }
            if info.st_mode & S_IFMT == S_IFDIR {
                fchmodat(AT_FDCWD, path, 0o700, AT_SYMLINK_NOFOLLOW)
                clearACL(path)
                pending.append((path, true))
                for name in FileChecks.names(atPath: path) ?? [] { pending.append((path + "/" + name, false)) }
            } else if unlink(path) != 0 {
                clearACL(path)
                unlink(path)
            }
        }
        var info = stat()
        return lstat(root, &info) != 0
    }

    private static func clearACL(_ path: String) {
        guard let empty = acl_init(0) else { return }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        acl_set_link_np(path, ACL_TYPE_EXTENDED, empty)
    }
}
