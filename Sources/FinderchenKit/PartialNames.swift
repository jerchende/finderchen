import Darwin
import Foundation

/// Names of finderchen's own half-written files: `.finderchen-<installation>-<pid>-<UUID>.partial`, and of the
/// folders promised files are received into: the same with `.receiving`. The installation id keeps other
/// installations' files out of reach; the pid tells a live writer from a crash.
public final class PartialNames: @unchecked Sendable {
    private let installation: String
    private let processID: Int32
    private let lock = NSLock()
    private var active: Set<String> = []

    public init(installation: String, processID: Int32 = getpid()) {
        self.installation = installation
        self.processID = processID
    }

    /// A fresh name, registered as in use until `release`. `receiving`: for a folder of received files, which the
    /// cleaning of leftovers makes visible instead of deleting it.
    public func make(receiving: Bool = false) -> String {
        let name = ".finderchen-\(installation)-\(processID)-\(UUID().uuidString).\(receiving ? "receiving" : "partial")"
        lock.lock()
        active.insert(name)
        lock.unlock()
        return name
    }

    public func release(_ name: String) {
        lock.lock()
        active.remove(name)
        lock.unlock()
    }

    public static func matches(_ name: String) -> Bool { parse(name) != nil }

    /// A folder of received files, by its name.
    static func isReceiving(_ name: String) -> Bool { parse(name)?.isReceiving == true }

    /// A half-written file or folder of any installation, never a folder of received files.
    static func isPartial(_ name: String) -> Bool { parse(name)?.isReceiving == false }

    /// A partial file of this installation whose writer is gone: our own process and not in use, or another
    /// process that is no longer alive. Names of other installations are never leftovers.
    public func isLeftover(_ name: String, isAlive: (Int32) -> Bool) -> Bool {
        guard let parts = PartialNames.parse(name), parts.installation == installation else { return false }
        if parts.processID == processID {
            lock.lock()
            defer { lock.unlock() }
            return !active.contains(name)
        }
        return !isAlive(parts.processID)
    }

    private static let form = try! NSRegularExpression(
        pattern: #"^\.finderchen-([0-9a-f]{8})-([0-9]{1,10})-[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\.(partial|receiving)$"#)

    private static func parse(_ name: String) -> (installation: String, processID: Int32, isReceiving: Bool)? {
        guard name.hasPrefix(".finderchen-") else { return nil }  // cheap: runs for every listed name
        let range = NSRange(name.startIndex..., in: name)
        guard let match = form.firstMatch(in: name, range: range),
            let id = Range(match.range(at: 1), in: name), let pid = Range(match.range(at: 2), in: name),
            let kind = Range(match.range(at: 3), in: name), let processID = Int32(name[pid])
        else { return nil }
        return (String(name[id]), processID, name[kind] == "receiving")
    }

    // MARK: - Installation id

    /// Reads `<folder>/installation`, or creates it with eight random lowercase hex digits. A damaged or
    /// unwritable folder gives a fresh id for this run only; it never fails.
    public static func installation(in folder: URL) -> String {
        let file = folder.appendingPathComponent("installation")
        if let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8), isValid(text) {
            return text
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fresh = String(format: "%08x", UInt32.random(in: .min ... .max))
        try? Data(fresh.utf8).write(to: file, options: .atomic)
        return fresh
    }

    private static func isValid(_ text: String) -> Bool {
        text.utf8.count == 8 && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
}
