import Foundation

/// A value kept in memory and mirrored to one JSON file.
///
/// `value` is meant for the main thread. A set takes effect at once; the file is written on a
/// private serial queue. Quick sets may be merged, but the last value always reaches the disk.
public final class JSONStore<Value: Codable>: @unchecked Sendable {
    private let file: URL
    private let queue = DispatchQueue(label: "net.erchen.finderchen.jsonstore")
    private let lock = NSLock()
    private var pending: Data?
    private var current: Value

    public init(file: URL, default defaultValue: Value) {
        self.file = file
        current = Self.load(file) ?? defaultValue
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
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            // The value stays in memory; the next set tries again.
        }
    }

    private static func load(_ file: URL) -> Value? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return nil }
        if let data = try? Data(contentsOf: file),
           let value = try? JSONDecoder().decode(Value.self, from: data) {
            return value
        }
        let kept = file.appendingPathExtension("defekt")
        try? manager.removeItem(at: kept)
        try? manager.moveItem(at: file, to: kept)
        return nil
    }
}
