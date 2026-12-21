import Compression
import Darwin
import XCTest

@testable import FinderchenKit

// MARK: - System tools

/// What a system tool printed (standard output and error together) and how it ended.
struct ToolResult {
    let status: Int32
    let output: String
}

/// Runs one of the system's ZIP tools on test files, the judges of whether others read our archives.
func runTool(_ path: String, _ arguments: [String], in folder: URL? = nil) throws -> ToolResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    if let folder { process.currentDirectoryURL = folder }
    var environment = ProcessInfo.processInfo.environment
    environment["LC_ALL"] = "en_US.UTF-8"
    process.environment = environment
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()  // before waiting: a full pipe would block it
    process.waitUntilExit()
    return ToolResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
}

// MARK: - The sample tree

/// The tree of the measured facts: one name in NFC and others in NFD, an emoji, a name that looks like an
/// option, a line break, a 250-byte name, an empty folder, a link to a file, to a folder, a dangling and an
/// absolute link, modes 0751 and 0440, a date in 2001, an extended attribute and a `.DS_Store`. All invented.
enum SampleTree {
    static let rootName = "Baum"
    static let nfcName = "M\u{00FC}ller.txt"
    static let nfdFolder = "Ma\u{0308}dchen"
    static let nfdFile = "Bru\u{0308}cke.txt"
    static let longName = String(repeating: "l", count: 246) + ".txt"
    /// Every regular file and link gets this time unless it has its own: whole seconds, as ZIP keeps them.
    static let date = Date(timeIntervalSince1970: 1_781_526_896)  // 2026-06-15 12:34:56 UTC
    static let oldDate = Date(timeIntervalSince1970: 978_307_200)  // 2001-01-01 00:00:00 UTC

    /// Creates the tree as `folder/Baum` and returns its URL.
    @discardableResult
    static func make(in folder: URL) throws -> URL {
        let root = folder.appendingPathComponent(rootName, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent(nfdFolder), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("Leer"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("Ordner"), withIntermediateDirectories: true)

        let text = String(repeating: "Ein Satz, der sich oft wiederholt. ", count: 6_000)
        var random = [UInt8](repeating: 0, count: 1_500_000)
        arc4random_buf(&random, random.count)
        let files: [(String, Data)] = [
            (nfcName, Data("nfc".utf8)),
            ("\(nfdFolder)/\(nfdFile)", Data(text.utf8)),
            ("\u{1F98A} Fuchs.txt", Data("emoji".utf8)),
            ("-rf.txt", Data("option".utf8)),
            ("Zeile\nUmbruch.txt", Data("line".utf8)),
            (longName, Data("long".utf8)),
            ("Ordner/werkzeug.sh", Data("#!/bin/sh\n".utf8)),
            ("Ordner/nur lesen.txt", Data("read only".utf8)),
            ("Alt.txt", Data("old".utf8)),
            ("Mit Attribut.txt", Data("attribute".utf8)),
            (".DS_Store", Data([0, 0, 0, 1, 0x42, 0x75, 0x64, 0x31])),
            ("Zufall.bin", Data(random)),
            ("Leere Datei.txt", Data()),
        ]
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try data.write(to: url)
            try manager.setAttributes([.modificationDate: path == "Alt.txt" ? oldDate : date], ofItemAtPath: url.path)
        }
        XCTAssertEqual(setxattr(root.appendingPathComponent("Mit Attribut.txt").path, "net.example.finderchen-test", "wert", 4, 0, 0), 0)
        chmod(root.appendingPathComponent("Ordner/werkzeug.sh").path, 0o751)
        chmod(root.appendingPathComponent("Ordner/nur lesen.txt").path, 0o440)

        let links = [
            ("Link auf Datei", nfcName), ("Link auf Ordner", "Ordner"), ("H\u{00E4}ngend", "gibt es nicht"),
            ("Absolut", "/nirgendwo/absolut"),
        ]
        for (name, target) in links {
            XCTAssertEqual(symlink(target, root.appendingPathComponent(name).path), 0)
        }
        return root
    }
}

/// One item of a tree on disk or in an archive, compared by the tests.
struct TreeItem: Equatable, CustomStringConvertible {
    var kind: ZipEntry.Kind
    /// File bytes or link text; empty for folders.
    var data: [UInt8]
    var mode: UInt16?
    var modified: Date?

    var description: String { "\(kind) \(data.count) bytes mode \(mode.map { String($0, radix: 8) } ?? "-")" }
}

/// Every item under `root` by its path relative to `root`'s parent ("Baum/…"), with `lstat`: links are not
/// followed. Dates of files only: folders get the time of unpacking.
func treeItems(_ root: URL, withModes: Bool = true, withDates: Bool = true) throws -> [String: TreeItem] {
    var items: [String: TreeItem] = [:]
    func visit(_ url: URL, _ path: String) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        let mode = withModes ? UInt16(info.st_mode & 0o7777) : nil
        let modified = withDates ? Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)) : nil
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            items[path] = TreeItem(kind: .folder, data: [], mode: mode, modified: nil)
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                try visit(url.appendingPathComponent(name), path + "/" + name)
            }
        case S_IFLNK:
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            items[path] = TreeItem(kind: .link, data: Array(target.utf8), mode: nil, modified: nil)
        default:
            items[path] = TreeItem(kind: .file, data: Array(try Data(contentsOf: url)), mode: mode, modified: modified)
        }
    }
    try visit(root, root.lastPathComponent)
    return items
}

/// Fails for every path that is missing on one side or differs, naming what differs.
func assertSameItems(
    _ actual: [String: TreeItem], _ expected: [String: TreeItem], file: StaticString = #filePath, line: UInt = #line
) {
    for path in Set(actual.keys).union(expected.keys).sorted() where actual[path] != expected[path] {
        let describe = { (item: TreeItem?) in
            item.map { "\($0) modified \($0.modified.map { "\($0.timeIntervalSince1970)" } ?? "-") \(String(decoding: $0.data.prefix(40), as: UTF8.self))" } ?? "missing"
        }
        XCTFail("\(path): \(describe(actual[path])) instead of \(describe(expected[path]))", file: file, line: line)
    }
}

/// The same items with NFC paths.
func nfc(_ items: [String: TreeItem]) -> [String: TreeItem] {
    Dictionary(uniqueKeysWithValues: items.map { ($0.key.precomposedStringWithCanonicalMapping, $0.value) })
}

// MARK: - Packing and reading with our own code

/// Packs `root` with `ZipWriter` into `archive`, parents before children, links as links.
func pack(
    _ root: URL, to archive: URL, zip64Threshold: UInt64 = 0xFFFF_0000, control: OperationControl = OperationControl()
) throws {
    let fd = open(archive.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
    guard fd >= 0 else { throw POSIXError(.EEXIST) }
    defer { close(fd) }
    let writer = ZipWriter(fd: fd, control: control, onBytes: { _ in }, zip64Threshold: zip64Threshold)
    func visit(_ url: URL, _ path: String) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        let mode = UInt16(info.st_mode & 0o7777)
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            try writer.addFolder(path, modified: modified, mode: mode)
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                try visit(url.appendingPathComponent(name), path + "/" + name)
            }
        case S_IFLNK:
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            try writer.addLink(path, target: target, modified: modified, mode: mode)
        default:
            let source = open(url.path, O_RDONLY | O_NOFOLLOW)
            guard source >= 0 else { throw POSIXError(.EACCES) }
            defer { close(source) }
            try writer.addFile(path, from: source, size: UInt64(info.st_size), modified: modified, mode: mode)
        }
    }
    try visit(root, root.lastPathComponent)
    try writer.finish()
}

/// An archive file opened for reading, closed on `deinit`.
final class OpenArchive {
    let fd: Int32
    let size: UInt64

    init(_ url: URL) throws {
        fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(.ENOENT) }
        var info = stat()
        fstat(fd, &info)
        size = UInt64(info.st_size)
    }

    deinit { close(fd) }

    func directory() throws -> ZipDirectory { try ZipDirectory.read(fd: fd, size: size) }

    /// The entry's bytes through `ZipData.extract` into a file in `folder`.
    func unpacked(_ entry: ZipEntry, in folder: URL, control: OperationControl = OperationControl()) throws -> [UInt8] {
        let url = folder.appendingPathComponent("unpacked-\(UUID().uuidString)")
        let output = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard output >= 0 else { throw POSIXError(.EEXIST) }
        defer {
            close(output)
            unlink(url.path)
        }
        try ZipData.extract(entry, from: fd, to: output, control: control, onBytes: { _ in })
        return Array(try Data(contentsOf: url))
    }
}

/// What our reader says of an archive, in the form of `treeItems`; `__MACOSX/` left out.
func archiveItems(_ url: URL, in folder: URL, withModes: Bool = true, withDates: Bool = true) throws -> [String: TreeItem] {
    let archive = try OpenArchive(url)
    var items: [String: TreeItem] = [:]
    for entry in try archive.directory().entries where !entry.path.hasPrefix("__MACOSX") {
        let data = entry.kind == .folder ? [] : try archive.unpacked(entry, in: folder)
        items[entry.path] = TreeItem(
            kind: entry.kind, data: data, mode: withModes && entry.kind != .link ? entry.mode : nil,
            modified: withDates && entry.kind == .file ? entry.modified : nil)
    }
    return items
}

/// Raw DEFLATE of `bytes`, as an archive holds it.
func deflate(_ bytes: [UInt8]) -> [UInt8] {
    var output = [UInt8](repeating: 0, count: bytes.count + bytes.count / 100 + 1024)
    let count = compression_encode_buffer(&output, output.count, bytes, bytes.count, nil, COMPRESSION_ZLIB)
    XCTAssertGreaterThan(count, 0)
    return Array(output.prefix(count))
}

func crc(_ bytes: [UInt8]) -> UInt32 { ZipCRC.of(bytes) }

// MARK: - Building archives byte by byte, also wrong ones

/// Writes archives field by field, so that tests can make every field wrong that the system tools never would.
struct ZipBuilder {
    struct Entry {
        var name: [UInt8]
        /// The local header's name, when it should differ.
        var localName: [UInt8]?
        /// The bytes after the local header, already compressed for method 8.
        var data: [UInt8]
        var method: UInt16 = 0
        var flags: UInt16 = 0
        var crc: UInt32
        var compressedSize: UInt64
        var size: UInt64
        var madeBy: UInt16 = 3 << 8 | 20
        var external: UInt32 = 0o100644 << 16
        var time: UInt16 = 0
        var date: UInt16 = 1 << 5 | 1  // 1980-01-01
        var centralExtra: [UInt8] = []
        var localExtra: [UInt8] = []
        /// The local header offset the directory names, when it should not be the real one.
        var offset: UInt64?
        /// Write sizes (and offset) as ZIP64 extra fields in both headers.
        var zip64 = false
        /// Without a local header of its own: `offset` points at one elsewhere.
        var hasLocalHeader = true

        /// The local header with the data after it.
        func localHeader() -> [UInt8] {
            let name = localName ?? self.name
            var extra = FieldWriter()
            if zip64 {
                extra.u16(1)
                extra.u16(16)
                extra.u64(size)
                extra.u64(compressedSize)
            }
            extra.raw(localExtra)
            var out = FieldWriter()
            out.u32(0x0403_4b50)
            out.u16(zip64 ? 45 : 20)
            out.u16(flags)
            out.u16(method)
            out.u16(time)
            out.u16(date)
            out.u32(crc)
            out.u32(zip64 ? .max : UInt32(truncatingIfNeeded: compressedSize))
            out.u32(zip64 ? .max : UInt32(truncatingIfNeeded: size))
            out.u16(UInt16(name.count))
            out.u16(UInt16(extra.bytes.count))
            out.raw(name)
            out.raw(extra.bytes)
            out.raw(data)
            return out.bytes
        }

        /// A stored file.
        static func stored(_ name: String, _ text: String) -> Entry { stored(name, Array(text.utf8)) }

        static func stored(_ name: String, _ bytes: [UInt8]) -> Entry {
            Entry(
                name: Array(name.utf8), data: bytes, crc: ZipCRC.of(bytes), compressedSize: UInt64(bytes.count),
                size: UInt64(bytes.count))
        }

        /// A deflated file.
        static func deflated(_ name: String, _ plain: [UInt8]) -> Entry {
            let packed = deflate(plain)
            return Entry(
                name: Array(name.utf8), data: packed, method: 8, crc: ZipCRC.of(plain), compressedSize: UInt64(packed.count),
                size: UInt64(plain.count))
        }
    }

    var entries: [Entry]
    var comment: [UInt8] = []
    /// Bytes between the directory and the end record (where a ZIP64 locator would be).
    var beforeEnd: [UInt8] = []
    var count: UInt16?
    var directoryOffset: UInt32?
    var directorySize: UInt32?
    var disk: UInt16 = 0

    /// The archive, and where its directory starts and ends.
    func build() -> (bytes: [UInt8], directoryOffset: UInt64, directoryEnd: UInt64) {
        var out = FieldWriter()
        var offsets: [UInt64] = []
        for entry in entries {
            offsets.append(UInt64(out.bytes.count))
            if !entry.hasLocalHeader { continue }
            out.raw(entry.localHeader())
        }
        let directoryStart = UInt64(out.bytes.count)
        for (entry, realOffset) in zip(entries, offsets) {
            let offset = entry.offset ?? realOffset
            var extra = FieldWriter()
            if entry.zip64 {
                extra.u16(1)
                extra.u16(24)
                extra.u64(entry.size)
                extra.u64(entry.compressedSize)
                extra.u64(offset)
            }
            extra.raw(entry.centralExtra)
            out.u32(0x0201_4b50)
            out.u16(entry.madeBy)
            out.u16(entry.zip64 ? 45 : 20)
            out.u16(entry.flags)
            out.u16(entry.method)
            out.u16(entry.time)
            out.u16(entry.date)
            out.u32(entry.crc)
            out.u32(entry.zip64 ? .max : UInt32(truncatingIfNeeded: entry.compressedSize))
            out.u32(entry.zip64 ? .max : UInt32(truncatingIfNeeded: entry.size))
            out.u16(UInt16(entry.name.count))
            out.u16(UInt16(extra.bytes.count))
            out.u16(0)
            out.u16(0)
            out.u16(0)
            out.u32(entry.external)
            out.u32(entry.zip64 ? .max : UInt32(truncatingIfNeeded: offset))
            out.raw(entry.name)
            out.raw(extra.bytes)
        }
        let directoryEnd = UInt64(out.bytes.count)
        out.raw(beforeEnd)
        out.u32(0x0605_4b50)
        out.u16(disk)
        out.u16(disk)
        out.u16(count ?? UInt16(entries.count))
        out.u16(count ?? UInt16(entries.count))
        out.u32(directorySize ?? UInt32(directoryEnd - directoryStart))
        out.u32(directoryOffset ?? UInt32(directoryStart))
        out.u16(UInt16(comment.count))
        out.raw(comment)
        return (out.bytes, directoryStart, directoryEnd)
    }

    var bytes: [UInt8] { build().bytes }
}

/// A file in `folder` with `bytes`, opened for reading.
func archiveFile(_ bytes: [UInt8], in folder: URL, name: String = "test.zip") throws -> (url: URL, archive: OpenArchive) {
    let url = folder.appendingPathComponent(name)
    try Data(bytes).write(to: url)
    return (url, try OpenArchive(url))
}

/// The damage `ZipDirectory.read` reports, or `nil` when it reads the archive.
func readDamage(
    _ bytes: [UInt8], in folder: URL, maxEntries: Int = 1_000_000, maxDirectorySize: UInt64 = 256 << 20
) throws -> ZipDamage? {
    let (url, archive) = try archiveFile(bytes, in: folder)
    defer { unlink(url.path) }
    do {
        _ = try ZipDirectory.read(
            fd: archive.fd, size: archive.size, maxEntries: maxEntries, maxDirectorySize: maxDirectorySize)
        return nil
    } catch let damage as ZipDamage {
        return damage
    }
}
