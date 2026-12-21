import Darwin
import Foundation

/// Packs items into one new ZIP archive in the folder of the first one. Left out are `.DS_Store` files, the "._" files
/// in which some volumes keep the attributes of the file beside them, as attributes are everywhere, and finderchen's own
/// half-written files, which no list shows: this archive while it grows, what another job writes, what a crash left.
/// Links are stored as links, never followed; a hard link is stored like any file; sockets, pipes and devices are asked
/// about and never opened. Nothing of the sources is ever changed.
final class PackJob: ArchiveJob, @unchecked Sendable {
    /// A folder on the way down. Its items are reached through its own descriptor, never by a path that may lead
    /// elsewhere by then.
    private struct Folder {
        let item: ItemPath
        /// Its path in the archive.
        let path: String
        let identity: Identity
        /// Still to pack, last first.
        var names: [String]
        /// Packed; equal for names that differ only in their Unicode form, which the archive does not keep apart.
        var used: Set<String> = []
    }

    private enum Added {
        case complete
        case folder(Folder)
    }

    /// Bound at the start: another item at the path later is not the one the user chose.
    private struct Source {
        let item: ItemPath
        let name: String
        let identity: Identity
    }

    /// The archive's name without ".zip" when several items go into it.
    private let severalName: String
    private var sources: [Source] = []
    private var target: TargetFolder?
    /// The archive's name while it is free, and where it would lie: what a failure of the archive names.
    private var archiveName = ""
    private var shown = URL(fileURLWithPath: "/")
    private var writer: ZipWriter?
    /// The folder last used, open.
    private var current: (identity: Identity, fd: Int32)?
    private var packed = 0
    private var topNames: Set<String> = []

    init(
        _ items: [URL], severalName: String, environment: OperationEnvironment, control: OperationControl,
        decider: TransferDecider, hooks: Hooks = Hooks(), progress: @escaping (TransferProgress) -> Void
    ) {
        self.severalName = severalName
        super.init(items, environment: environment, control: control, decider: decider, hooks: hooks, progress: progress)
    }

    deinit { if let current { close(current.fd) } }

    override var action: UndoEntry.Action { .pack(packed) }

    /// "a.txt" becomes "a.zip"; a folder and a name without a usable extension stay whole.
    static func archiveName(of name: String, isFolder: Bool) -> String {
        FileNames.split(name, isFolder: isFolder).base + ".zip"
    }

    // MARK: - Before the start

    override func look() throws -> (items: Int, bytes: Int64) {
        guard let first = items.first else { throw NothingLeft() }
        let target = try target(first.deletingLastPathComponent())
        self.target = target
        var found = try lookAtSources()
        // Chosen alone, a "._x" is what the user wants; beside its chosen `x` it is only the attributes.
        for (folder, chosen) in Dictionary(grouping: found, by: { $0.folderPath }) {
            let attributes = FileChecks.attributeFiles(in: folder, among: chosen.map { $0.name })
            found.removeAll { $0.folderPath == folder && attributes.contains($0.name) }
        }
        let leftOut = found.filter { Self.isLeftOut($0.name, $0.info) }
        found.removeAll { Self.isLeftOut($0.name, $0.info) }
        guard let only = found.first else {
            // Nothing but what is never packed was chosen: no archive without entries, and the user learns why.
            outcome.skipped += leftOut.map(\.item.url)
            throw NothingLeft()
        }
        archiveName =
            found.count == 1
            ? Self.archiveName(of: only.name, isFolder: FileChecks.isFolder(only.info)) : severalName + ".zip"
        shown = target.item.child(archiveName).url
        // Known now, not after an hour of packing.
        if FileChecks.info(target.item.child(archiveName).path) == nil, errno == ENAMETOOLONG {
            throw FileFailure(url: shown, reason: .nameTooLong)
        }
        sources = found.map { Source(item: $0.item, name: $0.name, identity: Identity($0.info)) }
        return (sources.count, try found.reduce(0) { try $0 + size(of: $1.item.path) })
    }

    /// The Finder's notes about a folder (a folder of that name is the user's own), and half-written files of
    /// finderchen. Received files are the user's: their folder is packed.
    private static func isLeftOut(_ name: String, _ info: stat) -> Bool {
        name == ".DS_Store" && info.st_mode & S_IFMT == S_IFREG || PartialNames.isPartial(name)
    }

    /// The bytes that will be read. What cannot be read counts nothing here and is asked about later.
    private func size(of path: String) throws -> Int64 {
        var total: Int64 = 0
        var pending = [(path: path, name: "")]
        while let next = pending.popLast() {
            try control.checkpoint()
            guard let info = FileChecks.info(next.path), !Self.isLeftOut(next.name, info) else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFREG: total += Int64(info.st_size)
            case S_IFDIR:
                let names = OwnTree.names(in: next.path) ?? []
                let attributes = FileChecks.attributeFiles(in: next.path, among: names)
                pending += names.filter { !attributes.contains($0) }.map { (next.path + "/" + $0, $0) }
            default: break
            }
        }
        return total
    }

    // MARK: - Packing

    override func work() throws {
        guard let target else { return }
        try target.require()
        let (partial, output) = try OwnPartial.file(
            in: target.item, partials: environment.partials, retry: environment.ownStepRetry(control), shown: shown,
            left: { outcome.leftovers.append($0) })
        var isOpen = true
        do {
            defer { if isOpen { close(output) } }
            let writer = ZipWriter(fd: output, control: control, onBytes: { [unowned self] in addBytes($0) })
            self.writer = writer
            for source in sources {
                try target.require()
                try pack(source)
                countItem()
            }
            guard packed > 0 else { return discard(partial) }  // all skipped: no archive without entries
            try writing(nil) { try writer.finish() }
            isOpen = false
            // Network volumes report a failed write only here.
            guard close(output) == 0 else { throw FileFailure(url: shown, errno: errno) }
            let final = try place(
                partial.item.path, of: partial, in: target, as: archiveName, isFolder: false, shown: shown)
            partial.release()
            recordPlaced(final)
            outcome.packedCount = packed
        } catch {
            discard(partial)
            throw error
        }
    }

    private func pack(_ source: Source) throws {
        var expected = source.identity
        let added = try answering { () -> Added in
            guard let info = FileChecks.info(source.item.path) else { throw FileFailure(url: source.item.url, errno: errno) }
            guard Identity(info) == expected else {
                expected = Identity(info)  // "Nochmal" takes what is there now
                throw FileFailure(url: source.item.url, reason: .changed)
            }
            if topNames.contains(source.name) { throw FileFailure(url: source.item.url, reason: .taken) }
            return try add(source.item, info: info, path: source.name, dir: AT_FDCWD, name: source.item.path)
        }
        guard let added else {
            outcome.skipped.append(source.item.url)
            return
        }
        packed += 1
        topNames.insert(source.name)
        guard case .folder(let top) = added else { return }
        var folders = [top]  // a stack of our own: depth costs neither recursion nor descriptors
        while let last = folders.indices.last {
            guard let name = folders[last].names.popLast() else {
                folders.removeLast()
                continue
            }
            let folder = folders[last]
            guard try answering({ try directory(folder) }) != nil else {
                // No way back into it: what is packed stays, the rest was skipped with one answer.
                outcome.skipped += ([name] + folder.names.reversed()).map { folder.item.child($0).url }
                folders.removeLast()
                continue
            }
            switch try packChild(name, of: folder) {
            case nil: outcome.skipped.append(folder.item.child(name).url)
            case .complete: folders[last].used.insert(name)
            case .folder(let inner):
                folders[last].used.insert(name)
                folders.append(inner)
            }
        }
    }

    private func packChild(_ name: String, of folder: Folder) throws -> Added? {
        let item = folder.item.child(name)
        return try answering {
            let dir = try directory(folder)
            var info = stat()
            guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw FileFailure(url: item.url, errno: errno) }
            if folder.used.contains(name) { throw FileFailure(url: item.url, reason: .taken) }
            return try add(item, info: info, path: folder.path + "/" + name, dir: dir, name: name)
        }
    }

    /// Adds the item that `lstat` described as `info`; `name` is looked up in `dir`. When it throws, the archive is as
    /// before, so the item can be skipped or tried again.
    private func add(_ item: ItemPath, info: stat, path: String, dir: Int32, name: String) throws -> Added {
        let changed = FileFailure(url: item.url, reason: .changed)
        var added = Added.complete
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            // Without waiting: a pipe put in its place would otherwise block for ever.
            let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw errno == ELOOP ? changed : FileFailure(url: item.url, errno: errno) }
            defer { close(fd) }
            var now = stat()
            guard fstat(fd, &now) == 0, now.st_mode & S_IFMT == S_IFREG, Identity(now) == Identity(info) else { throw changed }
            try writing(item.url) {
                try writer?.addFile(
                    path, from: fd, size: UInt64(max(now.st_size, 0)), modified: Self.modified(now), mode: Self.mode(now))
            }
        case S_IFLNK:
            var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = readlinkat(dir, name, &buffer, buffer.count)
            guard count >= 0 else { throw errno == EINVAL ? changed : FileFailure(url: item.url, errno: errno) }
            // Never packed with another text than it has.
            guard let text = String(validating: buffer.prefix(count), as: UTF8.self) else {
                throw FileFailure(url: item.url, reason: .invalidName)
            }
            try writing(item.url) {
                try writer?.addLink(path, target: text, modified: Self.modified(info), mode: Self.mode(info))
            }
        case S_IFDIR:
            let listed = try FileChecks.list(item, expected: Identity(info))
            let attributes = FileChecks.attributeFiles(in: item.path, among: listed.map(\.name))
            let names = listed.filter {
                !Self.isLeftOut($0.name, $0.info) && !attributes.contains($0.name)
            }.map(\.name)
            try writing(item.url) { try writer?.addFolder(path, modified: Self.modified(info), mode: Self.mode(info)) }
            added = .folder(Folder(item: item, path: path, identity: Identity(info), names: names.reversed()))
        default:
            throw FileFailure(url: item.url, reason: .unsupportedKind)
        }
        hooks.afterItem?()
        return added
    }

    /// The folder, open, and still the one that was listed. Only one is open at a time.
    private func directory(_ folder: Folder) throws -> Int32 {
        if let current, current.identity == folder.identity { return current.fd }
        if let current { close(current.fd) }
        current = nil
        let fd = open(folder.item.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw [ENOTDIR, ELOOP].contains(errno) ? FileFailure(url: folder.item.url, reason: .changed)
                : FileFailure(url: folder.item.url, errno: errno)
        }
        var info = stat()
        guard fstat(fd, &info) == 0, Identity(info) == folder.identity else {
            close(fd)
            throw FileFailure(url: folder.item.url, reason: .changed)
        }
        current = (folder.identity, fd)
        return fd
    }

    /// Tells what the source did, which is asked about, from what the archive did, which ends the job.
    private func writing(_ source: URL?, _ body: () throws -> Void) throws {
        do {
            try body()
        } catch let error as ZipWriteError {
            let source = source ?? shown
            switch error {
            case .sourceUnreadable(let code): throw FileFailure(url: source, errno: code)
            case .sourceChanged: throw FileFailure(url: source, reason: .changed)
            case .badName: throw FileFailure(url: source, reason: .invalidName)
            case .archiveUnwritable(let code): throw ArchiveUnwritable(failure: FileFailure(url: shown, errno: code))
            case .notSeekable, .finished: throw ArchiveUnwritable(failure: FileFailure(url: shown, reason: .other(0)))
            }
        }
    }

    private static func modified(_ info: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
    }

    private static func mode(_ info: stat) -> UInt16 { UInt16(info.st_mode & 0o7777) }
}
