import Darwin
import Foundation

/// The entries of a ZIP archive, from its central directory, each checked against its local header.
///
/// Every number in the archive is untrusted: ranges are checked against the file's size before anything is
/// read, sums cannot overflow, and nothing is allocated by a count from the archive beyond what the file's
/// size allows. Faithful, not judging: entries with unsafe or duplicate names are reported as they are.
public struct ZipDirectory: Sendable {
    public let entries: [ZipEntry]

    /// Reads the directory of the archive that fills the first `size` bytes of `fd` (the caller's `fstat`).
    /// More than `maxEntries` entries, claimed or found, or a directory of more than `maxDirectorySize` bytes
    /// throw `.tooManyEntries` before memory is spent on them. Both limits are needed: the entries take several
    /// times the directory's size, and few entries with long names make a large directory.
    /// Reads with `pread` only, never at or past `size`; does not use or move the file position and does not
    /// close `fd`. Throws `ZipDamage` for a damaged or unsupported archive, `POSIXError` when reading fails.
    ///
    /// Bytes after the end record are accepted when no end record reaches the end of the file and exactly one
    /// names a directory: not empty, in the file before the record, starting with a directory entry.
    ///
    /// Besides the format's own rules it rejects as `.badHeader`: two end records that both reach the end of
    /// the file, or two that both name a directory when none reaches it (readers would disagree which one
    /// counts), several disks, a local header that disagrees with the directory, and entries whose bytes overlap
    /// each other or reach into the directory.
    public static func read(
        fd: Int32, size: UInt64, maxEntries: Int = 1_000_000, maxDirectorySize: UInt64 = 256 << 20
    ) throws -> ZipDirectory {
        try read(fd: fd, size: size, maxEntries: maxEntries, maxDirectorySize: maxDirectorySize, onRead: nil)
    }

    /// `onRead`: tests only, gets the offset and length of every `pread`.
    static func read(
        fd: Int32, size: UInt64, maxEntries: Int = 1_000_000, maxDirectorySize: UInt64 = 256 << 20,
        onRead: ((UInt64, Int) -> Void)?
    ) throws -> ZipDirectory {
        var source = ArchiveSource(fd: fd, size: size)
        source.onRead = onRead
        let location = try DirectoryLocation.find(in: &source)
        let limit = UInt64(max(maxEntries, 0))
        guard location.count <= limit, location.size <= maxDirectorySize else { throw ZipDamage.tooManyEntries }
        let entries = try centralEntries(at: location, in: &source, maxEntries: Int(limit), dosTime: DOSTime())
        try checkPlacement(of: entries, before: location.offset, in: &source)
        return ZipDirectory(entries: entries)
    }

    private static func centralEntries(
        at location: DirectoryLocation, in source: inout ArchiveSource, maxEntries: Int, dosTime: DOSTime
    ) throws -> [ZipEntry] {
        let directoryEnd = location.offset + location.size  // checked by `find`
        var entries: [ZipEntry] = []
        // Never by the count the archive claims alone: the records that are really there make the list grow.
        entries.reserveCapacity(
            Int(min(location.count, location.size / ZipFormat.centralHeaderSize, 1 << 16, UInt64(maxEntries))))
        var cursor = location.offset
        while cursor < directoryEnd {
            // Counted in the records themselves, whatever the end record claims, before one more is kept.
            guard entries.count < maxEntries else { throw ZipDamage.tooManyEntries }
            let fixedEnd = try rangeEnd(cursor, ZipFormat.centralHeaderSize, within: directoryEnd, else: .badHeader)
            var header = FieldReader(try source.bytes(at: cursor, count: ZipFormat.centralHeaderSize))
            guard try header.u32() == ZipFormat.centralHeader else { throw ZipDamage.badHeader }
            let madeBy = try header.u16()
            try header.skip(2)  // version needed
            let flags = try header.u16()
            let method = try header.u16()
            let time = try header.u16()
            let date = try header.u16()
            let crc = try header.u32()
            let compressed32 = try header.u32()
            let size32 = try header.u32()
            let nameLength = Int(try header.u16())
            let extraLength = Int(try header.u16())
            let commentLength = Int(try header.u16())
            let disk16 = try header.u16()
            try header.skip(2)  // internal attributes
            let external = try header.u32()
            let offset32 = try header.u32()

            let variableLength = UInt64(nameLength + extraLength)
            cursor = try rangeEnd(fixedEnd, variableLength + UInt64(commentLength), within: directoryEnd, else: .badHeader)
            let variable = try source.bytes(at: fixedEnd, count: variableLength)
            let rawName = Array(variable.prefix(nameLength))
            let extras = try extraFields(variable.dropFirst(nameLength))

            var size = UInt64(size32)
            var compressed = UInt64(compressed32)
            var offset = UInt64(offset32)
            var disk = UInt32(disk16)
            if size32 == .max || compressed32 == .max || offset32 == .max || disk16 == .max {
                // Only the fields whose header value is the marker are in the field, in this order.
                guard let field = extras.first(where: { $0.id == ZipFormat.zip64Extra }) else {
                    throw ZipDamage.badHeader
                }
                var reader = FieldReader(field.data)
                if size32 == .max { size = try reader.u64() }
                if compressed32 == .max { compressed = try reader.u64() }
                if offset32 == .max { offset = try reader.u64() }
                if disk16 == .max { disk = try reader.u32() }
            }
            guard disk == 0 else { throw ZipDamage.badHeader }

            // On bytes: a "/" may be part of a larger Swift Character (see `ZipEntry.pathParts`).
            var nameBytes = rawName[...]
            while nameBytes.last == 0x2F { nameBytes.removeLast() }
            let path = ZipNames.decode(Array(nameBytes))
            let unixMode =
                ZipFormat.unixHosts.contains(UInt8(madeBy >> 8)) ? UInt16(truncatingIfNeeded: external >> 16) : 0
            let kind: ZipEntry.Kind
            if rawName.last == 0x2F {
                kind = .folder
            } else if unixMode & 0o170000 == 0o120000 {
                kind = .link
            } else if unixMode & 0o170000 == 0o040000 {
                kind = .folder
            } else {
                kind = .file
            }

            entries.append(
                ZipEntry(
                    path: path, rawName: rawName, kind: kind, mode: unixMode == 0 ? nil : unixMode & 0o7777,
                    modified: modified(time: time, date: date, extras: extras, dosTime: dosTime), method: method, flags: flags,
                    crc: crc, compressedSize: compressed, size: size, localHeaderOffset: offset))
        }
        // Writers before ZIP64 let a count over 65,535 wrap around; the records themselves are what counts.
        let count = UInt64(entries.count)
        guard count == location.count || (!location.isZip64 && count & 0xFFFF == location.count) else {
            throw ZipDamage.badHeader
        }
        return entries
    }

    /// The modification time (UTC, seconds since 1970 read unsigned like Info-ZIP) of the extended timestamp,
    /// else of Info-ZIP's older Unix field (which `ditto` writes), else the DOS time as local time.
    private static func modified(
        time: UInt16, date: UInt16, extras: [(id: UInt16, data: ArraySlice<UInt8>)], dosTime: DOSTime
    ) -> Date {
        if let field = extras.first(where: { $0.id == ZipFormat.timestampExtra }) {
            var reader = FieldReader(field.data)
            if let flags = try? reader.take(1).first, flags & 1 != 0, let seconds = try? reader.u32() {
                return Date(timeIntervalSince1970: TimeInterval(seconds))
            }
        }
        if let field = extras.first(where: { $0.id == ZipFormat.unixExtra }) {
            var reader = FieldReader(field.data)
            if (try? reader.skip(4)) != nil, let seconds = try? reader.u32() {
                return Date(timeIntervalSince1970: TimeInterval(seconds))
            }
        }
        return dosTime.date(time: time, date: date)
    }

    /// Every entry's local header matches the directory, and its header and data lie before the directory
    /// without overlapping another entry's.
    private static func checkPlacement(
        of entries: [ZipEntry], before directoryStart: UInt64, in source: inout ArchiveSource
    ) throws {
        var ranges: [(start: UInt64, end: UInt64)] = []
        ranges.reserveCapacity(entries.count)
        for entry in entries.sorted(by: { $0.localHeaderOffset < $1.localHeaderOffset }) {
            let dataStart = try LocalHeader.dataStart(of: entry, in: &source)
            let dataEnd = try rangeEnd(dataStart, entry.compressedSize, within: source.size, else: .truncated)
            guard dataEnd <= directoryStart else { throw ZipDamage.badHeader }
            ranges.append((entry.localHeaderOffset, dataEnd))
        }
        for index in ranges.indices.dropFirst() where ranges[index].start < ranges[index - 1].end {
            throw ZipDamage.badHeader
        }
    }
}

/// Where the central directory lies, from the end record and, for ZIP64, its locator and record.
struct DirectoryLocation {
    let offset: UInt64
    let size: UInt64
    let count: UInt64
    let isZip64: Bool

    static func find(in source: inout ArchiveSource) throws -> DirectoryLocation {
        guard source.size >= ZipFormat.endRecordSize else { throw ZipDamage.noDirectory }
        // The end record is the last 22 bytes plus a comment of up to 65,535 bytes.
        let tailLength = min(source.size, ZipFormat.endRecordSize + 0xFFFF)
        let tailStart = source.size - tailLength
        let tail = Array(try source.bytes(at: tailStart, count: tailLength))
        // Records whose comment reaches exactly to the end of the file, and others that fit inside it.
        var exact: [Int] = []
        var inside: [Int] = []
        var index = tail.count - Int(ZipFormat.endRecordSize)
        while index >= 0 {
            if tail[index] == 0x50, tail[index + 1] == 0x4b, tail[index + 2] == 0x05, tail[index + 3] == 0x06 {
                let end = index + Int(ZipFormat.endRecordSize) + (Int(tail[index + 20]) | Int(tail[index + 21]) << 8)
                if end == tail.count { exact.append(index) } else if end < tail.count { inside.append(index) }
            }
            index -= 1
        }
        // A second record that also reaches the end hides in the first one's comment: an archive that shows
        // other readers other contents.
        guard exact.count <= 1 else { throw ZipDamage.badHeader }
        if let recordIndex = exact.first {
            return try location(ofRecordAt: recordIndex, in: tail, tailStart: tailStart, source: &source)
        }
        // Bytes after the end record (padding, a signature): taken only when exactly one record's directory lies
        // in the file before it, is not empty and starts like one. Ranges alone would not do: the end record of a
        // ZIP stored inside the archive counts from its own start, so its small numbers fit almost anywhere.
        var fitting: [DirectoryLocation] = []
        for recordIndex in inside {
            do {
                let candidate = try location(
                    ofRecordAt: recordIndex, in: tail, tailStart: tailStart, source: &source)
                guard candidate.size > 0 else { continue }
                var start = FieldReader(try source.exactBytes(at: candidate.offset, count: 4)[...])
                guard try start.u32() == ZipFormat.centralHeader else { continue }
                fitting.append(candidate)
            } catch is ZipDamage {
                continue
            }
            guard fitting.count == 1 else { throw ZipDamage.badHeader }
        }
        guard let location = fitting.first else { throw ZipDamage.noDirectory }
        return location
    }

    /// The directory that the end record at `recordIndex` of `tail` names, checked to lie before the record.
    private static func location(
        ofRecordAt recordIndex: Int, in tail: [UInt8], tailStart: UInt64, source: inout ArchiveSource
    ) throws -> DirectoryLocation {
        let recordOffset = tailStart + UInt64(recordIndex)
        var record = FieldReader(tail[recordIndex..<recordIndex + Int(ZipFormat.endRecordSize)])
        try record.skip(4)
        let disk = try record.u16()
        let directoryDisk = try record.u16()
        let countOnDisk = try record.u16()
        let count = try record.u16()
        let directorySize = try record.u32()
        let directoryOffset = try record.u32()

        let location: DirectoryLocation
        let limit: UInt64
        if let zip64 = try zip64Location(before: recordOffset, in: &source) {
            guard disk == 0 || disk == .max, directoryDisk == 0 || directoryDisk == .max else {
                throw ZipDamage.badHeader
            }
            (location, limit) = zip64
        } else {
            guard disk == 0, directoryDisk == 0, countOnDisk == count else { throw ZipDamage.badHeader }
            location = DirectoryLocation(
                offset: UInt64(directoryOffset), size: UInt64(directorySize), count: UInt64(count), isZip64: false)
            limit = recordOffset
        }
        let directoryEnd = try rangeEnd(location.offset, location.size, within: source.size, else: .truncated)
        guard directoryEnd <= limit else { throw ZipDamage.badHeader }
        return location
    }

    /// The ZIP64 end record named by the locator right before the end record, and the offset the directory must
    /// end before; `nil` without a locator.
    private static func zip64Location(before recordOffset: UInt64, in source: inout ArchiveSource) throws
        -> (DirectoryLocation, UInt64)?
    {
        guard recordOffset >= ZipFormat.zip64LocatorSize else { return nil }
        let locatorOffset = recordOffset - ZipFormat.zip64LocatorSize
        // Exact reads: many false end records in the tail would each move a window to the ZIP64 record and back.
        var locator = FieldReader(try source.exactBytes(at: locatorOffset, count: ZipFormat.zip64LocatorSize)[...])
        guard try locator.u32() == ZipFormat.zip64Locator else { return nil }
        let recordDisk = try locator.u32()
        let zip64Offset = try locator.u64()
        let disks = try locator.u32()
        guard recordDisk == 0, disks <= 1 else { throw ZipDamage.badHeader }

        let fixedEnd = try rangeEnd(zip64Offset, ZipFormat.zip64EndRecordSize, within: source.size, else: .truncated)
        guard fixedEnd <= locatorOffset else { throw ZipDamage.badHeader }
        var record = FieldReader(try source.exactBytes(at: zip64Offset, count: ZipFormat.zip64EndRecordSize)[...])
        guard try record.u32() == ZipFormat.zip64EndRecord else { throw ZipDamage.badHeader }
        let recordSize = try record.u64()
        guard recordSize >= ZipFormat.zip64EndRecordSize - 12 else { throw ZipDamage.badHeader }
        _ = try rangeEnd(zip64Offset + 12, recordSize, within: locatorOffset, else: .badHeader)
        try record.skip(4)  // versions
        let disk = try record.u32()
        let directoryDisk = try record.u32()
        let countOnDisk = try record.u64()
        let count = try record.u64()
        let directorySize = try record.u64()
        let directoryOffset = try record.u64()
        guard disk == 0, directoryDisk == 0, countOnDisk == count else { throw ZipDamage.badHeader }
        let location = DirectoryLocation(
            offset: directoryOffset, size: directorySize, count: count, isZip64: true)
        return (location, zip64Offset)
    }
}

/// The local header in front of an entry's data.
enum LocalHeader {
    /// Where the entry's data starts, after checking that the local header names the same entry: same name
    /// bytes, method and encryption, and, without a data descriptor, the same CRC and sizes.
    static func dataStart(of entry: ZipEntry, in source: inout ArchiveSource) throws -> UInt64 {
        let offset = entry.localHeaderOffset
        let fixedEnd = try rangeEnd(offset, ZipFormat.localHeaderSize, within: source.size, else: .truncated)
        var header = FieldReader(try source.exactBytes(at: offset, count: ZipFormat.localHeaderSize)[...])
        guard try header.u32() == ZipFormat.localHeader else { throw ZipDamage.badHeader }
        try header.skip(2)  // version needed
        let flags = try header.u16()
        let method = try header.u16()
        try header.skip(4)  // time and date: the directory's count
        let crc = try header.u32()
        let compressed32 = try header.u32()
        let size32 = try header.u32()
        let nameLength = Int(try header.u16())
        let extraLength = Int(try header.u16())

        let variableLength = UInt64(nameLength + extraLength)
        let dataStart = try rangeEnd(fixedEnd, variableLength, within: source.size, else: .truncated)
        let variable = try source.exactBytes(at: fixedEnd, count: variableLength)[...]
        guard variable.prefix(nameLength).elementsEqual(entry.rawName), method == entry.method,
            flags & 0x0041 == entry.flags & 0x0041
        else { throw ZipDamage.badHeader }

        if flags & ZipFormat.descriptorFlag == 0 {
            var size = UInt64(size32)
            var compressed = UInt64(compressed32)
            if size32 == .max || compressed32 == .max {
                let extras = try extraFields(variable.dropFirst(nameLength))
                guard let field = extras.first(where: { $0.id == ZipFormat.zip64Extra }) else {
                    throw ZipDamage.badHeader
                }
                var reader = FieldReader(field.data)
                if size32 == .max { size = try reader.u64() }
                if compressed32 == .max { compressed = try reader.u64() }
            }
            guard crc == entry.crc, size == entry.size, compressed == entry.compressedSize else {
                throw ZipDamage.badHeader
            }
        }
        return dataStart
    }
}

/// Bytes of an archive by offset, never at or past `size`: through a window for records that lie side by side
/// (the directory), exactly as asked for records spread over the archive (local headers, ZIP64 end records).
/// Callers ask for small counts only (a header with its name and extra fields).
struct ArchiveSource {
    let fd: Int32
    let size: UInt64
    private var window: [UInt8] = []
    private var windowStart: UInt64 = 0
    private static let windowSize: UInt64 = 64 * 1024
    var onRead: ((UInt64, Int) -> Void)?

    init(fd: Int32, size: UInt64) {
        self.fd = fd
        self.size = size
    }

    /// Exactly these bytes, without the window: a record costs what it holds, not 64 KB.
    func exactBytes(at offset: UInt64, count: UInt64) throws -> [UInt8] {
        _ = try rangeEnd(offset, count, within: size, else: .truncated)
        onRead?(offset, Int(count))
        var bytes = [UInt8](repeating: 0, count: Int(count))
        let read = try bytes.withUnsafeMutableBytes { try preadAll(fd, $0, at: offset) }
        guard read == bytes.count else { throw ZipDamage.truncated }
        return bytes
    }

    /// Throws `.truncated` for a range past `size`, and also when the file ends before `size`.
    mutating func bytes(at offset: UInt64, count: UInt64) throws -> ArraySlice<UInt8> {
        let end = try rangeEnd(offset, count, within: size, else: .truncated)
        if offset >= windowStart, end <= windowStart + UInt64(window.count) {
            let start = Int(offset - windowStart)
            return window[start..<start + Int(count)]
        }
        let length = Int(min(max(count, Self.windowSize), size - offset))
        onRead?(offset, length)
        var bytes = [UInt8](repeating: 0, count: length)
        let read = try bytes.withUnsafeMutableBytes { try preadAll(fd, $0, at: offset) }
        guard read == length else { throw ZipDamage.truncated }
        window = bytes
        windowStart = offset
        return window[0..<Int(count)]
    }
}

/// Reads up to `buffer.count` bytes at `offset` with `pread`; fewer only where the file ends. Throws
/// `POSIXError` when reading fails, `.truncated` for an offset no file can have.
func preadAll(_ fd: Int32, _ buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
    guard let base = buffer.baseAddress, let start = off_t(exactly: offset),
        start <= off_t.max - off_t(buffer.count)
    else {
        if buffer.isEmpty { return 0 }
        throw ZipDamage.truncated
    }
    var done = 0
    while done < buffer.count {
        let count = pread(fd, base + done, buffer.count - done, start + off_t(done))
        if count > 0 {
            done += count
        } else if count == 0 {
            break
        } else if errno != EINTR {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    return done
}
