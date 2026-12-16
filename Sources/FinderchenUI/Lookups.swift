import Foundation

/// Lookups that touch the file system and may hang on a dead volume. Callers asking for the same
/// key while a lookup runs do not start another one: they wait for the running lookup and all get
/// its answer. Each caller has its own optional timeout, can cancel, and leaves the waiting list
/// when it times out or cancels, so the list never grows behind a hung volume.
final class Lookups<Value: Sendable>: @unchecked Sendable {
    enum Outcome: Sendable {
        case value(Value)
        /// This caller gave up waiting; the lookup itself may still be running.
        case timedOut
    }

    private final class Waiter {
        var completion: (@Sendable (Outcome) -> Void)?
        var timer: DispatchWorkItem?

        init(completion: @escaping @Sendable (Outcome) -> Void) {
            self.completion = completion
        }
    }

    private let lock = NSLock()
    private var waiters: [String: [Waiter]] = [:]

    /// `completion` is called once, on some thread, unless the returned closure cancels first.
    /// `work` runs on a background queue, only for the first caller of a key.
    @discardableResult
    func request(
        _ key: String, timeout: TimeInterval? = nil, work: @escaping @Sendable () -> Value,
        completion: @escaping @Sendable (Outcome) -> Void
    ) -> () -> Void {
        let waiter = Waiter(completion: completion)
        lock.lock()
        let first = waiters[key] == nil
        waiters[key, default: []].append(waiter)
        lock.unlock()

        if let timeout {
            let timer = DispatchWorkItem { [weak self, weak waiter] in
                guard let self, let waiter, let completion = self.take(waiter, of: key) else { return }
                completion(.timedOut)
            }
            waiter.timer = timer
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
        }
        if first {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let value = work()
                lock.lock()
                let finished = waiters.removeValue(forKey: key) ?? []
                let completions = finished.compactMap { waiter -> (@Sendable (Outcome) -> Void)? in
                    defer { waiter.timer?.cancel() }
                    defer { waiter.completion = nil }
                    return waiter.completion
                }
                lock.unlock()
                for completion in completions { completion(.value(value)) }
            }
        }
        return { [weak self, weak waiter] in
            guard let self, let waiter else { return }
            _ = self.take(waiter, of: key)
            waiter.timer?.cancel()
        }
    }

    /// Takes the waiter off the list (if it still is on it) and returns its completion.
    private func take(_ waiter: Waiter, of key: String) -> (@Sendable (Outcome) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        guard let completion = waiter.completion else { return nil }
        waiter.completion = nil
        // The key stays while the lookup runs, even with nobody waiting: nobody starts a second one.
        waiters[key]?.removeAll { $0 === waiter }
        return completion
    }

    /// For tests: how many callers wait for a key.
    func waitingCount(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters[key]?.count ?? 0
    }
}
