import Foundation
import zlib

/// ZIP archives written field by field, so that every case stands in the archive exactly as a test names it, without
/// any tool. All names and contents are invented.
enum TestZip {
    struct Entry {
        var name: String
        var text = "Inhalt"
        /// Bit 0: encrypted.
        var flags: UInt16 = 0
        /// 0 stored; any other value is a method finderchen does not take (the data is not compressed then).
        var method: UInt16 = 0
        /// The whole Unix mode with its type.
        var mode: UInt32 = 0o100644

        static func file(_ name: String, _ text: String = "Inhalt") -> Entry { Entry(name: name, text: text) }
        static func folder(_ name: String) -> Entry { Entry(name: name + "/", text: "", mode: 0o040755) }
        static func link(_ name: String, to target: String) -> Entry { Entry(name: name, text: target, mode: 0o120777) }
    }

    private static func u16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xff), UInt8(value >> 8)] }
    private static func u32(_ value: UInt32) -> [UInt8] { u16(UInt16(value & 0xffff)) + u16(UInt16(value >> 16)) }

    static func bytes(_ entries: [Entry]) -> Data {
        var body: [UInt8] = []
        var central: [UInt8] = []
        for entry in entries {
            let name = Array(entry.name.utf8)
            let data = Array(entry.text.utf8)
            let crc = UInt32(data.withUnsafeBufferPointer { crc32(0, $0.baseAddress, UInt32($0.count)) })
            let offset = UInt32(body.count)
            body += u32(0x0403_4b50) + u16(20) + u16(entry.flags) + u16(entry.method) + u16(0) + u16(0x21)
            body += u32(crc) + u32(UInt32(data.count)) + u32(UInt32(data.count)) + u16(UInt16(name.count)) + u16(0) + name + data
            central += u32(0x0201_4b50) + u16(3 << 8 | 20) + u16(20) + u16(entry.flags) + u16(entry.method) + u16(0) + u16(0x21)
            central += u32(crc) + u32(UInt32(data.count)) + u32(UInt32(data.count)) + u16(UInt16(name.count)) + u16(0) + u16(0)
            central += u16(0) + u16(0) + u32(entry.mode << 16) + u32(offset) + name
        }
        let end = u32(0x0605_4b50) + u16(0) + u16(0) + u16(UInt16(entries.count)) + u16(UInt16(entries.count))
            + u32(UInt32(central.count)) + u32(UInt32(body.count)) + u16(0)
        return Data(body + central + end)
    }
}
