import Foundation

public enum NameProblem: Error, Equatable {
    case empty, colon, reserved
}

/// Name rules for rename, copy and paste. Whether a name is taken is decided by the caller's
/// file system, so nothing here folds case or Unicode.
public enum FileNames {
    /// `shown` for a row: line breaks, control characters and the characters that turn the direction of the text around
    /// become "\u{FFFD}", so that a name cannot hide its extension. The marks that Hebrew and Arabic names use stay.
    public static func displayed(_ name: String) -> String {
        let text = shown(name)
        guard text.unicodeScalars.contains(where: misleads) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { misleads($0) ? "\u{FFFD}" : $0 }))
    }

    private static func misleads(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0..<0x20, 0x7F..<0xA0, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }

    /// Splits off the extension, including its dot. Folders and names without a usable
    /// extension (leading dot only, trailing dot, space after the dot) stay whole.
    public static func split(_ name: String, isFolder: Bool) -> (base: String, ext: String) {
        guard !isFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let ext = name[dot...]
        guard ext.count > 1, !ext.contains(" ") else { return (name, "") }
        return (String(name[..<dot]), String(ext))
    }

    private static let copyWord = "Kopie"

    /// "A.pdf" becomes "A Kopie.pdf", then "A Kopie 2.pdf"; a copy of a copy stays a copy of the original.
    public static func copyName(of name: String, isFolder: Bool, isTaken: (String) -> Bool) -> String {
        let (base, ext) = split(name, isFolder: isFolder)
        let root = stripCopySuffix(base)
        var candidate = "\(root) \(copyWord)\(ext)"
        var number = 2
        while isTaken(candidate) {
            candidate = "\(root) \(copyWord) \(number)\(ext)"
            number += 1
        }
        return candidate
    }

    /// "A.pdf" becomes "A 2.pdf", "A 2.pdf" becomes "A 3.pdf". Only numbers below 1000 without a
    /// leading zero count as a counter, so "Foto 2024.jpg" becomes "Foto 2024 2.jpg" and "A 007" becomes "A 007 2".
    public static func numberedName(of name: String, isFolder: Bool, isTaken: (String) -> Bool) -> String {
        let (base, ext) = split(name, isFolder: isFolder)
        let (root, current) = trailingNumber(of: base)
        var number = (current ?? 1) + 1
        var candidate = "\(root) \(number)\(ext)"
        while isTaken(candidate) {
            number += 1
            candidate = "\(root) \(number)\(ext)"
        }
        return candidate
    }

    /// Validates a name typed by the user. "/" is taken as ":" on disk like in Finder;
    /// a typed ":" is rejected. Surrounding spaces are kept.
    public static func typed(_ text: String) throws -> String {
        if text.allSatisfy(\.isWhitespace) { throw NameProblem.empty }
        if text.contains(":") { throw NameProblem.colon }
        if text == "." || text == ".." { throw NameProblem.reserved }
        return text.replacingOccurrences(of: "/", with: ":")
    }

    /// The on-disk name as the user sees and edits it.
    public static func shown(_ name: String) -> String {
        name.replacingOccurrences(of: ":", with: "/")
    }

    private static func trailingNumber(of base: String) -> (root: String, number: Int?) {
        guard let space = base.lastIndex(of: " ") else { return (base, nil) }
        let digits = base[base.index(after: space)...]
        // A counter has no leading zero: "A 007" is a name, and its next one is "A 007 2".
        guard (1...3).contains(digits.count), digits.first != "0", digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(digits), value >= 1 else { return (base, nil) }
        return (String(base[..<space]), value)
    }

    private static func stripCopySuffix(_ base: String) -> String {
        let (root, number) = trailingNumber(of: base)
        let candidate = number == nil ? base : root
        let suffix = " \(copyWord)"
        if candidate.hasSuffix(suffix), candidate.count > suffix.count {
            return String(candidate.dropLast(suffix.count))
        }
        return base
    }
}
