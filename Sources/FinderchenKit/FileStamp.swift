import CryptoKit
import Darwin
import Foundation

/// What `lstat` says about one item, to notice that it changed. Never follows a symlink.
public struct FileStamp: Equatable, Sendable {
    public var device: Int32
    public var inode: UInt64
    public var size: Int64
    /// Whole seconds and nanoseconds are kept apart: a `Date` cannot tell close nanoseconds apart.
    public var modifiedSeconds: Int
    public var modifiedNanoseconds: Int
    /// Creation date; zero or negative when the file system has none.
    public var createdSeconds: Int
    public var createdNanoseconds: Int
    public var isRegularFile: Bool

    public var modified: Date {
        Date(timeIntervalSince1970: TimeInterval(modifiedSeconds) + TimeInterval(modifiedNanoseconds) / 1_000_000_000)
    }

    public static func read(_ url: URL) throws -> FileStamp {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw FileFailure(url: url, errno: errno) }
        return FileStamp(info)
    }

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = Int64(info.st_size)
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        createdSeconds = info.st_birthtimespec.tv_sec
        createdNanoseconds = info.st_birthtimespec.tv_nsec
        isRegularFile = info.st_mode & S_IFMT == S_IFREG
    }

    /// Whether `info` shows the item this stamp was taken of, for undo of a move: the same device and inode,
    /// or a regular file on the same device whose creation date lies less than a millisecond apart. Most apps
    /// save a document by swapping in a new file, which keeps the creation date but not the inode. A missing
    /// creation date never matches; folders and links keep the inode rule.
    func isSameItem(_ info: stat) -> Bool {
        if info.st_dev == device, UInt64(info.st_ino) == inode { return true }
        guard isRegularFile, info.st_mode & S_IFMT == S_IFREG, info.st_dev == device else { return false }
        let created = Int64(createdSeconds) * 1_000_000_000 + Int64(createdNanoseconds)
        let now = Int64(info.st_birthtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_birthtimespec.tv_nsec)
        guard created > 0, now > 0 else { return false }
        return abs(now - created) < 1_000_000
    }
}

/// A fingerprint of a folder tree: names, sizes and modification dates (with nanoseconds) of everything
/// below the root (folder dates and `.DS_Store` files left out, so that looking at a folder in Finder changes
/// nothing; added and removed items still show through names), independent of the order the file system lists it. Does not follow symlinks and does not
/// read file contents.
public struct TreeStamp: Equatable, Sendable {
    public var rootInode: UInt64
    public var digest: Data

    public static func read(_ url: URL) throws -> TreeStamp {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw FileFailure(url: url, errno: errno) }
        var entries: [Entry] = []
        if info.st_mode & S_IFMT == S_IFDIR {
            try collect(url, relativeTo: "", into: &entries)
        } else {
            // A file or link as root: its own kind, size and date, so an in-place edit shows.
            entries.append(Entry(path: "", kind: Int64(info.st_mode & S_IFMT), size: Int64(info.st_size),
                seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec))
        }
        entries.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }

        var hasher = SHA256()
        for entry in entries {
            let path = Array(entry.path.utf8)
            hasher.update(data: withUnsafeBytes(of: UInt64(path.count)) { Data($0) })
            hasher.update(data: path)
            for number in [entry.kind, entry.size, Int64(entry.seconds), Int64(entry.nanoseconds)] {
                hasher.update(data: withUnsafeBytes(of: number) { Data($0) })
            }
        }
        return TreeStamp(rootInode: UInt64(info.st_ino), digest: Data(hasher.finalize()))
    }

    private struct Entry {
        var path: String
        var kind: Int64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int
    }

    private static func collect(_ folder: URL, relativeTo prefix: String, into entries: inout [Entry]) throws {
        guard let directory = opendir(folder.path) else { throw FileFailure(url: folder, errno: errno) }
        var closed = false
        defer { if !closed { closedir(directory) } }
        var subfolders: [(URL, String)] = []
        var names: [String] = []
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." && name != ".DS_Store" { names.append(name) }
            errno = 0
        }
        let readError = errno
        closedir(directory)  // before walking down, so open descriptors do not grow with depth
        closed = true
        if readError != 0 { throw FileFailure(url: folder, errno: readError) }
        // ExFAT, FAT and SMB keep tags and other attributes in "._name" beside the file: tagging or opening a
        // file rewrites only that companion.
        let present = Set(names)
        for name in names where !(name.hasPrefix("._") && present.contains(String(name.dropFirst(2)))) {
            let url = folder.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw FileFailure(url: url, errno: errno) }
            let relative = prefix.isEmpty ? name : prefix + "/" + name
            let isFolder = info.st_mode & S_IFMT == S_IFDIR
            entries.append(
                Entry(
                    path: relative, kind: Int64(info.st_mode & S_IFMT),
                    size: isFolder ? 0 : Int64(info.st_size),  // folder sizes are file system bookkeeping
                    seconds: isFolder ? 0 : info.st_mtimespec.tv_sec, nanoseconds: isFolder ? 0 : info.st_mtimespec.tv_nsec))
            if isFolder { subfolders.append((url, relative)) }
        }
        for (url, relative) in subfolders { try collect(url, relativeTo: relative, into: &entries) }
    }
}
