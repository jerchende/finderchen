import XCTest

@testable import FinderchenKit

final class PartialNamesTests: XCTestCase {
    private let mine = "0a1b2c3d"
    private let other = "ffeeddcc"

    func testMadeNameMatchesTheForm() {
        let names = PartialNames(installation: mine, processID: 4242)
        let name = names.make()
        XCTAssertTrue(PartialNames.matches(name))
        XCTAssertTrue(name.hasPrefix(".finderchen-\(mine)-4242-"))
        XCTAssertTrue(name.hasSuffix(".partial"))
        XCTAssertNotEqual(name, names.make())
    }

    func testOrdinaryNamesDoNotMatch() {
        XCTAssertFalse(PartialNames.matches(".finderchen-notizen.partial"))
        XCTAssertFalse(PartialNames.matches("report.partial"))
        XCTAssertFalse(PartialNames.matches(".finderchen-0a1b2c3d-1-\(UUID().uuidString)"))
        XCTAssertFalse(PartialNames.matches(".finderchen-0a1b2c3d-x-\(UUID().uuidString).partial"))
        XCTAssertFalse(PartialNames.matches(""))
    }

    func testForeignInstallationIsNeverLeftover() {
        let foreign = PartialNames(installation: other, processID: 1).make()
        let names = PartialNames(installation: mine, processID: 2)
        XCTAssertTrue(PartialNames.matches(foreign))
        XCTAssertFalse(names.isLeftover(foreign, isAlive: { _ in false }))
    }

    func testOwnInstallationWithLivingOtherProcessIsNotLeftover() {
        let name = PartialNames(installation: mine, processID: 777).make()
        let names = PartialNames(installation: mine, processID: 2)
        XCTAssertFalse(names.isLeftover(name, isAlive: { $0 == 777 }))
        XCTAssertTrue(names.isLeftover(name, isAlive: { _ in false }))
    }

    func testOwnProcessIsLeftoverOnlyWhenNotActive() {
        let names = PartialNames(installation: mine, processID: 2)
        let name = names.make()
        XCTAssertFalse(names.isLeftover(name, isAlive: { _ in true }))
        XCTAssertFalse(names.isLeftover(name, isAlive: { _ in false }), "active names are never leftovers")
        names.release(name)
        XCTAssertTrue(names.isLeftover(name, isAlive: { _ in true }), "own pid alive does not matter once released")
    }

    func testTwoInstancesWithTheSameIdsDoNotKnowEachOther() {
        // There must be exactly one PartialNames per process: a second one does not know the first one's
        // active names and would call a file that is still being written a leftover.
        let first = PartialNames(installation: mine, processID: 2)
        let second = PartialNames(installation: mine, processID: 2)
        let name = first.make()
        XCTAssertFalse(first.isLeftover(name, isAlive: { _ in true }))
        XCTAssertTrue(second.isLeftover(name, isAlive: { _ in true }))
    }

    func testNonMatchingNameIsNeverLeftover() {
        let names = PartialNames(installation: mine, processID: 2)
        XCTAssertFalse(names.isLeftover(".finderchen-notizen.partial", isAlive: { _ in false }))
    }

    func testConcurrentUseIsSafe() {
        let names = PartialNames(installation: mine, processID: 2)
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            let name = names.make()
            names.release(name)
        }
    }

    // MARK: - Installation id

    private func isHex8(_ text: String) -> Bool {
        text.range(of: "^[0-9a-f]{8}$", options: .regularExpression) != nil
    }

    func testInstallationIsCreatedAndStable() throws {
        let temp = try TempFolder()
        let first = PartialNames.installation(in: temp.url)
        XCTAssertTrue(isHex8(first))
        XCTAssertEqual(PartialNames.installation(in: temp.url), first)
        XCTAssertEqual(try String(contentsOf: temp.url.appendingPathComponent("installation"), encoding: .utf8), first)
    }

    func testDamagedInstallationFileYieldsAFreshId() throws {
        let temp = try TempFolder()
        try "garbage\u{0}\u{1}".write(to: temp.url.appendingPathComponent("installation"), atomically: true, encoding: .utf8)
        let id = PartialNames.installation(in: temp.url)
        XCTAssertTrue(isHex8(id))
        XCTAssertEqual(PartialNames.installation(in: temp.url), id)
    }

    func testUnwritableOrMissingFolderStillYieldsAnId() throws {
        let temp = try TempFolder()
        let missing = temp.url.appendingPathComponent("missing")
        let id = PartialNames.installation(in: missing)
        XCTAssertTrue(isHex8(id))
        XCTAssertEqual(PartialNames.installation(in: missing), id, "the folder is created, so the id stays")
        let locked = try temp.folder("locked")
        XCTAssertEqual(chmod(locked.path, 0o500), 0)
        defer { _ = chmod(locked.path, 0o700) }
        XCTAssertTrue(isHex8(PartialNames.installation(in: locked)))
    }

    // MARK: - DirectoryReader

    func testDirectoryReaderNeverListsPartialNames() throws {
        let temp = try TempFolder()
        let partial = PartialNames(installation: mine, processID: 2).make()
        try temp.file(partial)
        try temp.file(".finderchen-notizen.partial")
        try temp.file(".hidden")
        try temp.file("visible")
        for items in [try DirectoryReader.read(temp.url), try DirectoryReader.readWithReaddir(temp.url)] {
            let names = Set(items.map(\.name))
            XCTAssertFalse(names.contains(partial))
            XCTAssertEqual(names, [".finderchen-notizen.partial", ".hidden", "visible"])
        }
    }
}
