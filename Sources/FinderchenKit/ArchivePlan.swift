import Darwin
import Foundation

/// An archive that is not unpacked, and why. Nothing of it was written.
public struct ArchiveRefusal: Equatable, Sendable {
    /// Paths are as the archive spells them. Compare them by their bytes where Unicode forms matter: `==` on
    /// Strings is canonical equivalence.
    public enum Reason: Error, Equatable, Sendable {
        case encrypted, unsupportedMethod, damaged
        /// Absolute, with an empty part, ".", ".." or NUL, or longer than any path of the system.
        case unsafeName(String)
        /// This entry lies below another entry that is a link.
        case throughLink(String)
        /// Two entries, or two spellings of one folder, that a volume may take for one name.
        case sameName(String, String)
        /// This name is a file and also a folder.
        case fileAndFolder(String)
        case empty
        case needsSpace(Int64, free: Int64)
        /// More entries, or more folders in their paths, than are taken on.
        case tooManyEntries

        /// What the reader found wrong, as a refusal.
        public init(_ damage: ZipDamage) {
            self = damage == .tooManyEntries ? .tooManyEntries : .damaged
        }
    }

    public var archive: URL
    public var reason: Reason

    public init(archive: URL, reason: Reason) {
        self.archive = archive
        self.reason = reason
    }
}

/// What unpacking an archive will create, made only when every entry is safe to create: each name stays inside
/// the target folder, no name occurs twice, and no path leads through a link.
struct ArchivePlan: Sendable {
    struct Item: Sendable {
        /// Safe names from the target folder down: never empty, ".", ".." or with "/" or NUL.
        var components: [String]
        /// `nil` for a folder that only follows from the paths of others.
        var entry: ZipEntry?
    }

    /// Every item once, folders before what lies in them. `__MACOSX/` is left out.
    var items: [Item]
    /// The first components, each once, in the order of the archive.
    var topLevel: [String]
    /// The data of all files and links, which is what the extractor reports in the end.
    var totalBytes: Int64

    /// Roughly what the file system keeps for an item besides its data, so that a million empty files need space.
    static let bytesPerItem: Int64 = 256

    /// Throws `ArchiveRefusal.Reason`, and nothing else. `free`: bytes free on the target volume, if known.
    static func make(_ directory: ZipDirectory, free: Int64?) throws -> ArchivePlan {
        try make(directory, free: free, maxParts: 1 << 25)
    }

    /// `maxParts` limits the path parts looked at and kept, over all entries: a small archive of long paths
    /// (`a/a/a/…`) stands for far more folders than it has entries, and each keeps its whole path.
    static func make(_ directory: ZipDirectory, free: Int64?, maxParts: Int) throws -> ArchivePlan {
        // Names first, over the whole archive: a hostile archive is refused even when an encrypted or unknown
        // entry would hand it to another program.
        var tree = PlanTree(maxParts: maxParts)
        for entry in directory.entries {
            guard entry.path.utf8.count < Int(PATH_MAX) else { throw ArchiveRefusal.Reason.unsafeName(entry.path) }
            let parts = entry.pathParts
            guard parts.allSatisfy(isSafe) else { throw ArchiveRefusal.Reason.unsafeName(entry.path) }
            if isMacMetadata(parts, entry) { continue }
            try tree.add(entry, parts: parts)
        }

        var total: Int64 = 0
        for case let entry? in tree.items.lazy.map(\.entry) {
            if entry.isEncrypted { throw ArchiveRefusal.Reason.encrypted }
            if entry.kind == .folder {
                // Data of a folder has no place to go, and is not dropped silently.
                guard entry.size == 0 else { throw ArchiveRefusal.Reason.damaged }
                continue
            }
            guard entry.method == ZipFormat.stored || entry.method == ZipFormat.deflated else {
                throw ArchiveRefusal.Reason.unsupportedMethod
            }
            if entry.method == ZipFormat.stored, entry.size != entry.compressedSize {
                throw ArchiveRefusal.Reason.damaged
            }
            if entry.kind == .link, entry.size == 0 || entry.size > UInt64(maxLinkLength) {
                throw ArchiveRefusal.Reason.damaged
            }
            // No archive holds more than a file can: such sizes are made up.
            guard let size = Int64(exactly: entry.size) else { throw ArchiveRefusal.Reason.damaged }
            let (sum, overflow) = total.addingReportingOverflow(size)
            guard !overflow else { throw ArchiveRefusal.Reason.damaged }
            total = sum
        }
        guard !tree.items.isEmpty else { throw ArchiveRefusal.Reason.empty }
        if let free {
            let (needed, overflow) = total.addingReportingOverflow(Int64(tree.items.count) * bytesPerItem)
            guard !overflow, needed <= free else {
                throw ArchiveRefusal.Reason.needsSpace(overflow ? .max : needed, free: free)
            }
        }
        return ArchivePlan(items: tree.items, topLevel: tree.topLevel, totalBytes: total)
    }

    /// The longest link text the system takes, without its NUL.
    static let maxLinkLength = Int(PATH_MAX) - 1

    /// Whether a part of a path names something in its folder and nothing else. On bytes: `==` on Strings is
    /// canonical equivalence, and a Character may hide a "/".
    static func isSafe(_ part: String) -> Bool {
        let bytes = part.utf8
        if bytes.isEmpty || bytes.count <= 2 && bytes.allSatisfy({ $0 == 0x2E }) { return false }
        return !bytes.contains { $0 == 0 || $0 == 0x2F }
    }

    /// The folder in which macOS tools keep AppleDouble data. A plain file of that name is a file like others.
    private static func isMacMetadata(_ parts: [String], _ entry: ZipEntry) -> Bool {
        sameBytes(parts[0], "__MACOSX") && (parts.count > 1 || entry.kind == .folder)
    }
}

/// The names an archive will create, as a tree: a name's place is found by its folder and its `NameFolding.key`,
/// so files, folders and links that a volume may take for one name meet at one place.
private struct PlanTree {
    private struct Place: Hashable {
        let folder: Int32
        let key: String
    }

    private struct Known {
        var kind: ZipEntry.Kind
        /// The path of the entry that first named this place, itself or something below it.
        let firstPath: String
    }

    private(set) var items: [ArchivePlan.Item] = []
    private(set) var topLevel: [String] = []
    private var known: [Known] = []  // beside `items`
    private var places: [Place: Int32] = [:]
    private var partsLeft: Int

    init(maxParts: Int) {
        partsLeft = maxParts
    }

    mutating func add(_ entry: ZipEntry, parts: [String]) throws {
        try spend(parts.count)
        var folder: Int32 = -1
        for (depth, part) in parts.enumerated() {
            let isLast = depth == parts.count - 1
            let place = Place(folder: folder, key: NameFolding.key(part))
            if let index = places[place] {
                try meet(Int(index), entry, parts: parts[...depth], isLast: isLast)
                folder = index
                continue
            }
            try spend(depth + 1)
            folder = Int32(items.count)  // `spend` keeps the count far below its limit
            places[place] = folder
            items.append(
                isLast ? .init(components: parts, entry: entry) : .init(components: Array(parts[...depth]), entry: nil))
            known.append(Known(kind: isLast ? entry.kind : .folder, firstPath: entry.path))
            if depth == 0 { topLevel.append(part) }
        }
    }

    /// `entry` leads through or to a name that is there already: fine only for the same folder in the same
    /// spelling. Another spelling would merge two folders on one volume and not on another.
    private mutating func meet(_ index: Int, _ entry: ZipEntry, parts: ArraySlice<String>, isLast: Bool) throws {
        let there = items[index].components
        func sameName() -> ArchiveRefusal.Reason {
            .sameName(there.joined(separator: "/"), parts.joined(separator: "/"))
        }
        switch (known[index].kind, isLast ? entry.kind : .folder) {
        case (.folder, .folder):
            guard sameBytes(there[there.count - 1], parts[parts.count - 1]) else { throw sameName() }
            if isLast, items[index].entry == nil { items[index].entry = entry }
        case (.link, .folder) where !isLast:
            throw ArchiveRefusal.Reason.throughLink(entry.path)
        case (.folder, .link) where items[index].entry == nil:
            throw ArchiveRefusal.Reason.throughLink(known[index].firstPath)
        case (.file, .folder), (.folder, .file):
            throw ArchiveRefusal.Reason.fileAndFolder(there.joined(separator: "/"))
        default:
            throw sameName()
        }
    }

    private mutating func spend(_ parts: Int) throws {
        partsLeft -= parts
        if partsLeft < 0 { throw ArchiveRefusal.Reason.tooManyEntries }
    }
}

func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

/// Which names a volume takes for one.
enum NameFolding {
    /// Equal for two names exactly when a case-insensitive APFS volume, macOS's default, takes them for the
    /// same: canonical decomposition and full Unicode case folding ("ß" is "SS", "ﬁ" is "fi", "ς" is "Σ", "ı" is
    /// not "I"). Other file systems fold less or differently; there exclusive creation has the last word.
    static func key(_ name: String) -> String {
        if name.utf8.allSatisfy({ $0 < 0x80 }) { return name.lowercased() }
        // Scalar by scalar: `String.lowercased()` looks at neighbours ("Σ" at the end of a word becomes "ς").
        var folded = String.UnicodeScalarView()
        for scalar in name.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar == "\u{131}" {  // the only letter whose capital has another small letter
                folded.append(scalar)
                continue
            }
            // Down first for "ẞ", whose capital is itself; then up and down merges all forms of a letter.
            for small in scalar.properties.lowercaseMapping.unicodeScalars {
                for capital in small.properties.uppercaseMapping.unicodeScalars {
                    folded.append(contentsOf: capital.properties.lowercaseMapping.unicodeScalars)
                }
            }
        }
        return String(folded).decomposedStringWithCanonicalMapping
    }
}
