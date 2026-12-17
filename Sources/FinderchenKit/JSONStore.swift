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
///
/// A write that fails is reported once per store and start through `onWriteFailure`, on the main
/// thread; later failures stay silent, and so does a store whose writes work.
public final class JSONStore<Value: Codable>: @unchecked Sendable {
    private let file: URL
    private let queue = DispatchQueue(label: "net.erchen.finderchen.jsonstore")
    private let lock = NSLock()
    private var pending: Data?
    private var current: Value
    private var failed = false
    private var reported = false
    private var callback: (@Sendable () -> Void)?

    /// False when the existing file could not be read or set aside; nothing is written then.
    public let isWritable: Bool

    public init(file: URL, default defaultValue: Value) {
        self.file = file
        let loaded = Self.load(file)
        current = loaded.value ?? defaultValue
        isWritable = loaded.writable
    }

    /// Called on the main thread, once, after the first write that failed (or the first change of a store
    /// that never writes). A failure from before the callback was set is reported when it is set.
    public var onWriteFailure: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return callback
        }
        set {
            lock.lock()
            callback = newValue
            let due = failed && !reported && newValue != nil
            lock.unlock()
            if due { announceFailure() }
        }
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
        guard let data else { return }
        guard isWritable else {
            writeFailed()
            return
        }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            // The value stays in memory; the next set tries again.
            writeFailed()
        }
    }

    private func writeFailed() {
        lock.lock()
        failed = true
        lock.unlock()
        announceFailure()
    }

    /// Hops to the main thread; there the report goes out once, and only when somebody listens.
    private func announceFailure() {
        DispatchQueue.main.async { [self] in
            lock.lock()
            let call = reported ? nil : callback
            if call != nil { reported = true }
            lock.unlock()
            call?()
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
