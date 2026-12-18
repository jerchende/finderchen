import Darwin
import XCTest

@testable import FinderchenKit

/// The target folder of a transfer is the folder that was checked when the job was made, not whatever holds its
/// path when the job runs.
final class TransferTargetTests: XCTestCase {
    private func names(_ f: TransferFixture, _ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: f.url(folder).path)) ?? []).sorted()
    }

    private func rename(_ f: TransferFixture, _ from: String, _ to: String) {
        XCTAssertEqual(Darwin.rename(f.url(from).path, f.url(to).path), 0, "\(from) -> \(to)")
    }

    private func symlink(_ f: TransferFixture, _ relative: String, to destination: String) {
        XCTAssertEqual(Darwin.symlink(destination, f.url(relative).path), 0, relative)
    }

    func testATargetRenamedAndMadeAgainWhileTheJobWaitsGetsNothing() throws {
        let f = try TransferFixture()
        try f.write("a", "src/a.txt")
        try f.temp.folder("dst")
        let transfer = f.transfer(.copy, ["src/a.txt"], to: "dst", decider: ScriptedDecider())
        try transfer.prepare()
        // While the job waits in the queue, the user renames the folder and makes a new one under the old name.
        rename(f, "dst", "renamed")
        try f.temp.folder("dst")

        let outcome = transfer.run()

        XCTAssertEqual(outcome.failure, FileFailure(url: f.url("dst"), reason: .targetChanged))
        XCTAssertEqual(names(f, "dst"), [], "nothing lands in the new folder")
        XCTAssertEqual(names(f, "renamed"), [])
        XCTAssertEqual(outcome.placed, [])
        XCTAssertEqual(f.text("src/a.txt"), "a")
        XCTAssertEqual(f.partialLeftovers, [])
    }

    func testATargetReplacedByALinkIntoTheSourceGetsNothing() throws {
        let f = try TransferFixture()
        try f.write("x", "src/F/x.txt")
        try f.temp.folder("dst")
        let transfer = f.transfer(.copy, ["src/F"], to: "dst", decider: ScriptedDecider())
        try transfer.prepare()
        rename(f, "dst", "gone")
        symlink(f, "dst", to: f.url("src/F").path)

        let outcome = transfer.run()

        XCTAssertEqual(outcome.failure?.reason, .targetChanged)
        XCTAssertEqual(names(f, "src/F"), ["x.txt"], "the copy does not fill its own source")
        XCTAssertEqual(names(f, "gone"), [])
    }

    func testAFolderMovedIntoTheSourceMeanwhileIsRefusedAsIntoItself() throws {
        let f = try TransferFixture()
        try f.write("x", "src/F/x.txt")
        try f.temp.folder("dst/T")
        symlink(f, "via", to: f.url("dst").path)
        let transfer = f.transfer(.copy, ["src/F"], to: "via/T", decider: ScriptedDecider())
        try transfer.prepare()
        // The target folder itself stays the same, but now lies inside the source.
        rename(f, "dst", "src/F/dst")
        XCTAssertEqual(unlink(f.url("via").path), 0)
        symlink(f, "via", to: f.url("src/F/dst").path)

        let outcome = transfer.run()

        XCTAssertEqual(outcome.failure, FileFailure(url: f.url("src/F"), reason: .intoItself))
        XCTAssertEqual(names(f, "src/F/dst/T"), [])
    }

    func testATargetChangedBetweenTwoItemsKeepsWhatWasPlaced() throws {
        let f = try TransferFixture()
        try f.write("a", "src/a.txt")
        try f.write("b", "src/b.txt")
        try f.temp.folder("dst")
        let transfer = f.transfer(.copy, ["src/a.txt", "src/b.txt"], to: "dst", decider: ScriptedDecider())
        try transfer.prepare()
        var swapped = false
        f.onProgress = { progress in
            guard progress.items == 1, !swapped else { return }
            swapped = true
            self.rename(f, "dst", "renamed")
            _ = try? f.temp.folder("dst")
        }

        let outcome = transfer.run()

        XCTAssertTrue(swapped)
        XCTAssertEqual(outcome.failure?.reason, .targetChanged)
        XCTAssertEqual(names(f, "renamed"), ["a.txt"], "what was placed stays")
        XCTAssertEqual(outcome.placed, [f.url("dst/a.txt")], "and is reported as usual")
        XCTAssertEqual(names(f, "dst"), [])
    }

    func testATargetReachedThroughALinkAboveItStillWorks() throws {
        let f = try TransferFixture()
        try f.write("a", "src/a.txt")
        try f.temp.folder("real/dst")
        symlink(f, "via", to: f.url("real").path)

        let outcome = try f.run(.copy, ["src/a.txt"], to: "via/dst")

        XCTAssertNil(outcome.failure)
        XCTAssertEqual(f.text("real/dst/a.txt"), "a")
    }

    func testATargetThatIsALinkToAFolderStillWorks() throws {
        let f = try TransferFixture()
        try f.write("a", "src/a.txt")
        try f.temp.folder("real")
        symlink(f, "link", to: f.url("real").path)

        let outcome = try f.run(.copy, ["src/a.txt"], to: "link")

        XCTAssertNil(outcome.failure)
        XCTAssertEqual(f.text("real/a.txt"), "a")
    }

    func testALinkRepointedWhileTheJobWaitsGetsNothing() throws {
        let f = try TransferFixture()
        try f.write("a", "src/a.txt")
        try f.temp.folder("real")
        try f.temp.folder("other")
        symlink(f, "link", to: f.url("real").path)
        let transfer = f.transfer(.copy, ["src/a.txt"], to: "link", decider: ScriptedDecider())
        try transfer.prepare()
        XCTAssertEqual(unlink(f.url("link").path), 0)
        symlink(f, "link", to: f.url("other").path)

        let outcome = transfer.run()

        XCTAssertEqual(outcome.failure?.reason, .targetChanged)
        XCTAssertEqual(names(f, "other"), [])
        XCTAssertEqual(names(f, "real"), [])
    }
}

/// The same through the center: a copy prepared at the user's action and held before it runs.
@MainActor
final class CenterTargetTests: XCTestCase {
    func testAQueuedCopyWhoseTargetWasReplacedGetsNothing() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "slowA")
        try f.files.temp.folder("dst")
        let hold = Hold(expectation(description: "the copy waits to run"))
        f.center.hooks.beforeRun = { _ in hold.wait() }
        let copy = f.copy(["slowA"], to: "dst")
        await fulfillment(of: [hold.reached], timeout: 30)
        XCTAssertEqual(Darwin.rename(f.url("dst").path, f.url("renamed").path), 0)
        try f.files.temp.folder("dst")
        hold.release()

        let outcome = await within("copy ended") { await copy.value }

        XCTAssertEqual(outcome?.failure, FileFailure(url: f.url("dst"), reason: .targetChanged))
        XCTAssertFalse(f.files.exists("dst/slowA"))
        XCTAssertFalse(f.files.exists("renamed/slowA"))
    }
}
