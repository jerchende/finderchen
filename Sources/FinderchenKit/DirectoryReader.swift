import Darwin
import Foundation
import UniformTypeIdentifiers

public enum ReadError: Error, Equatable {
    case notFound
    case noPermission
    case notAFolder
    case other(Int32)

    init(errno code: Int32) {
        switch code {
        case ENOENT: self = .notFound
        case EACCES, EPERM: self = .noPermission
        case ENOTDIR: self = .notAFolder
        default: self = .other(code)
        }
    }
}

/// Reads one folder with `getattrlistbulk`. Thread-safe: every call owns its buffer.
public enum DirectoryReader {
    private static let bufferSize = 256 * 1024

    public static func read(_ folder: URL) throws -> [FileItem] {
        let context = Context(folder: folder)
        let fd = open(context.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd < 0 { throw ReadError(errno: errno) }
        defer { close(fd) }
        do {
            return try readBulk(fd: fd, context: context)
        } catch ReadError.other(ENOTSUP) {
            return try readWithReaddir(folder)
        }
    }

    /// The name of the item as the file system stores it, in its own Unicode form, as `read` lists it: `URL` may hold
    /// another one. A link's own name. `nil` when it cannot be read.
    public static func storedName(of item: URL) -> String? { FileChecks.storedName(item.path) }

    // MARK: - Bulk

    private static func readBulk(fd: Int32, context: Context) throws -> [FileItem] {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_ACCESSMASK) | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID)
        // Only for the alias flag. A file server may have to open every file for it.
        var volume = statfs()
        if fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 {
            request.commonattr |= attrgroup_t(ATTR_CMN_FNDRINFO)
        }
        request.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        request.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }

        var items: [FileItem] = []
        while true {
            let count = getattrlistbulk(fd, &request, buffer, bufferSize, 0)
            if count < 0 { throw ReadError(errno: errno) }
            if count == 0 { break }
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                let item = makeItem(parsing: entry, context: context)
                // Our own half-written files are never shown, hidden files or not.
                if !PartialNames.matches(item.name) { items.append(item) }
                entry += length
            }
        }
        return items
    }

    /// Entries are packed in the order of the attribute bit constants; loads must be unaligned.
    private static func makeItem(parsing entry: UnsafeRawPointer, context: Context) -> FileItem {
        var offset = 4
        let returned = entry.loadUnaligned(fromByteOffset: offset, as: attribute_set_t.self)
        offset += MemoryLayout<attribute_set_t>.size
        let common = returned.commonattr

        var raw = RawEntry()
        if common & attrgroup_t(ATTR_CMN_ERROR) != 0 {
            raw.failed = entry.loadUnaligned(fromByteOffset: offset, as: UInt32.self) != 0
            offset += 4
        }
        if common & attrgroup_t(ATTR_CMN_NAME) != 0 {
            let reference = entry.loadUnaligned(fromByteOffset: offset, as: attrreference_t.self)
            raw.name = String(cString: (entry + offset + Int(reference.attr_dataoffset))
                .assumingMemoryBound(to: CChar.self))
            offset += MemoryLayout<attrreference_t>.size
        }
        if common & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
            raw.type = entry.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            offset += 4
        }
        if common & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
            raw.modified = date(entry.loadUnaligned(fromByteOffset: offset, as: timespec.self))
            offset += MemoryLayout<timespec>.size
        }
        if common & attrgroup_t(ATTR_CMN_FNDRINFO) != 0 {
            // `FileInfo`: type, creator, then the Finder flags, big-endian.
            let flags = UInt16(bigEndian: entry.loadUnaligned(fromByteOffset: offset + 8, as: UInt16.self))
            raw.isAlias = flags & 0x8000 != 0  // kIsAlias
            offset += 32
        }
        if common & attrgroup_t(ATTR_CMN_ACCESSMASK) != 0 {
            raw.mode = entry.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            offset += 4
        }
        if common & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
            raw.flags = entry.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            offset += 4
        }
        if common & attrgroup_t(ATTR_CMN_FILEID) != 0 {
            raw.fileID = entry.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            offset += 8
        }
        // Not the device: the list reports the parent's device for a mount point.
        if returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0 {
            let status = entry.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            raw.isMountPoint = status & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0
            offset += 4
        }
        if returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 {
            raw.size = entry.loadUnaligned(fromByteOffset: offset, as: Int64.self)
        }
        return makeItem(from: raw, context: context)
    }

    // MARK: - Fallback

    /// `readdir` + `lstat`, for file systems without `getattrlistbulk`. Internal so tests can call it.
    static func readWithReaddir(_ folder: URL) throws -> [FileItem] {
        let context = Context(folder: folder)
        guard let directory = opendir(context.path) else { throw ReadError(errno: errno) }
        defer { closedir(directory) }

        var items: [FileItem] = []
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." || PartialNames.matches(name) { continue }

            var raw = RawEntry()
            raw.name = name
            var info = stat()
            if lstat(context.path(of: name), &info) == 0 {
                switch info.st_mode & S_IFMT {
                case S_IFREG: raw.type = UInt32(VREG.rawValue)
                case S_IFDIR: raw.type = UInt32(VDIR.rawValue)
                case S_IFLNK: raw.type = UInt32(VLNK.rawValue)
                default: raw.type = 0
                }
                raw.mode = UInt32(info.st_mode)
                raw.flags = info.st_flags
                raw.fileID = info.st_ino
                raw.size = Int64(info.st_size)
                raw.modified = date(info.st_mtimespec)
                if raw.type == UInt32(VDIR.rawValue) {
                    // Limit: `f_mntonname` is canonical, so a mount point reached through a symlinked parent
                    // (/tmp, /var) reads as false here; the bulk path does not have this limit.
                    var mount = statfs()
                    if statfs(context.path(of: name), &mount) == 0 {
                        let mountedOn = withUnsafePointer(to: &mount.f_mntonname) {
                            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                        }
                        raw.isMountPoint = mountedOn == context.path(of: name)
                    }
                }
            } else {
                raw.failed = true
            }
            items.append(makeItem(from: raw, context: context))
            errno = 0
        }
        if errno != 0 { throw ReadError(errno: errno) }
        return items
    }

    // MARK: - Shared

    private struct RawEntry {
        var name = ""
        var type: UInt32 = 0
        var flags: UInt32 = 0
        var mode: UInt32 = 0
        var isAlias = false
        var fileID: UInt64 = 0
        var size: Int64?
        var modified: Date?
        var failed = false
        var isMountPoint = false
    }

    private struct Context {
        let path: String
        let translatesNames: Bool

        init(folder: URL) {
            path = folder.path
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            translatesNames = path == "/" || path == "/Users" || path == home
        }

        func path(of name: String) -> String {
            path == "/" ? "/" + name : path + "/" + name
        }
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }

    private static func makeItem(from raw: RawEntry, context: Context) -> FileItem {
        let isHidden = raw.name.hasPrefix(".") || raw.flags & UInt32(UF_HIDDEN) != 0
        var kind = FileItem.Kind.file
        var size: Int64?
        var isSymlink = false

        if raw.failed {
            return FileItem(
                name: raw.name, displayName: raw.name, kind: .file, isSymlink: false,
                isHidden: isHidden, size: nil, modified: .distantPast, fileID: raw.fileID)
        }

        switch raw.type {
        case UInt32(VDIR.rawValue):
            kind = folderKind(named: raw.name)
        case UInt32(VLNK.rawValue):
            isSymlink = true
            var target = stat()
            if stat(context.path(of: raw.name), &target) == 0 {
                if target.st_mode & S_IFMT == S_IFDIR {
                    kind = folderKind(named: linkTargetName(context.path(of: raw.name)) ?? raw.name)
                } else {
                    size = Int64(target.st_size)
                }
            }
        case UInt32(VREG.rawValue):
            size = raw.size
        default:
            break
        }

        let isFile = raw.type == UInt32(VREG.rawValue)
        var displayName = raw.name
        if kind == .folder, context.translatesNames || raw.name.hasSuffix(".localized") {
            displayName = FolderNames.displayName(of: URL(fileURLWithPath: context.path(of: raw.name)))
        }
        return FileItem(
            name: raw.name, displayName: displayName, kind: kind, isSymlink: isSymlink,
            isHidden: isHidden, size: size, modified: raw.modified ?? .distantPast, fileID: raw.fileID,
            isMountPoint: raw.isMountPoint, isAlias: isFile && raw.isAlias, isExecutable: isFile && raw.mode & 0o111 != 0)
    }

    private static func linkTargetName(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(path, &buffer, Int(PATH_MAX))
        guard length > 0 else { return nil }
        buffer[length] = 0
        return (String(cString: buffer) as NSString).lastPathComponent
    }

    // MARK: - Packages

    private final class PackageCache: @unchecked Sendable {
        private let lock = NSLock()
        private var known: [String: Bool] = [:]

        func isPackage(extension ext: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if let cached = known[ext] { return cached }
            let result = UTType(tag: ext, tagClass: .filenameExtension, conformingTo: nil)?.conforms(to: .package) ?? false
            known[ext] = result
            return result
        }
    }

    private static let packages = PackageCache()

    static func folderKind(named name: String) -> FileItem.Kind {
        let ext = fileExtension(of: name)
        return ext.isEmpty || !packages.isPackage(extension: ext) ? .folder : .package
    }
}

// MARK: - Checks for the search

extension DirectoryReader {
    /// `st_dev` of `folder`, following a link as opening it does; `nil` when it cannot be reached.
    static func device(of folder: URL) -> Int32? {
        var info = stat()
        return stat(folder.path, &info) == 0 ? info.st_dev : nil
    }

    /// Whether the search may enter the folder `location` below `root`: each of its parts from index `firstChecked`
    /// on is, by `lstat` (a link is the link, never its target), a folder on `device` (a folder on another device is a
    /// mount point). `read` itself follows a link, as browsing into one does; the search asks this before and after
    /// it reads a folder below its start folder, so a folder replaced by a link or a mount meanwhile is not entered
    /// and what was read through one is dropped.
    static func isSearchable(_ location: String, below root: URL, device: Int32, checkingFrom firstChecked: Int) -> Bool {
        let parts = SearchResults.parts(location)
        var path = root.path
        for (index, part) in parts.enumerated() {
            if !path.hasSuffix("/") { path += "/" }
            path += part
            guard index >= firstChecked else { continue }
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device else { return false }
        }
        return true
    }
}
