import Darwin
import Foundation

/// R46: the `mkdir` of our own partial and the final rename of our own partial are tried again by themselves when
/// the system refuses them in a way that can pass (security software that denies one call). Both calls happen
/// completely or not at all, never overwrite and touch only our partial, so a repeat cannot harm anything of the
/// user's. Never used for the user's originals, for reading the source, or for a call that could overwrite.
struct OwnStepRetry {
    /// The waits before the second, third and fourth try; after the fourth the user is asked as before.
    static let waits: [TimeInterval] = [0.1, 0.3, 1]

    let control: OperationControl
    let wait: @Sendable (TimeInterval, OperationControl) throws -> Void

    /// Refusals that can pass by themselves. Never `EEXIST`, `ENOSPC` and the like: waiting changes nothing there.
    static func mayPass(_ code: Int32) -> Bool {
        [EPERM, EACCES, EBUSY, EINTR, EAGAIN].contains(code)
    }

    /// Runs `call` (0, or the errno it failed with) and tries it again after each wait while the refusal may pass
    /// and `canPass` agrees. Answers the last code. A cancel during a wait throws `Cancelled`.
    func run(
        _ step: StaticString, path: String, canPass: (Int32) -> Bool = { _ in true }, _ call: () -> Int32
    ) throws -> Int32 {
        var code = call()
        for delay in Self.waits {
            guard code != 0, Self.mayPass(code), canPass(code) else { return code }
            FailureLog.refusedTry(step, errno: code, path: path)
            try wait(delay, control)
            code = call()
        }
        return code
    }
}
