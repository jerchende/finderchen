import Darwin
import Foundation
import zlib

/// One entry of a ZIP archive, as its central directory states it. Nothing here is checked for being safe to
/// unpack: `path` may be empty, absolute, contain `..`, NUL or backslashes, and two entries may share a path.
/// Deciding what may be written where is the job of whoever unpacks.
public struct ZipEntry: Equatable, Sendable {
    public enum Kind: Sendable { case file, folder, link }

    /// `rawName` without its trailing "/" bytes, decoded (see `ZipNames`). Split it with `pathParts` only.
    public var path: String
    /// The name's bytes as the central directory holds them.
    public var rawName: [UInt8]
    /// Folder by a name whose last byte is "/", link or folder by the Unix type of an entry made on Unix.
    public var kind: Kind
    /// Unix permission bits (`0o7777`), when the entry was made on Unix and carries them.
    public var mode: UInt16?
    /// From the extended timestamp (`0x5455`, UTC), else Info-ZIP's older Unix field (`0x5855`, UTC), else the
    /// DOS time read as local time.
    public var modified: Date
    public var method: UInt16
    public var flags: UInt16
    public var crc: UInt32
    public var compressedSize: UInt64
    public var size: UInt64
    public var localHeaderOffset: UInt64

    /// The parts of `path` between "/" bytes, empty parts kept. Split on the byte 0x2F, never on Characters:
    /// Swift fuses a "/" with a following combining mark or a preceding prepend character into one Character, so
    /// `String.split(separator: "/")` misses that "/", while every unpacker and the file system see a separator.
    /// Compare parts with "." and ".." by their `utf8` as well: `==` on Strings is canonical equivalence.
    public var pathParts: [String] { ZipNames.parts(path) }

    /// Traditional (bit 0) or strong (bit 6) encryption: such data cannot be unpacked here.
    public var isEncrypted: Bool { flags & 0x0001 != 0 || flags & 0x0040 != 0 }

    public init(
        path: String, rawName: [UInt8], kind: Kind, mode: UInt16?, modified: Date, method: UInt16, flags: UInt16,
        crc: UInt32, compressedSize: UInt64, size: UInt64, localHeaderOffset: UInt64
    ) {
        self.path = path
        self.rawName = rawName
        self.kind = kind
        self.mode = mode
        self.modified = modified
        self.method = method
        self.flags = flags
        self.crc = crc
        self.compressedSize = compressedSize
        self.size = size
        self.localHeaderOffset = localHeaderOffset
    }
}

/// What is wrong with an archive. Reading never trusts a number from the archive: whatever does not fit is one
/// of these, never a crash and never a read outside the file.
public enum ZipDamage: Error, Equatable, Sendable {
    /// No end record that reaches exactly to the end of the file, and none before it that names a directory:
    /// not a ZIP archive, or cut off.
    case noDirectory
    /// A record or data that the archive places beyond the end of the file.
    case truncated
    /// Records that contradict each other or the format, overlap, or need several disks.
    case badHeader
    /// Entry data that does not unpack to its size and CRC, or cannot be unpacked here at all.
    case badData
    /// More entries or a larger directory than the reader takes (`maxEntries` and `maxDirectorySize` of
    /// `ZipDirectory.read`).
    case tooManyEntries
}

/// Record signatures and limits of the ZIP format (PKWARE APPNOTE 6.3.x).
enum ZipFormat {
    static let localHeader: UInt32 = 0x0403_4b50
    static let centralHeader: UInt32 = 0x0201_4b50
    static let endRecord: UInt32 = 0x0605_4b50
    static let zip64EndRecord: UInt32 = 0x0606_4b50
    static let zip64Locator: UInt32 = 0x0706_4b50

    static let localHeaderSize: UInt64 = 30
    static let centralHeaderSize: UInt64 = 46
    static let endRecordSize: UInt64 = 22
    static let zip64EndRecordSize: UInt64 = 56
    static let zip64LocatorSize: UInt64 = 20

    static let zip64Extra: UInt16 = 0x0001
    static let timestampExtra: UInt16 = 0x5455
    /// Info-ZIP's older Unix field: access and modification time (UTC). `ditto` reads only this one and takes
    /// DOS time an hour off in summer without it.
    static let unixExtra: UInt16 = 0x5855

    static let utf8Flag: UInt16 = 0x0800
    static let descriptorFlag: UInt16 = 0x0008
    static let stored: UInt16 = 0
    static let deflated: UInt16 = 8

    /// Unix and OS X as the host in "version made by": only then do the upper external attributes hold a mode.
    static let unixHosts: Set<UInt8> = [3, 19]
    /// Pieces read, compressed and written at a time; one `checkpoint` each.
    static let pieceSize = 1 << 20
}

/// CRC-32 as ZIP uses it, from libz.
enum ZipCRC {
    static func of(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBytes { update(0, $0) }
    }

    static func update(_ crc: UInt32, _ buffer: UnsafeRawBufferPointer) -> UInt32 {
        guard let base = buffer.baseAddress, !buffer.isEmpty else { return crc }
        return UInt32(truncatingIfNeeded: crc32(uLong(crc), base.assumingMemoryBound(to: Bytef.self), uInt(buffer.count)))
    }
}

// MARK: - Little-endian bytes

/// Reads little-endian fields from bytes. Every read checks its range and throws instead of trapping.
struct FieldReader {
    let bytes: ArraySlice<UInt8>
    private(set) var position: Int
    let damage: ZipDamage

    init(_ bytes: ArraySlice<UInt8>, damage: ZipDamage = .badHeader) {
        self.bytes = bytes
        position = bytes.startIndex
        self.damage = damage
    }

    var remaining: Int { bytes.endIndex - position }

    mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, count <= remaining else { throw damage }
        defer { position += count }
        return bytes[position..<position + count]
    }

    mutating func skip(_ count: Int) throws { _ = try take(count) }

    mutating func u16() throws -> UInt16 {
        let start = try advance(2)
        return UInt16(bytes[start]) | UInt16(bytes[start + 1]) << 8
    }

    mutating func u32() throws -> UInt32 {
        let start = try advance(4)
        return UInt32(bytes[start]) | UInt32(bytes[start + 1]) << 8 | UInt32(bytes[start + 2]) << 16
            | UInt32(bytes[start + 3]) << 24
    }

    mutating func u64() throws -> UInt64 {
        let low = UInt64(try u32())
        return low | UInt64(try u32()) << 32
    }

    /// The index of the next `width` bytes, which must be there.
    private mutating func advance(_ width: Int) throws -> Int {
        guard width <= remaining else { throw damage }
        defer { position += width }
        return position
    }
}

/// Builds little-endian records.
struct FieldWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u16(_ value: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func u32(_ value: UInt32) {
        u16(UInt16(truncatingIfNeeded: value))
        u16(UInt16(truncatingIfNeeded: value >> 16))
    }

    mutating func u64(_ value: UInt64) {
        u32(UInt32(truncatingIfNeeded: value))
        u32(UInt32(truncatingIfNeeded: value >> 32))
    }

    mutating func raw(_ more: [UInt8]) { bytes.append(contentsOf: more) }
}

/// Extra fields of a header: `(id, data)` pairs. Fewer than four bytes left at the end are padding (zipalign
/// writes such); a field that claims more bytes than are left is damage.
func extraFields(_ bytes: ArraySlice<UInt8>) throws -> [(id: UInt16, data: ArraySlice<UInt8>)] {
    var reader = FieldReader(bytes)
    var fields: [(id: UInt16, data: ArraySlice<UInt8>)] = []
    while reader.remaining >= 4 {
        let id = try reader.u16()
        let length = Int(try reader.u16())
        fields.append((id, try reader.take(length)))
    }
    return fields
}

/// `offset + length`, which must not pass `limit`; an overflow passes every limit.
func rangeEnd(_ offset: UInt64, _ length: UInt64, within limit: UInt64, else damage: ZipDamage) throws -> UInt64 {
    let (end, overflow) = offset.addingReportingOverflow(length)
    guard !overflow, end <= limit else { throw damage }
    return end
}

// MARK: - Names

/// Name encoding: written as NFC UTF-8 with the UTF-8 flag (bit 11) when not plain ASCII; read from the name's
/// bytes alone (decision 29): as UTF-8 when flagged or when the bytes are valid UTF-8 (byte for byte, so NFD
/// stays NFD), else as CP437 as the format prescribes. Fields that offer another name (Info-ZIP's `0x7075`) are
/// ignored: their text could differ from the bytes every other check sees.
enum ZipNames {
    static func encode(_ name: String) -> (bytes: [UInt8], flags: UInt16) {
        let bytes = Array(name.precomposedStringWithCanonicalMapping.utf8)
        return (bytes, bytes.contains { $0 >= 0x80 } ? ZipFormat.utf8Flag : 0)
    }

    static func decode(_ raw: [UInt8]) -> String {
        String(validating: raw, as: UTF8.self) ?? cp437(raw)
    }

    /// Splits at the byte "/": lossless, because 0x2F never occurs inside a multi-byte UTF-8 sequence.
    static func parts(_ path: String) -> [String] {
        path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    static func cp437(_ raw: [UInt8]) -> String {
        var scalars = String.UnicodeScalarView()
        for byte in raw {
            scalars.append(byte < 0x80 ? Unicode.Scalar(byte) : cp437High[Int(byte) - 0x80])
        }
        return String(scalars)
    }

    private static let cp437High: [Unicode.Scalar] = Array(
        ("ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀"
            + "αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{00A0}").unicodeScalars)
}

// MARK: - Dates

/// DOS date and time, which hold local time in two-second steps from 1980 to 2107. One per reader or writer:
/// it keeps the time zone of its start.
struct DOSTime {
    private let calendar: Calendar

    init() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        self.calendar = calendar
    }

    /// Out-of-range fields (month 0, hour 25, as damaged archives have) are clamped, never trusted.
    func date(time: UInt16, date: UInt16) -> Date {
        var parts = DateComponents()
        parts.year = 1980 + Int(date >> 9)
        parts.month = min(max(Int(date >> 5 & 0x0F), 1), 12)
        parts.day = min(max(Int(date & 0x1F), 1), 31)
        parts.hour = min(Int(time >> 11), 23)
        parts.minute = min(Int(time >> 5 & 0x3F), 59)
        parts.second = min(Int(time & 0x1F) * 2, 59)
        return calendar.date(from: parts) ?? Date(timeIntervalSince1970: 315_532_800)
    }

    /// Clamped to the years DOS time can hold.
    func fields(_ date: Date) -> (time: UInt16, date: UInt16) {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = parts.year ?? 1980
        if year < 1980 { return (0, 1 << 5 | 1) }
        if year > 2107 { return (23 << 11 | 59 << 5 | 29, 127 << 9 | 12 << 5 | 31) }
        let time = (parts.hour ?? 0) << 11 | (parts.minute ?? 0) << 5 | (parts.second ?? 0) / 2
        let day = (year - 1980) << 9 | (parts.month ?? 1) << 5 | (parts.day ?? 1)
        return (UInt16(time), UInt16(day))
    }
}
