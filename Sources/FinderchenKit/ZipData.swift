import Compression
import Darwin
import Foundation

/// Unpacks one entry's data.
public enum ZipData {
    /// Writes the data of `entry`, a file or link from `ZipDirectory.read` of the same archive, to `output`.
    /// Reads `archive` and writes `output` with `pread`/`pwrite`, `output` from offset 0; neither position is
    /// used or moved, neither descriptor is closed. Pieces of 1 MB, `control.checkpoint()` after each piece
    /// read and each piece written.
    ///
    /// Checks the local header against `entry` first. Writes never more than `entry.size` bytes: decoding stops
    /// at the first byte past it (a zip bomb ends there). Throws `ZipDamage` (`.badData` for data that does not
    /// unpack to `entry.size` bytes with `entry.crc`, for encrypted entries and for methods other than stored
    /// and DEFLATE; `.badHeader` or `.truncated` for a local header that does not fit), `POSIXError` when
    /// reading or writing fails, and `Cancelled`. On a throw `output` may hold part of the data.
    public static func extract(
        _ entry: ZipEntry, from archive: Int32, to output: Int32, control: OperationControl,
        onBytes: (Int64) -> Void
    ) throws {
        try extract(entry, from: archive, to: output, control: control, onBytes: onBytes, betweenPieces: nil)
    }

    /// The whole data of a small entry, such as a link's target, when its size is at most `limit`; else
    /// `.badData`. Checks like `extract`.
    public static func contents(of entry: ZipEntry, from archive: Int32, limit: Int) throws -> [UInt8] {
        guard entry.size <= UInt64(max(limit, 0)) else { throw ZipDamage.badData }
        var bytes: [UInt8] = []
        try unpack(entry, from: archive, control: OperationControl(), betweenPieces: nil) { piece in
            bytes.append(contentsOf: piece)
        }
        return bytes
    }

    /// The first `count` bytes of an entry, or all when it has fewer; unpacks no more than the first piece they are
    /// in, so neither size nor CRC of the whole are checked.
    static func start(of entry: ZipEntry, count: Int, from archive: Int32, control: OperationControl) throws -> [UInt8] {
        struct Enough: Error {}
        var bytes: [UInt8] = []
        do {
            try unpack(entry, from: archive, control: control, betweenPieces: nil) { piece in
                bytes.append(contentsOf: piece.prefix(count - bytes.count))
                if bytes.count == count { throw Enough() }
            }
        } catch is Enough {}
        return bytes
    }

    /// Tests only: `betweenPieces` runs after each piece of output, `afterReading` after each piece read from
    /// the archive, each right before its checkpoint.
    static func extract(
        _ entry: ZipEntry, from archive: Int32, to output: Int32, control: OperationControl,
        onBytes: (Int64) -> Void, betweenPieces: (() -> Void)?, afterReading: (() -> Void)? = nil
    ) throws {
        var written: UInt64 = 0
        try unpack(
            entry, from: archive, control: control, betweenPieces: betweenPieces, afterReading: afterReading
        ) { piece in
            try pwriteAll(output, piece, at: written)
            written += UInt64(piece.count)
            onBytes(Int64(piece.count))
        }
    }

    private static func unpack(
        _ entry: ZipEntry, from archive: Int32, control: OperationControl, betweenPieces: (() -> Void)?,
        afterReading: (() -> Void)? = nil, deliver: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        try control.checkpoint()
        guard !entry.isEncrypted, entry.method == ZipFormat.stored || entry.method == ZipFormat.deflated else {
            throw ZipDamage.badData
        }
        var info = stat()
        guard fstat(archive, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var source = ArchiveSource(fd: archive, size: UInt64(max(info.st_size, 0)))
        var readOffset = try LocalHeader.dataStart(of: entry, in: &source)
        _ = try rangeEnd(readOffset, entry.compressedSize, within: source.size, else: .truncated)
        if entry.method == ZipFormat.stored, entry.compressedSize != entry.size { throw ZipDamage.badData }

        // Small entries get small buffers: an archive of many small files must not cost a megabyte each.
        let input = UnsafeMutableRawBufferPointer.allocate(
            byteCount: Int(min(UInt64(ZipFormat.pieceSize), max(entry.compressedSize, 1))), alignment: 1)
        defer { input.deallocate() }
        var unread = entry.compressedSize
        var produced: UInt64 = 0
        var crc: UInt32 = 0

        func readPiece() throws -> UnsafeRawBufferPointer {
            let count = Int(min(UInt64(input.count), unread))
            let piece = UnsafeMutableRawBufferPointer(rebasing: input[0..<count])
            guard try preadAll(archive, piece, at: readOffset) == count else { throw ZipDamage.truncated }
            readOffset += UInt64(count)
            unread -= UInt64(count)
            return UnsafeRawBufferPointer(piece)
        }
        func give(_ piece: UnsafeRawBufferPointer) throws {
            produced += UInt64(piece.count)
            crc = ZipCRC.update(crc, piece)
            try deliver(piece)
            betweenPieces?()
            try control.checkpoint()
        }

        if entry.method == ZipFormat.stored {
            while unread > 0 { try give(try readPiece()) }
        } else {
            let stream = try DeflateStream(
                COMPRESSION_STREAM_DECODE, capacity: Int(min(UInt64(ZipFormat.pieceSize - 1), entry.size)) + 1)
            var pending = UnsafeRawBufferPointer(start: nil, count: 0)
            while true {
                if pending.isEmpty, unread > 0 {
                    pending = try readPiece()
                    // Also here: input may make no output at all (empty stored blocks), piece after piece.
                    afterReading?()
                    try control.checkpoint()
                }
                // Room for one byte more than may come: that byte proves the entry too long, and is never written.
                let allowed = entry.size - produced
                let room = allowed >= UInt64(ZipFormat.pieceSize) ? ZipFormat.pieceSize : Int(allowed) + 1
                guard let step = stream.process(pending, room: room, finalize: unread == 0) else {
                    throw ZipDamage.badData
                }
                pending = UnsafeRawBufferPointer(rebasing: pending[step.consumed...])
                if step.produced > 0 {
                    guard UInt64(step.produced) <= allowed else { throw ZipDamage.badData }
                    try give(UnsafeRawBufferPointer(start: stream.output, count: step.produced))
                }
                if step.ended { break }
                // No archive is known to get here: with `finalize` a stream that is cut short is an error above.
                // A decoder that neither takes input nor makes output must still not loop for ever.
                if step.consumed == 0, step.produced == 0 { throw ZipDamage.badData }
            }
        }
        guard produced == entry.size, crc == entry.crc else { throw ZipDamage.badData }
    }
}

/// Writes all of `bytes` at `offset` with `pwrite`. Throws `POSIXError`.
func pwriteAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, at offset: UInt64) throws {
    guard let base = bytes.baseAddress else { return }
    guard let start = off_t(exactly: offset), start <= off_t.max - off_t(bytes.count) else {
        throw POSIXError(.EFBIG)
    }
    var done = 0
    while done < bytes.count {
        let count = pwrite(fd, base + done, bytes.count - done, start + off_t(done))
        if count > 0 {
            done += count
        } else if count == 0 {
            throw POSIXError(.EIO)
        } else if errno != EINTR {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// A raw DEFLATE stream (RFC 1951): Compression's `COMPRESSION_ZLIB`, with its output buffer of one piece.
final class DeflateStream {
    let output: UnsafeMutablePointer<UInt8>
    let capacity: Int
    private var stream: compression_stream

    /// `capacity`: of `output`, at most a piece. Throws when Compression cannot set up a stream.
    init(_ operation: compression_stream_operation, capacity: Int = ZipFormat.pieceSize) throws {
        self.capacity = min(max(capacity, 1), ZipFormat.pieceSize)
        output = .allocate(capacity: self.capacity)
        stream = compression_stream(dst_ptr: output, dst_size: 0, src_ptr: UnsafePointer(output), src_size: 0, state: nil)
        guard compression_stream_init(&stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            output.deallocate()
            throw POSIXError(.ENOMEM)
        }
    }

    deinit {
        compression_stream_destroy(&stream)
        output.deallocate()
    }

    /// Offers `input` and room for `room` bytes (at most `capacity`) in `output`. `nil` when the stream is
    /// broken.
    func process(_ input: UnsafeRawBufferPointer, room: Int, finalize: Bool) -> (
        consumed: Int, produced: Int, ended: Bool
    )? {
        stream.dst_ptr = output
        stream.dst_size = min(room, capacity)
        stream.src_ptr = input.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? UnsafePointer(output)
        stream.src_size = input.count
        let status = compression_stream_process(&stream, finalize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
        guard status != COMPRESSION_STATUS_ERROR else { return nil }
        return (input.count - stream.src_size, min(room, capacity) - stream.dst_size, status == COMPRESSION_STATUS_END)
    }
}
