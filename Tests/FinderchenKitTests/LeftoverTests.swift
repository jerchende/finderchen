import Darwin
import XCTest

@testable import FinderchenKit

@MainActor
final class LeftoverTests: XCTestCase {
    /// The pid of a process that has ended.
    private func deadProcess() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        XCTAssertFalse(Leftovers.isAlive(process.processIdentifier))
        return process.processIdentifier
    }

    private func partialName(installation: String = "0badc0de", pid: Int32) -> String {
        ".finderchen-\(installation)-\(pid)-\(UUID().uuidString).partial"
    }

    /// Starts the cleaning of `folder` and waits until it is done.
    private func clean(_ f: CenterFixture, _ folder: URL) async {
        let done = expectation(description: "cleaned")
        f.center.hooks.afterCleaning = { _ in done.fulfill() }
        f.center.cleanLeftovers(in: folder)
        await fulfillment(of: [done], timeout: 30)
    }

    func testTheLeftoverOfADeadProcessGoes() async throws {
        let f = try CenterFixture()
        let dead = partialName(pid: try deadProcess())
        try f.files.write("half", dead)
        try f.files.write("half", "sub/" + partialName(pid: try deadProcess()))
        try f.files.write("x", "\(dead)-not-quite")
        let deadFolder = partialName(pid: try deadProcess())
        try f.files.write("half", "\(deadFolder)/inner")
        await clean(f, f.files.root)
        XCTAssertFalse(f.files.exists(dead))
        XCTAssertFalse(f.files.exists(deadFolder))
        XCTAssertEqual(f.files.partialLeftovers.count, 1, "only directly in the opened folder")
        XCTAssertTrue(f.files.exists("\(dead)-not-quite"))
    }

    func testOthersStay() async throws {
        let f = try CenterFixture()
        let secondInstance = partialName(pid: getppid())
        let otherInstallation = partialName(installation: "feedf00d", pid: try deadProcess())
        let ownInUse = f.files.partials.make()
        for name in [secondInstance, otherInstallation, ownInUse] { try f.files.write("busy", name) }
        await clean(f, f.files.root)
        XCTAssertTrue(f.files.exists(secondInstance))
        XCTAssertTrue(f.files.exists(otherInstallation))
        XCTAssertTrue(f.files.exists(ownInUse))
    }

    func testThePartialOfARunningJobStays() async throws {
        let f = try CenterFixture()
        try f.files.folderWithUnreadableFile("slowDir")
        try f.files.temp.folder("to")
        let decider = BlockingDecider(self, failure: .skip)
        let job = f.copy(["slowDir"], to: "to", decider: decider)
        await fulfillment(of: [decider.asked], timeout: 30)
        let partial = try XCTUnwrap(f.files.storedNames("to").first)
        XCTAssertTrue(PartialNames.matches(partial))
        await clean(f, f.url("to"))
        XCTAssertEqual(f.files.storedNames("to"), [partial])
        decider.release()
        let outcome = await within("copied") { await job.value }
        XCTAssertNil(try XCTUnwrap(outcome).failure)
        XCTAssertEqual(f.files.storedNames("to"), ["slowDir"])
    }

    func testOncePerFolderAndStart() async throws {
        let f = try CenterFixture()
        await clean(f, f.files.root)
        let dead = partialName(pid: try deadProcess())
        try f.files.write("half", dead)
        let again = expectation(description: "cleaned again")
        again.isInverted = true
        f.center.hooks.beforeCleaning = { _ in again.fulfill() }
        f.center.cleanLeftovers(in: f.files.root)
        f.center.cleanLeftovers(in: URL(fileURLWithPath: f.files.root.path + "/", isDirectory: true))
        // A rename on the same lane runs after any cleaning that was queued.
        _ = await f.center.createFolder(named: "probe", in: f.files.root)
        await fulfillment(of: [again], timeout: 0.1)
        XCTAssertTrue(f.files.exists(dead))
    }

    func testLoadingTheFolderDoesNotWaitForTheCleaning() async throws {
        let f = try CenterFixture()
        try f.files.write("half", partialName(pid: try deadProcess()))
        try f.files.write("x", "visible")
        let hold = Hold(expectation(description: "cleaning started"))
        let done = expectation(description: "cleaned")
        f.center.hooks.beforeCleaning = { _ in hold.wait() }
        f.center.hooks.afterCleaning = { _ in done.fulfill() }
        defer { hold.release() }

        let model = FolderModel()
        let loaded = expectation(description: "loaded")
        loaded.assertForOverFulfill = false
        model.onChange = { _ in if model.rows.contains(where: { $0.name == "visible" }) { loaded.fulfill() } }
        f.center.cleanLeftovers(in: f.files.root)
        model.open(f.files.root)
        await fulfillment(of: [hold.reached, loaded], timeout: 30)
        XCTAssertEqual(f.files.partialLeftovers.count, 1, "still cleaning")
        hold.release()
        await fulfillment(of: [done], timeout: 30)
        XCTAssertEqual(f.files.partialLeftovers, [])
    }
}
