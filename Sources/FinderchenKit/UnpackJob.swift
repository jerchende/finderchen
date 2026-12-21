import Darwin
import Foundation

/// Unpacks archives one after the other, each beside itself: a single item under its own name, more in a folder named
/// after the archive. An archive is unpacked whole or not at all; one that is refused is named with the reason, and
/// the others go on. The archives themselves are only read.
final class UnpackJob: ArchiveJob, @unchecked Sendable {
    /// The archive is no longer the file its plan was made of.
    private struct ArchiveChanged: Error {}

    private final class Archive {
        let item: ItemPath
        /// Its name as stored.
        let name: String
        let target: TargetFolder
        let plan: ArchivePlan
        private let stamp: FileStamp
        private var fd: Int32?

        init(
            _ item: ItemPath, name: String, target: TargetFolder, plan: (Int32, UInt64) throws -> ArchivePlan
        ) throws {
            self.item = item
            self.name = name
            self.target = target
            let (fd, stamp) = try Self.open(item)
            do {
                self.plan = try plan(fd, UInt64(max(stamp.size, 0)))
            } catch {
                close(fd)
                throw error
            }
            self.fd = fd
            self.stamp = stamp
        }

        deinit { letGo() }

        /// A link is not the archive it points to, and nothing else is ever opened that may block or act.
        private static func open(_ item: ItemPath) throws -> (Int32, FileStamp) {
            guard let info = FileChecks.info(item.path) else { throw FileFailure(url: item.url, errno: errno) }
            guard info.st_mode & S_IFMT == S_IFREG else { throw FileFailure(url: item.url, reason: .unsupportedKind) }
            let fd = Darwin.open(item.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw FileFailure(url: item.url, errno: errno) }
            var now = stat()
            guard fstat(fd, &now) == 0, Identity(now) == Identity(info), now.st_mode & S_IFMT == S_IFREG else {
                close(fd)
                throw FileFailure(url: item.url, reason: .changed)
            }
            return (fd, FileStamp(now))
        }

        /// Closes it; the archive is opened again when it is needed.
        func letGo() {
            if let fd { close(fd) }
            fd = nil
        }

        func descriptor() throws -> Int32 {
            if let fd { return fd }
            let (fd, stamp) = try Self.open(item)
            self.fd = fd
            guard isSame(stamp) else { throw ArchiveChanged() }
            return fd
        }

        /// Identity, size and date (decision 31), at the path and of the open file. `nil` when it is the same.
        func change() -> FileFailure? {
            guard let info = FileChecks.info(item.path) else { return FileFailure(url: item.url, errno: errno) }
            var own = info
            guard isSame(FileStamp(info)), fd.map({ fstat($0, &own) == 0 }) ?? true, isSame(FileStamp(own)) else {
                return FileFailure(url: item.url, reason: .changed)
            }
            return nil
        }

        private func isSame(_ other: FileStamp) -> Bool {
            other.device == stamp.device && other.inode == stamp.inode && other.size == stamp.size
                && other.modifiedSeconds == stamp.modifiedSeconds && other.modifiedNanoseconds == stamp.modifiedNanoseconds
        }
    }

    /// Archives kept open from the start; those of a larger selection are opened again, so that it does not use up the
    /// descriptors of the app.
    private static let maxOpen = 32

    private var archives: [Archive] = []
    private var unpacked: Set<String> = []
    /// Bytes free at a path; tests replace it.
    var freeBytes: (String) -> Int64? = { Volumes.freeBytes(of: URL(fileURLWithPath: $0)) }

    override var action: UndoEntry.Action { .unpack(outcome.placed.count) }

    /// "Fotos.zip" becomes "Fotos". A name that would be none, or lead elsewhere, stays whole and gets a number, because
    /// the archive has it.
    static func folderName(for archive: String) -> String {
        let bytes = Array(archive.utf8)
        guard String(decoding: bytes.suffix(4), as: UTF8.self).lowercased() == ".zip" else { return archive }
        let base = String(decoding: bytes.dropLast(4), as: UTF8.self)
        return ArchivePlan.isSafe(base) ? base : archive
    }

    override func outcome(endedBy error: Error) -> OperationOutcome {
        var outcome = super.outcome(endedBy: error)
        let settled = Set((outcome.skipped + outcome.archiveRefusals.map(\.archive)).map(\.path)).union(unpacked)
        outcome.notUnpacked = JobReport.unique(items).filter { !settled.contains($0.path) }
        return outcome
    }

    // MARK: - Before the start

    override func look() throws -> (items: Int, bytes: Int64) {
        var targets: [String: TargetFolder] = [:]
        var bytes: Int64 = 0
        for source in try lookAtSources() {
            let folder = source.item.url.deletingLastPathComponent()
            let target = try targets[folder.path] ?? target(folder)
            targets[folder.path] = target
            guard let archive = try examine(source.item, name: source.name, target: target) else { continue }
            if archives.count >= Self.maxOpen { archive.letGo() }
            archives.append(archive)
            bytes = bytes.addingReportingOverflow(archive.plan.totalBytes).partialValue
        }
        guard !archives.isEmpty else { throw NothingLeft() }
        return (archives.count, max(bytes, 0))
    }

    /// Opens the archive as it is now and plans it; `nil` when it was skipped or refused, which the outcome says.
    private func examine(_ item: ItemPath, name: String, target: TargetFolder) throws -> Archive? {
        do {
            let archive = try answering {
                try Archive(item, name: name, target: target) { fd, size in
                    do {
                        let directory = try ZipDirectory.read(fd: fd, size: size)
                        return try ArchivePlan.make(directory, free: freeBytes(target.item.path), control: control)
                    } catch let error as POSIXError {
                        throw FileFailure(url: item.url, errno: error.code.rawValue)
                    }
                }
            }
            if archive == nil { outcome.skipped.append(item.url) }
            return archive
        } catch let damage as ZipDamage {
            refuse(item, .init(damage))
        } catch let reason as ArchiveRefusal.Reason {
            refuse(item, reason)
        }
        return nil
    }

    private func refuse(_ item: ItemPath, _ reason: ArchiveRefusal.Reason) {
        outcome.archiveRefusals.append(ArchiveRefusal(archive: item.url, reason: reason))
    }

    // MARK: - Unpacking

    override func work() throws {
        archives.reverse()
        while let archive = archives.popLast() {  // its plan and descriptor go with it
            try unpack(archive)
            countItem()
        }
    }

    private func unpack(_ planned: Archive) throws {
        var archive = planned
        while true {
            try control.checkpoint()
            // Before the archive: it lies in this folder, and is gone or another one when that was replaced.
            try archive.target.require()
            if let change = archive.change() {
                if case .skip = try ask(change) { return outcome.skipped.append(archive.item.url) }
                // "Nochmal" takes the archive that is there now, with a plan of its own.
                guard let fresh = try examine(archive.item, name: archive.name, target: archive.target) else { return }
                archive = fresh
                continue
            }
            do {
                return try unpackUnchanged(archive)
            } catch is ArchiveChanged {
                continue  // nothing of it is left, and the look above asks
            } catch let reason as ArchiveRefusal.Reason {
                return refuse(archive.item, reason)
            }
        }
    }

    private func unpackUnchanged(_ archive: Archive) throws {
        let fd = try archive.descriptor()
        let quarantine = try Self.quarantine(of: fd, archive.item.url)
        try archive.plan.requireSpace(free: freeBytes(archive.target.item.path))
        let partial = try OwnPartial.folder(
            in: archive.target.item, partials: environment.partials, retry: environment.ownStepRetry(control),
            shown: archive.item.url, left: { outcome.leftovers.append($0) })
        var written: Int64 = 0
        let count = { (amount: Int64) in
            written += amount
            self.addBytes(amount)
        }
        let final: ItemPath
        do {
            var plan = archive.plan
            if keepsAttributesInFiles(partial.fd) {
                plan = try plan.withoutAttributeFiles(isMarked: quarantine != nil) {
                    try ZipData.start(of: $0, count: 4, from: fd, control: control) == [0x00, 0x05, 0x16, 0x07]
                }
                count(archive.plan.totalBytes - plan.totalBytes)
            }
            var extractor = ArchiveExtractor(control: control, onBytes: count, afterItem: hooks.afterItem)
            if let makeLink = hooks.makeLink { extractor.makeLink = makeLink }
            try extractor.extract(plan, archive: fd, into: partial.fd, quarantine: quarantine)
            // What was read while the file changed is no archive the user had.
            guard archive.change() == nil else { throw ArchiveChanged() }
            final = try place(partial, of: archive, quarantine: quarantine)
        } catch {
            discard(partial)
            count(-written)
            throw reason(error, for: archive)
        }
        recordPlaced(final)
        unpacked.insert(archive.item.path)
    }

    private func place(_ partial: OwnPartial, of archive: Archive, quarantine: Data?) throws -> ItemPath {
        let target = archive.target
        let isFolder = { (name: String, path: String) in
            FileChecks.info(path).map { FileChecks.kind(named: name, info: $0) == .folder } ?? false
        }
        if archive.plan.topLevel.count == 1, let only = archive.plan.topLevel.first {
            let path = partial.item.child(only).path
            let final = try place(
                path, of: partial, in: target, as: only, isFolder: isFolder(only, path), shown: archive.item.url)
            discard(partial)  // empty now
            return final
        }
        // The provisional folder becomes the final one: marked and with the usual rights before it can be seen.
        if let quarantine {
            let status = quarantine.withUnsafeBytes {
                fsetxattr(partial.fd, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0)
            }
            guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        guard fchmod(partial.fd, try FileChecks.usualFolderMode(in: partial.fd)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let name = Self.folderName(for: archive.name)
        let final = try place(
            partial.item.path, of: partial, in: target, as: name, isFolder: isFolder(name, partial.item.path),
            shown: archive.item.url)
        partial.release()
        return final
    }

    /// An error of the reader or the extractor, which carry no path, as what the job says about this archive.
    private func reason(_ error: Error, for archive: Archive) -> Error {
        if let failure = error as? FileFailure, failure.reason == .nameTooLong {
            // The archive's fault as well: its item is taken here, and with a number the name does not fit.
            return ArchiveRefusal.Reason.nameTooLong(failure.url.lastPathComponent)
        }
        if error is Cancelled || error is FileFailure || error is ArchiveRefusal.Reason { return error }
        if archive.change() != nil { return ArchiveChanged() }  // also the cause of damage that was not there before
        if let link = error as? ArchiveExtractor.LinkNotStorable { return ArchiveRefusal.Reason.linkNotStorable(link.path) }
        if let damage = error as? ZipDamage { return ArchiveRefusal.Reason(damage) }
        guard let error = error as? POSIXError else { return error }
        let code = error.code.rawValue
        // The volume did not take a name of the archive: only this archive is refused.
        if let path = error.userInfo[NSFilePathErrorKey] as? String {
            switch code {
            case ENAMETOOLONG: return ArchiveRefusal.Reason.nameTooLong(path)
            case EEXIST, EINVAL, EILSEQ: return ArchiveRefusal.Reason.nameNotStorable(path)
            default: break  // a full disk, missing rights: the next archive would meet them too
            }
        }
        switch code {
        case EEXIST, EINVAL, EILSEQ, ENAMETOOLONG:
            // Not about a name; what a `FileFailure` says of these codes would be false of the archive.
            FailureLog.failed(#fileID, #line, errno: code, path: archive.item.path)
            return FileFailure(url: archive.item.url, reason: .other(code))
        case ENOENT, ESTALE, ELOOP, ENOTDIR:
            // Someone replaced one of our folders: nothing is wrong with the archive or its drive.
            FailureLog.failed(#fileID, #line, errno: code, path: archive.item.path)
            return FileFailure(url: archive.item.url, reason: .other(0))
        default:
            return FileFailure(url: archive.item.url, errno: code)
        }
    }

    /// The archive's mark as downloaded, read from the file that is unpacked. `nil` only when it has none or its volume
    /// keeps no attributes; anything else ends the job, because Gatekeeper would not look at the programs.
    static func quarantine(of fd: Int32, _ archive: URL) throws -> Data? {
        let name = "com.apple.quarantine"
        while true {
            let size = fgetxattr(fd, name, nil, 0, 0, 0)
            var bytes = [UInt8](repeating: 0, count: max(size, 0))
            let count = size <= 0 ? size : fgetxattr(fd, name, &bytes, bytes.count, 0, 0)
            if count >= 0 { return Data(bytes.prefix(count)) }
            switch errno {
            case ENOATTR, ENOTSUP, EOPNOTSUPP: return nil
            case ERANGE: continue  // it grew between the two calls
            default: throw FileFailure(url: archive, errno: errno)
            }
        }
    }
}
