import Foundation

/// Thrown by a long operation after the user cancelled it.
public struct Cancelled: Error, Equatable, Sendable {
    public init() {}
}

/// Pause, resume and cancel for one running operation. Any thread may call it; the operation's own thread
/// asks it at safe points and blocks there while paused.
public final class OperationControl: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false
    private var cancelled = false
    /// Tests only: runs on the operation's thread when a pause has stopped it, before it waits. It must not call the
    /// control.
    var onWaiting: (@Sendable () -> Void)?

    public init() {}

    public func pause() {
        condition.lock()
        defer { condition.unlock() }
        if !cancelled { paused = true }
        condition.broadcast()  // ends a wait to retry at once
    }

    public func resume() {
        condition.lock()
        defer { condition.unlock() }
        paused = false
        condition.broadcast()
    }

    /// Also ends a pause, so a paused operation stops at once.
    public func cancel() {
        condition.lock()
        defer { condition.unlock() }
        cancelled = true
        paused = false
        condition.broadcast()
    }

    public var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    public var isPaused: Bool {
        condition.lock()
        defer { condition.unlock() }
        return paused
    }

    /// Waits while paused; throws `Cancelled` once cancelled.
    public func checkpoint() throws {
        if !waitWhilePaused() { throw Cancelled() }
    }

    /// Waits up to `seconds` before a step is tried again; a pause or a cancel ends the wait at once. Then, like
    /// `checkpoint`, it waits while paused and throws `Cancelled` once cancelled.
    public func waitToRetry(after seconds: TimeInterval) throws {
        let end = Date(timeIntervalSinceNow: seconds)
        condition.lock()
        while !paused && !cancelled && condition.wait(until: end) {}
        condition.unlock()
        try checkpoint()
    }

    /// Waits while paused and answers whether to go on: `false` after a cancel. For callbacks that cannot throw.
    func waitWhilePaused() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if paused { onWaiting?() }
        while paused && !cancelled { condition.wait() }
        return !cancelled
    }
}
