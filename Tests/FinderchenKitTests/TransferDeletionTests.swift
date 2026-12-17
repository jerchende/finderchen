import Darwin
import XCTest

@testable import FinderchenKit

/// Deleting for good on a volume without Trash takes only the very item the user agreed to lose.
final class TransferDeletionTests: XCTestCase {
    private func names(_ f: TransferFixture, _ folder: String) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: f.url(folder).path)) ?? [])
    }

    private func fixture() throws -> TransferFixture {
        let f = try TransferFixture()
        f.trasher = FakeTrasher.unavailable
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        return f
    }

    func testSwapWhileTheDialogIsOpenIsAskedAgain() throws {
        let f = try fixture()
        let decider = ScriptedDecider([(.replace, false), (.keepBoth, false)], allowsDeletion: true, onDeletion: { _ in
            // Another item takes the name while the user reads the question.
            try? FileManager.default.removeItem(at: f.url("dst/A.txt"))
            try? Data("foreign".utf8).write(to: f.url("dst/A.txt"))
        })

        let outcome = try f.run(.copy, ["src/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.conflicts.count, 2, "the new item is a new conflict")
        XCTAssertEqual(decider.conflicts.last?.target.size, 7)
        XCTAssertEqual(f.text("dst/A.txt"), "foreign")
        XCTAssertEqual(f.text("dst/A 2.txt"), "new")
        XCTAssertEqual(names(f, "dst"), ["A.txt", "A 2.txt"])
        XCTAssertEqual(decider.failures, [])
        XCTAssertEqual(f.partialLeftovers, [])
        XCTAssertFalse(outcome.isCancelled)
    }

    func testEditWhileTheDialogIsOpenIsAskedAgain() throws {
        let f = try fixture()
        let inode = try FileStamp.read(f.url("dst/A.txt")).inode
        let decider = ScriptedDecider([(.replace, false), (.keepBoth, false)], allowsDeletion: true, onDeletion: { _ in
            // The same file, written in place.
            guard let handle = try? FileHandle(forWritingTo: f.url("dst/A.txt")) else { return }
            try? handle.write(contentsOf: Data("edited".utf8))
            try? handle.close()
        })

        _ = try f.run(.copy, ["src/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.conflicts.count, 2)
        XCTAssertEqual(f.text("dst/A.txt"), "edited")
        XCTAssertEqual(try FileStamp.read(f.url("dst/A.txt")).inode, inode)
        XCTAssertEqual(f.text("dst/A 2.txt"), "new")
        XCTAssertEqual(names(f, "dst"), ["A.txt", "A 2.txt"])
    }

    func testRetryAfterTheHoldFailureFinishesTheReplacement() throws {
        let f = try fixture()
        let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true, onFailure: { _ in
            // The user clears the name and tries again.
            try? FileManager.default.removeItem(at: f.url("dst/A.txt"))
            return .retry
        })
        let transfer = f.transfer(.move, ["src/A.txt"], to: "dst", decider: decider)
        transfer.beforeTakingOldName = { _ in try? Data("foreign".utf8).write(to: f.url("dst/A.txt")) }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(decider.failures.map(\.url), [f.url("dst/A 2.txt")], "the failure names the held item")
        XCTAssertEqual(decider.conflicts.count, 1, "agreed once")
        XCTAssertEqual(f.text("dst/A.txt"), "new")
        XCTAssertEqual(names(f, "dst"), ["A.txt"], "the held old item went as agreed")
        XCTAssertFalse(f.exists("src/A.txt"))
        XCTAssertEqual(outcome.skipped, [])
        XCTAssertNil(outcome.failure)
    }

    func testRetryKeepsAHeldItemThatChanged() throws {
        let f = try fixture()
        let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true, onFailure: { _ in
            try? FileManager.default.removeItem(at: f.url("dst/A.txt"))
            try? Data("changed".utf8).write(to: f.url("dst/A 2.txt"))
            return .retry
        })
        let transfer = f.transfer(.move, ["src/A.txt"], to: "dst", decider: decider)
        transfer.beforeTakingOldName = { _ in try? Data("foreign".utf8).write(to: f.url("dst/A.txt")) }
        try transfer.prepare()

        _ = transfer.run()

        XCTAssertEqual(decider.failures.map(\.url), [f.url("dst/A 2.txt")])
        XCTAssertEqual(f.text("dst/A.txt"), "new")
        XCTAssertEqual(f.text("dst/A 2.txt"), "changed", "it stays under its visible name")
        XCTAssertEqual(names(f, "dst"), ["A.txt", "A 2.txt"])
    }

    func testHeldItemChangedBeforeItsDeletionIsReported() throws {
        let f = try fixture()
        let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true)
        let transfer = f.transfer(.copy, ["src/A.txt"], to: "dst", decider: decider)
        transfer.beforeTakingOldName = { _ in try? Data("edited".utf8).write(to: f.url("dst/A 2.txt")) }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(decider.failures, [FileFailure(url: f.url("dst/A 2.txt"), reason: .changed)])
        XCTAssertEqual(f.text("dst/A.txt"), "new", "the placement stands")
        XCTAssertEqual(f.text("dst/A 2.txt"), "edited")
        XCTAssertEqual(outcome.placed, [f.url("dst/A.txt")])
    }
}
