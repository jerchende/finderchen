import Darwin
import XCTest

@testable import FinderchenKit

/// Deleting for good what the user agreed to lose follows the rule of ⌘⌫ without a Trash: a locked item inside stops
/// it, and no lock is ever taken away, also not from a hard link elsewhere.
final class AgreedDeletionTests: XCTestCase {
    private func flags(_ f: TransferFixture, _ relative: String) -> UInt32 {
        var info = stat()
        XCTAssertEqual(lstat(f.url(relative).path, &info), 0, relative)
        return info.st_flags
    }

    private func lock(_ f: TransferFixture, _ relative: String) {
        XCTAssertEqual(lchflags(f.url(relative).path, UInt32(UF_IMMUTABLE)), 0)
    }

    private func link(_ f: TransferFixture, _ relative: String, as other: String) throws {
        try FileManager.default.createDirectory(at: f.url(other).deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.link(f.url(relative).path, f.url(other).path), 0)
    }

    func testReplacingWithoutATrashStopsAtALockedFileAndKeepsTheOldItemVisible() throws {
        let f = try TransferFixture()
        f.trasher = FakeTrasher.unavailable
        try f.write("new", "src/F/x.txt")
        try f.write("old", "dst/F/locked.txt")
        try link(f, "dst/F/locked.txt", as: "elsewhere/link.txt")
        lock(f, "dst/F/locked.txt")
        let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true)

        let outcome = try f.run(.copy, ["src/F"], to: "dst", decider: decider)

        XCTAssertEqual(decider.failures.map(\.reason), [.locked])
        XCTAssertEqual(decider.failures.first?.url.lastPathComponent, "locked.txt")
        XCTAssertEqual(decider.failures.first?.heldAs, f.url("dst/F 2"), "the message says where the old item lies")
        XCTAssertEqual(f.text("dst/F 2/locked.txt"), "old", "nothing is deleted")
        XCTAssertEqual(f.text("dst/F/x.txt"), "new", "the new item has its place")
        XCTAssertEqual(flags(f, "elsewhere/link.txt"), UInt32(UF_IMMUTABLE), "the lock stays")
        XCTAssertEqual(flags(f, "dst/F 2/locked.txt"), UInt32(UF_IMMUTABLE))
        XCTAssertEqual(outcome.placed, [f.url("dst/F")])
    }

    func testARetryAfterTheLockIsTakenAwayFinishesTheDeletion() throws {
        let f = try TransferFixture()
        f.trasher = FakeTrasher.unavailable
        try f.write("new", "src/F/x.txt")
        try f.write("old", "dst/F/locked.txt")
        lock(f, "dst/F/locked.txt")
        let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true, onFailure: { failure in
            // The user unlocks it in Finder and tries again.
            lchflags(failure.url.path, 0)
            return .retry
        })

        _ = try f.run(.copy, ["src/F"], to: "dst", decider: decider)

        XCTAssertEqual(decider.failures.map(\.reason), [.locked])
        XCTAssertFalse(f.exists("dst/F 2"), "deleted as agreed")
        XCTAssertEqual(f.text("dst/F/x.txt"), "new")
    }

    func testAgreedDeletionNeverChangesFlags() throws {
        let f = try TransferFixture()
        f.trasher = FakeTrasher.unavailable
        try f.write("new", "src/F/x.txt")
        try f.write("old", "dst/F/hidden.txt")
        try link(f, "dst/F/hidden.txt", as: "elsewhere/link.txt")
        XCTAssertEqual(lchflags(f.url("dst/F/hidden.txt").path, UInt32(UF_HIDDEN)), 0)
        let decider = ScriptedDecider([(.replace, false)], allowsDeletion: true)

        _ = try f.run(.copy, ["src/F"], to: "dst", decider: decider)

        XCTAssertEqual(decider.failures, [])
        XCTAssertFalse(f.exists("dst/F 2"), "a flag that does not lock is no reason to keep it")
        XCTAssertEqual(flags(f, "elsewhere/link.txt"), UInt32(UF_HIDDEN), "the other link keeps its flags")
    }

    func testUndoOfACopyWithoutATrashStopsAtALockedFile() throws {
        let f = try TransferFixture()
        try f.write("x", "src/F/y.txt")
        try f.temp.folder("dst")
        let entry = try f.entry(.copy, ["src/F"], to: "dst")
        try link(f, "dst/F/y.txt", as: "elsewhere/link.txt")
        lock(f, "dst/F/y.txt")
        f.trasher = FakeTrasher.unavailable
        let decider = ScriptedDecider(allowsDeletion: true, onFailure: { _ in .cancel })

        let (remaining, outcome) = f.undo(entry, decider: decider)

        XCTAssertEqual(decider.deletionRequests, [[f.url("dst/F")]])
        XCTAssertEqual(outcome.failure?.reason, .locked)
        XCTAssertEqual(outcome.failure?.url.lastPathComponent, "y.txt")
        XCTAssertNotNil(remaining, "the entry stays")
        XCTAssertEqual(f.text("dst/F/y.txt"), "x", "nothing is deleted")
        XCTAssertEqual(flags(f, "elsewhere/link.txt"), UInt32(UF_IMMUTABLE), "the lock stays")
    }

    func testOurOwnPartialsGoWithTheirLocks() throws {
        let f = try TransferFixture()
        let name = f.partials.make()
        try f.write("half", "\(name)/inner/locked.txt")
        lock(f, "\(name)/inner/locked.txt")
        XCTAssertEqual(lchflags(f.url("\(name)/inner").path, UInt32(UF_IMMUTABLE)), 0)
        let identity = try XCTUnwrap(Identity(path: f.url(name).path))

        XCTAssertTrue(FileChecks.removeOwn(f.url(name).path, identity: identity))

        XCTAssertFalse(f.exists(name))
        f.partials.release(name)
    }
}
