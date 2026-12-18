import Foundation

/// Lookups that touch the file system and may hang on a dead volume. Callers asking for the same
/// key while a lookup runs do not start another one: they wait for the running lookup and all get
/// its answer. Each caller has its own optional timeout, can cancel, and leaves the waiting list
/// when it times out or cancels, so the list never grows behind a hung volume.
///
/// A lookup that has been running for longer than `staleAfter` is not joined any more: the next
/// request starts one fresh lookup (at most one extra per key and run). The waiting callers get
/// the answer of whichever lookup finishes first; the later answer is ignored.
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

    private struct Run {
        var waiters: [Waiter] = []
        var started = Date()
        var restarted = false
        var id = 0
    }

    private let lock = NSLock()
    private var runs: [String: Run] = [:]
    private var nextID = 0
    private var finished = 0
    private let staleAfter: TimeInterval

    init(staleAfter: TimeInterval = 10) {
        self.staleAfter = staleAfter
    }

    /// `completion` is called once, on some thread, unless the returned closure cancels first.
    /// Cancelling does not stop an answer that is already on its way: a caller whose owner may be
    /// gone must check that itself. `work` runs on a background queue.
    @discardableResult
    func request(
        _ key: String, timeout: TimeInterval? = nil, work: @escaping @Sendable () -> Value,
        completion: @escaping @Sendable (Outcome) -> Void
    ) -> () -> Void {
        let waiter = Waiter(completion: completion)
        if timeout != nil {
            waiter.timer = DispatchWorkItem { [weak self, weak waiter] in
                guard let self, let waiter, let completion = self.take(waiter, of: key) else { return }
                completion(.timedOut)
            }
        }
        lock.lock()
        var start: Int?
        if var run = runs[key] {
            if !run.restarted, Date().timeIntervalSince(run.started) > staleAfter {
                run.restarted = true
                run.started = Date()
                nextID += 1
                run.id = nextID
                start = run.id
            }
            run.waiters.append(waiter)
            runs[key] = run
        } else {
            nextID += 1
            runs[key] = Run(waiters: [waiter], id: nextID)
            start = nextID
        }
        // Armed under the lock, so a cancel or an answer cannot slip in before the timer exists.
        if let timer = waiter.timer, let timeout {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
        }
        lock.unlock()

        if let start {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let value = work()
                lock.lock()
                // A late answer of a replaced lookup is ignored.
                guard let run = runs[key], run.id == start else {
                    finished += 1
                    lock.unlock()
                    return
                }
                runs.removeValue(forKey: key)
                let completions = run.waiters.compactMap { waiter -> (@Sendable (Outcome) -> Void)? in
                    waiter.timer?.cancel()
                    defer { waiter.completion = nil }
                    return waiter.completion
                }
                lock.unlock()
                for completion in completions { completion(.value(value)) }
                lock.lock()
                finished += 1
                lock.unlock()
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
        // The run stays while the lookup runs, even with nobody waiting: nobody starts a second one.
        runs[key]?.waiters.removeAll { $0 === waiter }
        return completion
    }

    /// For tests: how many lookups have ended and dealt with their answer (used or ignored, completions called).
    var finishedForTests: Int {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// For tests: how many callers wait for a key.
    func waitingCount(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return runs[key]?.waiters.count ?? 0
    }
}
