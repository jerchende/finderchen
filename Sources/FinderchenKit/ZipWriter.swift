import Compression
import Darwin
import Foundation

/// Why a `ZipWriter` call failed.
public enum ZipWriteError: Error, Equatable, Sendable {
    /// The archive's descriptor cannot seek (a pipe, a socket): sizes are filled in by writing back into it.
    case notSeekable
    /// An entry path that is empty, absolute, has an empty, "." or ".." part or a NUL, or passes 65,535 bytes.
    case badName
    /// Reading the source failed with this errno. The archive is as before the call; the writer goes on.
    case sourceUnreadable(Int32)
    /// The source grew while it was read past what the entry's header can hold. The archive is as before the
    /// call; the writer goes on.
    case sourceChanged
    /// Writing the archive failed with this errno, or Compression failed (`EIO`, `ENOMEM`). The writer is
    /// unusable from then on and throws this again.
    case archiveUnwritable(Int32)
    /// `finish` was called already.
    case finished
}

/// Writes a ZIP archive that other programs read: names NFC with the UTF-8 flag, Unix modes and file types,
/// modification times as DOS time (local), extended timestamp (`0x5455`, UTC) and Info-ZIP's older Unix field
/// (`0x5855`, UTC, for `ditto`), ZIP64 where needed.
///
/// The archive is written from offset 0 of `fd` with `pwrite`; the file position is neither used nor moved,
/// and `fd` is not closed. Each file entry's sizes and CRC are filled in afterwards by writing back into its
/// local header, so there is no data descriptor and `fd` must be seekable. Synchronous, for one background
/// thread; `control.checkpoint()` before every entry and after every piece of 1 MB.
public final class ZipWriter {
    private let fd: Int32
    private let control: OperationControl
    private let onBytes: (Int64) -> Void
    private let zip64Threshold: UInt64

    /// Tests only: runs after each piece of a file right before the checkpoint.
    var betweenPieces: (() -> Void)?
    /// Tests only: the largest value a header field without ZIP64 holds (the format's is 0xFFFF_FFFE).
    var smallLimit: UInt64 = 0xFFFF_FFFE

    private var buffer: [UInt8] = []
    /// The archive offset of `buffer[0]`; everything before it is written.
    private var bufferStart: UInt64 = 0
    private var directory: [UInt8] = []
    private var count: UInt64 = 0
    private var checkedSeekable = false
    private var failure: ZipWriteError?
    private let input = UnsafeMutableRawBufferPointer.allocate(byteCount: ZipFormat.pieceSize, alignment: 1)
    private let dosTime = DOSTime()

    /// `onBytes` gets increments of source bytes read; an entry that fails gives its bytes back as a negative
    /// increment. ZIP64 fields are used for every value from `zip64Threshold` on (lower only in tests), and
    /// for the end records from 65,535 entries on.
    public init(
        fd: Int32, control: OperationControl, onBytes: @escaping (Int64) -> Void,
        zip64Threshold: UInt64 = 0xFFFF_0000
    ) {
        self.fd = fd
        self.control = control
        self.onBytes = onBytes
        self.zip64Threshold = zip64Threshold
        buffer.reserveCapacity(2 * ZipFormat.pieceSize)
    }

    deinit { input.deallocate() }

    private var end: UInt64 { bufferStart + UInt64(buffer.count) }

    public func addFolder(_ path: String, modified: Date, mode: UInt16) throws {
        try addComplete(path + "/", data: [], kind: S_IFDIR, modified: modified, mode: mode)
    }

    /// The link's own text as its data, stored, never what it points to.
    public func addLink(_ path: String, target: String, modified: Date, mode: UInt16) throws {
        try addComplete(path, data: Array(target.utf8), kind: S_IFLNK, modified: modified, mode: mode)
    }

    /// Packs what `source` holds when it is read, from offset 0 to its end, with `pread` (its position is
    /// neither used nor moved, it is not closed). `size` is what the caller saw: it chooses the header form and
    /// the method (an empty file is stored, others DEFLATE). A source that shrinks or grows while it is read is
    /// packed as read; one that grows past what the header form holds throws `.sourceChanged`. When this throws,
    /// the archive is as before the call.
    public func addFile(_ path: String, from source: Int32, size: UInt64, modified: Date, mode: UInt16) throws {
        try prepare()
        let method = size == 0 ? ZipFormat.stored : ZipFormat.deflated
        let start = end
        var header = try Header(
            path, method: method, kind: S_IFREG, mode: mode, modified: modified, offset: start,
            threshold: zip64Threshold, smallLimit: smallLimit, dosTime: dosTime)
        // The local header holds ZIP64 sizes when the file might not fit without, DEFLATE's growth included.
        let (bound, overflow) = size.addingReportingOverflow(size >> 8 + 1024)
        header.localZip64 = size >= zip64Threshold || overflow || bound > smallLimit
        var reported: Int64 = 0
        do {
            try append(header.local())
            try packData(of: source, size: size, into: &header, reported: &reported)
            // The same header again, now with CRC and sizes; its length does not change.
            if header.size > 0 || header.compressed > 0 { try patch(header.local(), at: start) }
            directory += header.central(threshold: zip64Threshold, smallLimit: smallLimit)
            count += 1
        } catch {
            if failure == nil { rollBack(to: start) }
            if reported != 0 { onBytes(-reported) }
            throw error
        }
    }

    /// Writes the central directory and the end records, and cuts the file after them.
    public func finish() throws {
        try prepare()
        let directoryOffset = end
        let directorySize = UInt64(directory.count)
        let needsZip64 =
            count >= 0xFFFF || [directoryOffset, directorySize].contains { $0 >= zip64Threshold || $0 > smallLimit }
        do {
            try append(directory)
            var record = FieldWriter()
            if needsZip64 {
                let zip64Offset = end
                record.u32(ZipFormat.zip64EndRecord)
                record.u64(ZipFormat.zip64EndRecordSize - 12)
                record.u16(Header.madeBy)
                record.u16(45)
                record.u32(0)  // this disk
                record.u32(0)  // disk of the directory
                record.u64(count)
                record.u64(count)
                record.u64(directorySize)
                record.u64(directoryOffset)
                record.u32(ZipFormat.zip64Locator)
                record.u32(0)
                record.u64(zip64Offset)
                record.u32(1)  // disks in all
            }
            let small = { (value: UInt64) -> UInt32 in needsZip64 ? .max : UInt32(value) }
            record.u32(ZipFormat.endRecord)
            record.u16(0)
            record.u16(0)
            record.u16(needsZip64 ? .max : UInt16(count))
            record.u16(needsZip64 ? .max : UInt16(count))
            record.u32(small(directorySize))
            record.u32(small(directoryOffset))
            record.u16(0)  // comment
            try append(record.bytes)
            try flush()
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw ZipWriteError.archiveUnwritable(errno) }
            if UInt64(max(info.st_size, 0)) > end, ftruncate(fd, off_t(end)) != 0 {
                throw ZipWriteError.archiveUnwritable(errno)
            }
        } catch let error as ZipWriteError {
            failure = error
            throw error
        }
        failure = .finished
    }

    // MARK: - Entries

    private func prepare() throws {
        if let failure { throw failure }
        if !checkedSeekable {
            if lseek(fd, 0, SEEK_CUR) < 0 {
                throw errno == ESPIPE ? ZipWriteError.notSeekable : ZipWriteError.archiveUnwritable(errno)
            }
            checkedSeekable = true
        }
        try control.checkpoint()
    }

    /// An entry whose data is known in advance: folder or link.
    private func addComplete(_ path: String, data: [UInt8], kind: mode_t, modified: Date, mode: UInt16) throws {
        try prepare()
        let start = end
        var header = try Header(
            path, method: ZipFormat.stored, kind: kind, mode: mode, modified: modified, offset: start,
            threshold: zip64Threshold, smallLimit: smallLimit, dosTime: dosTime)
        header.crc = ZipCRC.of(data)
        header.size = UInt64(data.count)
        header.compressed = header.size
        header.localZip64 = header.size >= zip64Threshold
        do {
            try append(header.local())
            try append(data)
        } catch {
            if failure == nil { rollBack(to: start) }
            throw error
        }
        directory += header.central(threshold: zip64Threshold, smallLimit: smallLimit)
        count += 1
    }

    private func packData(of source: Int32, size: UInt64, into header: inout Header, reported: inout Int64) throws {
        var stream: DeflateStream?
        if header.method == ZipFormat.deflated {
            do {
                stream = try DeflateStream(
                    COMPRESSION_STREAM_ENCODE, capacity: Int(min(UInt64(ZipFormat.pieceSize - 1024), size)) + 1024)
            } catch {
                throw broken(ENOMEM)
            }
        }
        var readOffset: UInt64 = 0
        while true {
            let count: Int
            do {
                count = try preadAll(source, input, at: readOffset)
            } catch let error as POSIXError {
                throw ZipWriteError.sourceUnreadable(error.code.rawValue)
            }
            let piece = UnsafeRawBufferPointer(rebasing: input[0..<count])
            readOffset += UInt64(count)
            header.size += UInt64(count)
            header.crc = ZipCRC.update(header.crc, piece)
            if let stream { try compress(piece, with: stream, finalize: count == 0, into: &header) } else {
                try append(piece)
                header.compressed += UInt64(count)
            }
            if !header.localZip64, header.size > smallLimit || header.compressed > smallLimit {
                throw ZipWriteError.sourceChanged
            }
            if count == 0 { return }
            reported += Int64(count)
            onBytes(Int64(count))
            betweenPieces?()
            try control.checkpoint()
        }
    }

    private func compress(
        _ piece: UnsafeRawBufferPointer, with stream: DeflateStream, finalize: Bool, into header: inout Header
    ) throws {
        var pending = piece
        while true {
            guard let step = stream.process(pending, room: stream.capacity, finalize: finalize) else {
                throw broken(EIO)
            }
            pending = UnsafeRawBufferPointer(rebasing: pending[step.consumed...])
            try append(UnsafeRawBufferPointer(start: stream.output, count: step.produced))
            header.compressed += UInt64(step.produced)
            if finalize ? step.ended : pending.isEmpty && step.produced < stream.capacity { return }
            if step.consumed == 0, step.produced == 0 { throw broken(EIO) }
        }
    }

    /// Makes the writer unusable with this errno and returns the error to throw.
    private func broken(_ code: Int32) -> ZipWriteError {
        let error = ZipWriteError.archiveUnwritable(code)
        failure = error
        return error
    }

    // MARK: - Output

    private func append(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try append($0) }
    }

    private func append(_ bytes: UnsafeRawBufferPointer) throws {
        buffer.append(contentsOf: bytes)
        if buffer.count >= ZipFormat.pieceSize { try flush() }
    }

    private func flush() throws {
        guard !buffer.isEmpty else { return }
        try write(buffer, at: bufferStart)
        bufferStart = end
        buffer.removeAll(keepingCapacity: true)
    }

    /// Overwrites bytes already appended.
    private func patch(_ bytes: [UInt8], at offset: UInt64) throws {
        if offset >= bufferStart {
            let start = Int(offset - bufferStart)
            buffer.replaceSubrange(start..<start + bytes.count, with: bytes)
        } else {
            if offset + UInt64(bytes.count) > bufferStart { try flush() }
            try write(bytes, at: offset)
        }
    }

    private func write(_ bytes: [UInt8], at offset: UInt64) throws {
        do {
            try bytes.withUnsafeBytes { try pwriteAll(fd, $0, at: offset) }
        } catch let error as POSIXError {
            throw broken(error.code.rawValue)
        }
    }

    /// Forgets everything from `offset` on; `finish` cuts off what was written there already.
    private func rollBack(to offset: UInt64) {
        if offset >= bufferStart {
            buffer.removeLast(Int(end - offset))
        } else {
            buffer.removeAll(keepingCapacity: true)
            bufferStart = offset
        }
    }
}

/// The fields one entry repeats in its local header and its central directory record.
private struct Header {
    /// Unix (3) as the host, so that readers take modes and types from the external attributes; APPNOTE 6.3.
    static let madeBy: UInt16 = 3 << 8 | 63

    let name: [UInt8]
    let flags: UInt16
    let method: UInt16
    let time: UInt16
    let date: UInt16
    let external: UInt32
    let timestampField: [UInt8]
    let offset: UInt64
    let offsetZip64: Bool
    var crc: UInt32 = 0
    var compressed: UInt64 = 0
    var size: UInt64 = 0
    /// Sizes in a ZIP64 field of the local header, chosen before the data is known.
    var localZip64 = false

    init(
        _ path: String, method: UInt16, kind: mode_t, mode: UInt16, modified: Date, offset: UInt64,
        threshold: UInt64, smallLimit: UInt64, dosTime: DOSTime
    ) throws {
        (name, flags) = ZipNames.encode(path)
        // On the bytes that go into the archive: a "/" may be part of a larger Swift Character.
        let parts = name.split(separator: 0x2F, omittingEmptySubsequences: false)
        let checked = kind == S_IFDIR ? parts.dropLast() : parts[...]
        let unsafe: [[UInt8]] = [[], [0x2E], [0x2E, 0x2E]]
        guard !name.contains(0), name.count <= 0xFFFF, !checked.isEmpty,
            checked.allSatisfy({ part in !unsafe.contains { part.elementsEqual($0) } })
        else { throw ZipWriteError.badName }
        self.method = method
        (time, date) = dosTime.fields(modified)
        let permissions = UInt32(mode & 0o7777)
        let dos: UInt32 = (kind == S_IFDIR ? 0x10 : 0) | (permissions & 0o200 == 0 ? 0x01 : 0)
        external = (UInt32(kind) | permissions) << 16 | dos
        let seconds = modified.timeIntervalSince1970.rounded(.down)
        timestampField = Header.timestampFields(
            seconds >= 0 && seconds <= TimeInterval(UInt32.max) ? UInt32(seconds) : nil)
        self.offset = offset
        offsetZip64 = offset >= threshold || offset > smallLimit
    }

    private func versionNeeded(zip64: Bool) -> UInt16 {
        zip64 ? 45 : method == ZipFormat.deflated || external >> 16 & UInt32(S_IFMT) == UInt32(S_IFDIR) ? 20 : 10
    }

    /// The extended timestamp and Info-ZIP's older Unix field, the same in both headers: the modification time
    /// (as access time too), no user or group.
    private static func timestampFields(_ stamp: UInt32?) -> [UInt8] {
        guard let stamp else { return [] }
        var field = FieldWriter()
        field.u16(ZipFormat.timestampExtra)
        field.u16(5)
        field.raw([1])  // modification time only
        field.u32(stamp)
        field.u16(ZipFormat.unixExtra)
        field.u16(8)
        field.u32(stamp)
        field.u32(stamp)
        return field.bytes
    }

    func local() -> [UInt8] {
        var record = FieldWriter()
        record.u32(ZipFormat.localHeader)
        record.u16(versionNeeded(zip64: localZip64 || offsetZip64))
        record.u16(flags)
        record.u16(method)
        record.u16(time)
        record.u16(date)
        record.u32(crc)
        record.u32(localZip64 ? .max : UInt32(compressed))
        record.u32(localZip64 ? .max : UInt32(size))
        record.u16(UInt16(name.count))
        record.u16(UInt16((localZip64 ? 20 : 0) + timestampField.count))
        record.raw(name)
        if localZip64 {
            record.u16(ZipFormat.zip64Extra)
            record.u16(16)
            record.u64(size)
            record.u64(compressed)
        }
        record.raw(timestampField)
        return record.bytes
    }

    func central(threshold: UInt64, smallLimit: UInt64) -> [UInt8] {
        // Sizes that were ZIP64 in the local header stay so here, so that both headers agree.
        let sizesZip64 =
            localZip64 || [size, compressed].contains { $0 >= threshold || $0 > smallLimit }
        var zip64 = FieldWriter()
        if sizesZip64 {
            zip64.u64(size)
            zip64.u64(compressed)
        }
        if offsetZip64 { zip64.u64(offset) }
        var record = FieldWriter()
        record.u32(ZipFormat.centralHeader)
        record.u16(Header.madeBy)
        record.u16(versionNeeded(zip64: sizesZip64 || offsetZip64))
        record.u16(flags)
        record.u16(method)
        record.u16(time)
        record.u16(date)
        record.u32(crc)
        record.u32(sizesZip64 ? .max : UInt32(compressed))
        record.u32(sizesZip64 ? .max : UInt32(size))
        record.u16(UInt16(name.count))
        record.u16(UInt16((zip64.bytes.isEmpty ? 0 : 4 + zip64.bytes.count) + timestampField.count))
        record.u16(0)  // comment
        record.u16(0)  // disk
        record.u16(0)  // internal attributes
        record.u32(external)
        record.u32(offsetZip64 ? .max : UInt32(offset))
        record.raw(name)
        if !zip64.bytes.isEmpty {
            record.u16(ZipFormat.zip64Extra)
            record.u16(UInt16(zip64.bytes.count))
            record.raw(zip64.bytes)
        }
        record.raw(timestampField)
        return record.bytes
    }
}
