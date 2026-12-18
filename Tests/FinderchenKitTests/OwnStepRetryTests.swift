import Darwin
import XCTest

@testable import FinderchenKit

/// R46: the `mkdir` of our own partial and its final rename are tried again by themselves when refused for a
/// moment, and a refusal the user still sees names the item they copy, never our partial. The refusal is real: the
/// target folder loses its write right after the job was checked, and the counted wait gives it back.
final class OwnStepRetryTests: XCTestCase {
    /// Counts the waits; `onWait` runs at each with the wait's length.
    private final class Waits: @unchecked Sendable {
        private let lock = NSLock()
        private var lengths: [TimeInterval] = []
        var onWait: (TimeInterval, OperationControl) throws -> Void = { _, _ in }

        var seen: [TimeInterval] {
            lock.lock()
            defer { lock.unlock() }
            return lengths
        }

        func wait(_ length: TimeInterval, _ control: OperationControl) throws {
            lock.lock()
            lengths.append(length)
            lock.unlock()
            try onWait(length, control)
        }
    }

    private func fixture(_ waits: Waits) throws -> TransferFixture {
        let f = try TransferFixture()
        f.retryWait = { try waits.wait($0, $1) }
        try f.write("eins", "In/Box/a.txt")
        return f
    }

    /// A right taken is given back in tear-down too, so that a test that fails before its own callback gives it back
    /// leaves no folder behind that cannot be written.
    private func setWritable(_ f: TransferFixture, _ relative: String, _ writable: Bool) {
        let path = f.url(relative).path
        XCTAssertEqual(chmod(path, writable ? 0o755 : 0o555), 0)
        if !writable { addTeardownBlock { chmod(path, 0o755) } }
    }

    private func assertNamesTheUsersItem(_ failure: FileFailure?, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(failure?.reason, .noPermission, file: file, line: line)
        XCTAssertEqual(failure?.url.lastPathComponent, name, file: file, line: line)
        XCTAssertFalse(failure?.url.path.contains(".finderchen-") ?? true, "\(String(describing: failure))", file: file, line: line)
    }

    /// Copies In/Box into In (beside itself); `refuse` takes the write right of In at the step under test.
    private func copyBeside(
        _ f: TransferFixture, atRename: Bool, decider: ScriptedDecider
    ) throws -> OperationOutcome {
        let transfer = f.transfer(.copy, ["In/Box"], to: "In", decider: decider)
        try transfer.prepare()
        if atRename {
            transfer.afterStaging = { _ in self.setWritable(f, "In", false) }
        } else {
            setWritable(f, "In", false)
        }
        return transfer.run()
    }

    func testARefusedMkdirOfThePartialIsTriedAgainWithoutAQuestion() throws {
        let waits = Waits()
        let f = try fixture(waits)
        waits.onWait = { _, _ in self.setWritable(f, "In", true) }
        let decider = ScriptedDecider()
        let outcome = try copyBeside(f, atRename: false, decider: decider)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(decider.failures, [])
        XCTAssertEqual(waits.seen, [0.1])
        XCTAssertEqual(f.text("In/Box Kopie/a.txt"), "eins")
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testARefusedRenameOfThePartialIsTriedAgainWithoutAQuestion() throws {
        let waits = Waits()
        let f = try fixture(waits)
        waits.onWait = { _, _ in self.setWritable(f, "In", true) }
        let decider = ScriptedDecider()
        let outcome = try copyBeside(f, atRename: true, decider: decider)
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(decider.failures, [])
        XCTAssertEqual(waits.seen, [0.1])
        XCTAssertEqual(f.text("In/Box Kopie/a.txt"), "eins")
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testFourRefusalsAskTheUserAndNameTheirItem() throws {
        for atRename in [false, true] {
            let waits = Waits()
            let f = try fixture(waits)
            let decider = ScriptedDecider(onFailure: { _ in
                self.setWritable(f, "In", true)  // so that skipping can take the partial away
                return .skip
            })
            let outcome = try copyBeside(f, atRename: atRename, decider: decider)
            XCTAssertEqual(waits.seen, OwnStepRetry.waits, "at rename: \(atRename)")
            XCTAssertEqual(decider.failures.count, 1, "at rename: \(atRename)")
            assertNamesTheUsersItem(decider.failures.first, "Box")
            XCTAssertEqual(outcome.skipped.map(\.lastPathComponent), ["Box"])
            XCTAssertFalse(f.exists("In/Box Kopie"))
            XCTAssertEqual(f.partialLeftovers, [], "at rename: \(atRename)")
        }
    }

    func testACancelDuringAWaitEndsTheJobWithoutAQuestion() throws {
        for atRename in [false, true] {
            let waits = Waits()
            let f = try fixture(waits)
            var elapsed: TimeInterval = 0
            waits.onWait = { _, control in
                self.setWritable(f, "In", true)
                control.cancel()
                // The real wait: it must end at once, not after its length.
                let start = Date()
                defer { elapsed = Date().timeIntervalSince(start) }
                try control.waitToRetry(after: 30)
            }
            let decider = ScriptedDecider()
            let outcome = try copyBeside(f, atRename: atRename, decider: decider)
            XCTAssertTrue(outcome.isCancelled, "at rename: \(atRename)")
            XCTAssertLessThan(elapsed, 5)
            XCTAssertEqual(decider.failures, [])
            XCTAssertEqual(waits.seen.count, 1)
            XCTAssertFalse(f.exists("In/Box Kopie"))
            XCTAssertEqual(f.partialLeftovers, [], "at rename: \(atRename)")
        }
    }

    func testATakenNameIsNotTriedAgain() throws {
        let waits = Waits()
        let f = try fixture(waits)
        try f.write("x", "Out/x.txt")
        let transfer = f.transfer(.copy, ["In/Box"], to: "Out", decider: ScriptedDecider([(.keepBoth, false)]))
        try transfer.prepare()
        // Free when checked, taken when the partial takes its name: EEXIST.
        transfer.afterStaging = { _ in try? f.write("anders", "Out/Box/a.txt") }
        let outcome = transfer.run()
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(waits.seen, [])
        XCTAssertEqual(f.text("Out/Box 2/a.txt"), "eins")
    }

    func testOnlyRefusalsThatMayPassAreTriedAgain() throws {
        for code in [EPERM, EACCES, EBUSY, EINTR, EAGAIN] {
            XCTAssertTrue(OwnStepRetry.mayPass(code), "\(code)")
        }
        for code in [ENOSPC, EEXIST, ENOENT, EROFS, ENOTSUP, EXDEV, EDQUOT] {
            let waits = Waits()
            let retry = OwnStepRetry(control: OperationControl(), wait: { try waits.wait($0, $1) })
            var calls = 0
            let result = try retry.run("test", path: "/demo") {
                calls += 1
                return code
            }
            XCTAssertEqual(result, code)
            XCTAssertEqual(calls, 1, "errno \(code) is tried once")
            XCTAssertEqual(waits.seen, [])
        }
    }

    func testAWaitEndsAtACancelAndAtAPause() throws {
        for pausing in [false, true] {
            let control = OperationControl()
            let ended = DispatchSemaphore(value: 0)
            let thread = Thread {
                // A pause ends the wait; then it waits for the resume like every checkpoint. A cancel throws.
                var threw = false
                do { try control.waitToRetry(after: 60) } catch { threw = error is Cancelled }
                XCTAssertEqual(threw, !pausing)
                ended.signal()
            }
            thread.start()
            // The thread may not be waiting yet: pause (or cancel) again until it has ended, within a deadline.
            let deadline = Date(timeIntervalSinceNow: 10)
            while ended.wait(timeout: .now() + 0.05) == .timedOut {
                guard Date() < deadline else { return XCTFail("the wait did not end (pausing: \(pausing))") }
                if pausing {
                    // Paused, the wait ends and the thread is held like at every checkpoint until the resume.
                    control.pause()
                    if ended.wait(timeout: .now() + 0.05) == .success { return XCTFail("not held while paused") }
                    control.resume()
                } else {
                    control.cancel()
                }
            }
        }
    }

    func testUndoNamesTheItemWhenTheRenameOfItsPartialIsRefused() throws {
        let waits = Waits()
        let f = try fixture(waits)
        f.isSameVolume = { _, _ in false }
        try f.write("zwei", "src/b.txt")
        try f.write("x", "dst/x.txt")
        let entry = try f.entry(.move, ["src/b.txt"], to: "dst")
        let decider = ScriptedDecider()
        let (_, outcome) = f.undo(entry, decider: decider) { runner in
            runner.afterStaging = { _ in self.setWritable(f, "src", false) }
        }
        setWritable(f, "src", true)
        XCTAssertEqual(waits.seen, OwnStepRetry.waits)
        assertNamesTheUsersItem(outcome.failure, "b.txt")
        XCTAssertEqual(f.text("dst/b.txt"), "zwei")
        // The partial could not go while src was read-only; the leftover cleaning takes it later, as before.
    }

    func testUndoTriesTheRenameOfItsPartialAgain() throws {
        let waits = Waits()
        let f = try fixture(waits)
        f.isSameVolume = { _, _ in false }
        try f.write("zwei", "src/b.txt")
        try f.write("x", "dst/x.txt")
        let entry = try f.entry(.move, ["src/b.txt"], to: "dst")
        waits.onWait = { _, _ in self.setWritable(f, "src", true) }
        let (_, outcome) = f.undo(entry) { runner in
            runner.afterStaging = { _ in self.setWritable(f, "src", false) }
        }
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(waits.seen, [0.1])
        XCTAssertEqual(f.text("src/b.txt"), "zwei")
        XCTAssertEqual(f.partialLeftovers, [])
    }
}
