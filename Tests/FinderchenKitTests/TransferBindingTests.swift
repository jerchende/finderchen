import Darwin
import XCTest

@testable import FinderchenKit

/// Copies, renames and syncs stay bound to the item the transfer planned, also after a question.
final class TransferBindingTests: XCTestCase {
    private func names(_ f: TransferFixture, _ folder: String) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: f.url(folder).path)) ?? [])
    }

    func testSourceSwappedDuringTheSyncQuestionIsNotCopied() throws {
        let f = try TransferFixture()
        f.isSameVolume = { _, _ in false }
        try f.write("small", "src/small.txt")
        let large = f.url("src/large.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: large.path, contents: nil))
        XCTAssertEqual(truncate(large.path, (64 << 20) + 1), 0)  // sparse: syncs what waits before it
        try f.write("old", "dst/large.bin")
        let decider = ScriptedDecider([(.replace, false)], onFailure: { failure in
            guard failure.reason == .other(EIO) else { return .skip }
            // Another item takes the source's place while the user reads the sync question.
            try? FileManager.default.removeItem(at: large)
            try? Data("foreign".utf8).write(to: large)
            return .retry
        })
        let transfer = f.transfer(.move, ["src/small.txt", "src/large.bin"], to: "dst", decider: decider)
        let start = Date()
        transfer.now = { start }
        var syncs = 0
        transfer.syncVolume = { _ in
            syncs += 1
            return syncs == 1 ? EIO : 0
        }
        try transfer.prepare()
        let old = try FileStamp.read(f.url("dst/large.bin"))

        let outcome = transfer.run()

        XCTAssertEqual(decider.failures.map(\.reason), [.other(EIO), .changed])
        XCTAssertEqual(f.text("src/large.bin"), "foreign", "the foreign item stays where it is")
        XCTAssertEqual(try FileStamp.read(f.url("dst/large.bin")), old, "the old item was not replaced by it")
        XCTAssertEqual(names(f, "Trash"), [])
        XCTAssertEqual(outcome.skipped, [large])
        XCTAssertFalse(f.exists("src/small.txt"))
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testSourceSwappedDuringARootFailureIsAskedAfresh() throws {
        let f = try TransferFixture()
        f.isSameVolume = { _, _ in false }
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        XCTAssertEqual(chmod(f.url("src/A.txt").path, 0), 0)  // unreadable: the root copy fails
        var swapped = false
        let decider = ScriptedDecider([(.replace, false), (.skip, false)], onFailure: { _ in
            if !swapped {
                swapped = true
                try? FileManager.default.removeItem(at: f.url("src/A.txt"))
                try? Data("foreign".utf8).write(to: f.url("src/A.txt"))
            }
            return .retry
        })
        let transfer = f.transfer(.move, ["src/A.txt"], to: "dst", decider: decider)
        try transfer.prepare()
        let old = try FileStamp.read(f.url("dst/A.txt"))

        let outcome = transfer.run()

        XCTAssertEqual(decider.failures.map(\.reason).last, .changed)
        XCTAssertEqual(decider.conflicts.count, 2, "the foreign item is a new conflict, not the old answer")
        XCTAssertEqual(decider.conflicts.last?.source.size, 7)
        XCTAssertEqual(f.text("src/A.txt"), "foreign")
        XCTAssertEqual(try FileStamp.read(f.url("dst/A.txt")), old)
        XCTAssertEqual(names(f, "Trash"), [])
        XCTAssertEqual(outcome.skipped, [f.url("src/A.txt")])
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testMoveIntoALinkToAnotherDriveRemovesTheOriginal() throws {
        try requireDiskTests()
        let f = try TransferFixture()
        try f.write("a", "src/A.txt")
        try OwnImage.with(size: "20m", fileSystem: "HFS+") { image in
            try image.assertOwn(try image.volume())
            let link = f.url("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image.mountPoint)
            let environment = OperationEnvironment(trasher: FakeTrasher(folder: f.trash), partials: f.partials)
            let decider = ScriptedDecider(onFailure: { _ in .skip })
            let transfer = Transfer(
                TransferRequest(kind: .move, sources: [f.url("src/A.txt")], folder: link), environment: environment,
                control: OperationControl(), decider: decider) { _ in }
            try transfer.prepare()

            let outcome = transfer.run()

            XCTAssertEqual(decider.failures, [])
            XCTAssertEqual(outcome.keptOriginals, [])
            XCTAssertFalse(f.exists("src/A.txt"))
            XCTAssertEqual(try String(contentsOf: image.mountPoint.appendingPathComponent("A.txt"), encoding: .utf8), "a")
        }
    }

    func testSourceSwappedBeforeTakingTheTrashedNameIsNotMoved() throws {
        let f = try TransferFixture()
        try f.write("new", "src/A.txt")
        try f.write("old", "dst/A.txt")
        let decider = ScriptedDecider([(.replace, false), (.skip, false)])
        let transfer = f.transfer(.move, ["src/A.txt"], to: "dst", decider: decider)
        transfer.beforeTakingOldName = { _ in
            try? FileManager.default.removeItem(at: f.url("src/A.txt"))
            try? Data("foreign".utf8).write(to: f.url("src/A.txt"))
        }
        try transfer.prepare()

        let outcome = transfer.run()

        XCTAssertEqual(f.text("src/A.txt"), "foreign")
        XCTAssertEqual(f.text("dst/A.txt"), "old", "the old item came back from the Trash")
        XCTAssertEqual(names(f, "Trash"), [])
        XCTAssertEqual(decider.conflicts.count, 2)
        XCTAssertEqual(outcome.skipped, [f.url("src/A.txt")])
        XCTAssertEqual(outcome.undo, [])
    }

    func testMoveIntoAFolderThatCannotBeReadRemovesTheOriginal() throws {
        let f = try TransferFixture()
        f.isSameVolume = { _, _ in false }
        try f.write("a", "src/A.txt")
        let folder = try f.temp.folder("dst")
        XCTAssertEqual(chmod(folder.path, 0o300), 0)  // writable, not readable
        addTeardownBlock { chmod(folder.path, 0o700) }
        let decider = ScriptedDecider(onFailure: { _ in .skip })

        let outcome = try f.run(.move, ["src/A.txt"], to: "dst", decider: decider)

        XCTAssertEqual(decider.failures, [])
        XCTAssertEqual(outcome.keptOriginals, [])
        XCTAssertFalse(f.exists("src/A.txt"))
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        XCTAssertEqual(f.text("dst/A.txt"), "a")
    }
}
