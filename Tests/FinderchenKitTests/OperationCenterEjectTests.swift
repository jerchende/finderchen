import Darwin
import XCTest

@testable import FinderchenKit

/// A volume that is being ejected: every job checks the marks on its own thread before its first change, by path
/// and by the device of the nearest existing folder. Nothing here ejects anything: a mark is only a note.
@MainActor
final class OperationCenterEjectTests: XCTestCase {
    /// A volume path that is not the scratch folder: only the device can match.
    private let elsewhere = URL(fileURLWithPath: "/Volumes/Erfunden", isDirectory: true)

    private func device(_ f: CenterFixture) throws -> Int32 {
        try XCTUnwrap(Volumes.nearestFolderDevice(f.url("")))
    }

    private func ejecting(_ outcome: OperationOutcome?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(outcome?.failure?.reason, .ejecting("USB"), file: file, line: line)
    }

    func testEveryKindOfJobOnAVolumeBeingEjectedFailsAndChangesNothing() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a.txt")
        try f.files.write("s", "slow.txt")
        try f.files.temp.folder("to")
        f.center.markEjecting(elsewhere, device: try device(f), name: "USB")

        let renamed = await within("rename") { await f.center.rename(f.url("a.txt"), to: "b.txt") }
        XCTAssertEqual(renamed, .failure(FileFailure(url: f.url("a.txt"), reason: .ejecting("USB"))))
        let created = await within("new folder") { await f.center.createFolder(named: "neu", in: f.url("to")) }
        XCTAssertEqual(created, .failure(FileFailure(url: f.url("to"), reason: .ejecting("USB"))))
        ejecting(await within("trash") { await f.center.trash([f.url("a.txt")], decider: ScriptedDecider()) })
        ejecting(await within("clone") { await f.copy(["a.txt"], to: "to").value })
        ejecting(await within("queued copy") { await f.copy(["slow.txt"], to: "to").value })
        let move = TransferRequest(kind: .move, sources: [f.url("a.txt")], folder: f.url("to"))
        ejecting(await within("move") { await f.center.transfer(move, decider: ScriptedDecider(), prepared: {}) })

        XCTAssertEqual(f.files.storedNames("").sorted(), ["Trash", "a.txt", "slow.txt", "to"])
        XCTAssertEqual(f.files.storedNames("to"), [])
        XCTAssertEqual(f.files.storedNames("Trash"), [])
        XCTAssertEqual(f.files.partialLeftovers, [])
        XCTAssertTrue(f.center.jobs.isEmpty)
        XCTAssertNil(f.center.undoAction)

        f.center.unmarkEjecting(elsewhere)
        let again = await within("rename after the eject") { await f.center.rename(f.url("a.txt"), to: "b.txt") }
        XCTAssertEqual(again, .success(f.url("b.txt")))
    }

    func testAMarkMatchesByPathAndByDeviceWhateverTheSpelling() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "vol/a.txt")
        try f.files.write("b", "real/b.txt")
        try FileManager.default.createSymbolicLink(at: f.url("link"), withDestinationURL: f.url("real"))
        // By path only: the device is not known.
        f.center.markEjecting(f.url("vol"), device: nil, name: "USB")
        let inside = await within("inside") { await f.center.rename(f.url("vol/a.txt"), to: "x.txt") }
        XCTAssertEqual(inside, .failure(FileFailure(url: f.url("vol/a.txt"), reason: .ejecting("USB"))))
        let beside = await within("beside") { await f.center.rename(f.url("real/b.txt"), to: "c.txt") }
        XCTAssertEqual(beside, .success(f.url("real/c.txt")))
        f.center.unmarkEjecting(f.url("vol"))

        // By device: through a link, and for a place that does not exist yet.
        f.center.markEjecting(elsewhere, device: try device(f), name: "USB")
        let linked = await within("through the link") { await f.center.rename(f.url("link/c.txt"), to: "d.txt") }
        XCTAssertEqual(linked, .failure(FileFailure(url: f.url("link/c.txt"), reason: .ejecting("USB"))))
        let missing = await within("new folder below a missing one") {
            await f.center.createFolder(named: "neu", in: f.url("fehlt/auch"))
        }
        XCTAssertEqual(missing, .failure(FileFailure(url: f.url("fehlt/auch"), reason: .ejecting("USB"))))
        f.center.unmarkEjecting(elsewhere)
        XCTAssertEqual(f.files.storedNames("real"), ["c.txt"])
    }

    func testAnUndoOnAVolumeBeingEjectedIsRefusedAndItsEntryStays() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a.txt")
        _ = await within("rename") { await f.center.rename(f.url("a.txt"), to: "b.txt") }
        f.center.markEjecting(elsewhere, device: try device(f), name: "USB")
        for attempt in 1...3 {
            let refused = await within("undo \(attempt)") { await f.center.undo(decider: ScriptedDecider()) }
            ejecting(refused ?? nil)
            XCTAssertEqual(f.center.undoAction, .rename, "attempt \(attempt): the entry stays, it is never given up")
        }
        XCTAssertEqual(f.files.storedNames(""), ["Trash", "b.txt"])
        f.center.unmarkEjecting(elsewhere)
        let undone = await within("undo after the eject") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(undone??.failure)
        XCTAssertEqual(f.files.storedNames(""), ["Trash", "a.txt"])
        XCTAssertNil(f.center.undoAction)
    }

    /// The eject marks first and then looks at the places of the jobs: a job that is past its check is among them,
    /// every other one checks after the mark.
    func testAJobIsAmongTheJobsWithItsPlacesUntilItsCheckAndThenSeesTheMark() async throws {
        let f = try CenterFixture()
        try f.files.write("a", "a.txt")
        try f.files.write("s", "slow.txt")
        try f.files.temp.folder("to")
        let hold = Hold(expectation(description: "rename waits before its check"))
        f.center.hooks.beforeRun = { _ in hold.wait() }
        let rename = Task { await f.center.rename(f.url("a.txt"), to: "b.txt") }
        await fulfillment(of: [hold.reached], timeout: 30)
        XCTAssertEqual(f.center.jobs.map(\.places), [[f.url("a.txt")]])
        f.center.markEjecting(elsewhere, device: try device(f), name: "USB")
        hold.release()
        let result = await within("rename") { await rename.value }
        XCTAssertEqual(result, .failure(FileFailure(url: f.url("a.txt"), reason: .ejecting("USB"))))
        f.center.unmarkEjecting(elsewhere)
        f.center.hooks.beforeRun = nil

        // Waiting, preparing and undos show their places too.
        let held = Hold(expectation(description: "copy prepares"))
        f.center.hooks.beforePrepare = { _ in held.wait() }
        let copy = f.copy(["slow.txt"], to: "to")
        await fulfillment(of: [held.reached], timeout: 30)
        XCTAssertEqual(f.center.jobs.first?.places, [f.url("slow.txt"), f.url("to")])
        held.release()
        _ = await within("copy") { await copy.value }
        f.center.hooks.beforePrepare = nil
        let undoHeld = Hold(expectation(description: "undo waits on its lane"))
        f.center.hooks.beforeRun = { _ in undoHeld.wait() }
        let undo = Task { await f.center.undo(decider: ScriptedDecider()) }
        await fulfillment(of: [undoHeld.reached], timeout: 30)
        XCTAssertEqual(Set(f.center.jobs.first?.places ?? []), [f.url("to/slow.txt")])
        undoHeld.release()
        _ = await within("undo") { await undo.value }
    }

    func testTheNearestExistingFolderGivesTheDevice() throws {
        let f = try CenterFixture()
        try f.files.write("a", "real/a.txt")
        try FileManager.default.createSymbolicLink(at: f.url("link"), withDestinationURL: f.url("real"))
        let own = try device(f)
        XCTAssertEqual(Volumes.nearestFolderDevice(f.url("real/a.txt")), own)
        XCTAssertEqual(Volumes.nearestFolderDevice(f.url("link")), own)
        XCTAssertEqual(Volumes.nearestFolderDevice(f.url("fehlt/auch/nicht")), own)
        XCTAssertEqual(Volumes.nearestFolderDevice(URL(fileURLWithPath: "/")), Volumes.nearestFolderDevice(URL(fileURLWithPath: "/fehlt")))
    }

    func testTheFolderOnScreenKnowsItsDeviceAlsoThroughALink() throws {
        let f = try CenterFixture()
        try f.files.write("a", "real/a.txt")
        try FileManager.default.createSymbolicLink(at: f.url("link"), withDestinationURL: f.url("real"))
        let model = FolderModel()
        XCTAssertNil(model.folderDevice)
        model.open(f.url("link"))
        let deadline = Date().addingTimeInterval(10)
        while model.rows.isEmpty, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertEqual(model.rows.map(\.name), ["a.txt"])
        XCTAssertEqual(model.folderDevice, try device(f))
    }
}
