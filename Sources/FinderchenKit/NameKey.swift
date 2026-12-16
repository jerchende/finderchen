import Foundation

/// A byte key for names of printable ASCII and Latin-1 letters (accents count as their base letter). When two keys differ, their byte order equals the
/// order of `localizedStandardCompare`; equal keys say nothing (case, leading zeros) and the
/// caller must fall back to the system comparison. Verified against it in the tests.
/// The keys assume the English/German letter order. The system order follows the user's language
/// (Swedish, Turkish, Spanish, Czech, Danish ...), so the keys are only used when `enabled` is true:
/// a one-time check of canary pairs against the system comparison per process.
/// The system comparison is slow (about 0.5 µs) and does not scale across threads.
enum NameKey {
    /// Pairs that must be ordered by the keys exactly as by the system, generated from the key
    /// table so that no language has to be known in advance:
    /// - every mapped accented letter sorts like its base letter (not after or before it),
    /// - every letter ends before the next one starts (`az` < `ba`),
    /// - no pair of letters acts as one letter (`ch`, `ll`, `cs`, `aa`: `xyz` < `x(y+1)a`),
    /// - decomposed accents and digits before letters.
    private static let canaries: [(String, String)] = {
        var pairs: [(String, String)] = []
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        for index in 0..<(letters.count - 1) {
            pairs.append((String(letters[index]) + "z", String(letters[index + 1]) + "a"))
            for first in letters {
                pairs.append((
                    String(first) + String(letters[index]) + "z",
                    String(first) + String(letters[index + 1]) + "a"))
            }
        }
        var representatives = Set<String>()
        for code in 0xC0...0xFF {
            guard let base = latinBase[code - 0xC0], let scalar = Unicode.Scalar(code) else { continue }
            let accented = String(Character(scalar))
            let plain = String(Character(Unicode.Scalar(base)))
            for form in [accented, accented.decomposedStringWithCanonicalMapping] {
                pairs.append((form + "a", plain + "z"))
                pairs.append((plain + "a", form + "z"))
            }
            // Some languages let a later letter decide next to an accent (Dutch "I" for "IJ"),
            // so one accented letter per base letter is tried against every following letter.
            if !representatives.contains(plain) {
                representatives.insert(plain)
                for follower in letters.dropFirst() {
                    for text in [String(follower), String(follower).uppercased()] {
                        pairs.append((accented + "a", plain + text))
                        pairs.append((plain + "a", accented + text))
                    }
                }
            }
        }
        pairs.append(("9z", "aa"))
        return pairs
    }()

    /// True when the key order equals `compare` on all canary pairs and the keys decide them.
    static func keysAgree(with compare: (String, String) -> ComparisonResult) -> Bool {
        for (a, b) in canaries {
            guard let x = make(a), let y = make(b), let byKey = NameKey.compare(x, y),
                byKey == compare(a, b), compare(b, a) != byKey
            else { return false }
        }
        return true
    }

    /// Evaluated once per process.
    static let enabled: Bool = keysAgree { $0.localizedStandardCompare($1) }

    /// Punctuation in the order the system collation puts it, before digits and letters.
    private static let punctuation = Array(" _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$".utf8)
    private static let digitMark: UInt8 = 0x60
    private static let letterBase: UInt8 = 0x80

    private static let table: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 128)
        for (index, byte) in punctuation.enumerated() { table[Int(byte)] = UInt8(index + 1) }
        return table
    }()

    /// Base letter for U+00C0...U+00FF; `nil` where the letter is not a plain accented one.
    private static let latinBase: [UInt8?] = {
        var map = [UInt8?](repeating: nil, count: 64)
        func set(_ range: ClosedRange<Int>, _ letter: Character) {
            for code in range { map[code - 0xC0] = letter.asciiValue! }
        }
        set(0xC0...0xC5, "A"); set(0xC7...0xC7, "C"); set(0xC8...0xCB, "E"); set(0xCC...0xCF, "I")
        set(0xD1...0xD1, "N"); set(0xD2...0xD6, "O"); set(0xD9...0xDC, "U"); set(0xDD...0xDD, "Y")
        set(0xE0...0xE5, "a"); set(0xE7...0xE7, "c"); set(0xE8...0xEB, "e"); set(0xEC...0xEF, "i")
        set(0xF1...0xF1, "n"); set(0xF2...0xF6, "o"); set(0xF9...0xFC, "u"); set(0xFD...0xFD, "y")
        set(0xFF...0xFF, "y")
        return map
    }()

    static func make(_ name: String) -> [UInt8]? {
        var key: [UInt8] = []
        key.reserveCapacity(name.utf8.count + 4)
        var digits: [UInt8] = []
        func flushDigits() {
            if digits.isEmpty { return }
            var start = 0
            while start < digits.count - 1 && digits[start] == 0x30 { start += 1 }
            key.append(digitMark)
            key.append(UInt8(digits.count - start))
            key.append(contentsOf: digits[start...])
            digits.removeAll(keepingCapacity: true)
        }
        var lastWasLetter = false
        for scalar in name.unicodeScalars {
            var byte: UInt8
            switch scalar.value {
            case 0x20...0x7E: byte = UInt8(scalar.value)
            case 0xC0...0xFF:
                guard let base = latinBase[Int(scalar.value - 0xC0)] else { return nil }
                byte = base
            case 0x300...0x36F:
                // Accents are secondary: skip them, but only one directly after a plain ASCII letter.
                if !lastWasLetter { return nil }
                lastWasLetter = false
                continue
            default: return nil
            }
            let plain = scalar.value < 0x80
            lastWasLetter = false
            switch byte {
            case 0x30...0x39:
                digits.append(byte)
                if digits.count > 200 { return nil }
            case 0x61...0x7A:
                flushDigits()
                key.append(letterBase + (byte - 0x61))
                lastWasLetter = plain
            case 0x41...0x5A:
                flushDigits()
                key.append(letterBase + (byte - 0x41))
                lastWasLetter = plain
            default:
                flushDigits()
                key.append(table[Int(byte)])
            }
        }
        flushDigits()
        return key
    }

    /// `nil` when the keys cannot decide.
    static func compare(_ a: [UInt8], _ b: [UInt8]) -> ComparisonResult? {
        let count = min(a.count, b.count)
        var i = 0
        while i < count {
            if a[i] != b[i] { return a[i] < b[i] ? .orderedAscending : .orderedDescending }
            i += 1
        }
        if a.count != b.count { return a.count < b.count ? .orderedAscending : .orderedDescending }
        return nil
    }
}
