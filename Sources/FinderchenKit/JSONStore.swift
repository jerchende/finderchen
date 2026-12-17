import Foundation

/// A value kept in memory and mirrored to one JSON file.
///
/// `value` is meant for the main thread. A set takes effect at once; the file is written on a
/// private serial queue. Quick sets may be merged, but the last value always reaches the disk.
///
/// Reading touches the file system in `init`. This is the accepted exception to "no file access on
/// the main thread": small local settings files, loaded once at start.
///
/// If the file exists but cannot be read, or is damaged and cannot be set aside, the store keeps the
/// default in memory and never writes to the file (`isWritable` is false).
public final class JSONStore<Value: Codable>: @unchecked Sendable {
    private let file: URL
    private let queue = DispatchQueue(label: "net.erchen.finderchen.jsonstore")
    private let lock = NSLock()
    private var pending: Data?
    private var current: Value

    /// False when the existing file could not be read or set aside; nothing is written then.
    public let isWritable: Bool

    public init(file: URL, default defaultValue: Value) {
        self.file = file
        let loaded = Self.load(file)
        current = loaded.value ?? defaultValue
        isWritable = loaded.writable
    }

    public var value: Value {
        get { current }
        set {
            current = newValue
            guard let data = try? Self.encoder.encode(newValue) else { return }
            lock.lock()
            pending = data
            lock.unlock()
            queue.async { [self] in drain() }
        }
    }

    /// Blocks until everything set so far is written (or has failed to be written).
    public func flush() {
        queue.sync {}
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }

    private func drain() {
        lock.lock()
        let data = pending
        pending = nil
        lock.unlock()
        guard let data, isWritable else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            // The value stays in memory; the next set tries again.
        }
    }

    private static func load(_ file: URL) -> (value: Value?, writable: Bool) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return (nil, true) }
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            return (nil, false)
        }
        if let value = try? JSONDecoder().decode(Value.self, from: data) {
            return (value, true)
        }
        // An older damaged copy is never deleted: the next one gets a number.
        var kept = file.appendingPathExtension("defekt")
        var number = 2
        while manager.fileExists(atPath: kept.path) {
            kept = file.appendingPathExtension("defekt.\(number)")
            number += 1
        }
        do {
            try manager.moveItem(at: file, to: kept)
        } catch {
            return (nil, false)
        }
        return (nil, true)
    }
}
