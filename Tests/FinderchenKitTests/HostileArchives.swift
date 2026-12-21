import XCTest

@testable import FinderchenKit

/// Archives no packer makes, field by field and without any tool, so that every case stands in the archive exactly
/// as the test names it. All names and contents are invented.
enum HostileArchives {
    static let date = Date(timeIntervalSince1970: 1_000_000_000)  // 2001-09-09 01:46:40 UTC

    /// A stored file. `mode`: the whole Unix mode with its type; `nil` for an entry of a system without modes.
    static func file(
        _ name: String, _ text: String = "Inhalt", mode: UInt16? = 0o100644, modified: Date = date
    ) -> ZipBuilder.Entry {
        with(.stored(name, text), mode: mode, modified: modified)
    }

    static func file(raw name: [UInt8], _ text: String = "Inhalt") -> ZipBuilder.Entry {
        var entry = file("", text)
        entry.name = name
        return entry
    }

    /// `name` with its "/" at the end.
    static func folder(_ name: String, mode: UInt16? = 0o040755, modified: Date = date) -> ZipBuilder.Entry {
        with(.stored(name, ""), mode: mode, modified: modified)
    }

    static func link(_ name: String, to target: String, modified: Date = date) -> ZipBuilder.Entry {
        with(.stored(name, target), mode: 0o120777, modified: modified)
    }

    static func bytes(_ entries: [ZipBuilder.Entry]) -> [UInt8] { ZipBuilder(entries: entries).bytes }

    private static func with(_ entry: ZipBuilder.Entry, mode: UInt16?, modified: Date) -> ZipBuilder.Entry {
        var entry = entry
        if let mode { entry.external = UInt32(mode) << 16 } else { (entry.madeBy, entry.external) = (20, 0) }
        var extra = FieldWriter()
        extra.u16(0x5455)
        extra.u16(5)
        extra.raw([1])
        extra.u32(UInt32(modified.timeIntervalSince1970))
        entry.centralExtra = extra.bytes
        return entry
    }
}
