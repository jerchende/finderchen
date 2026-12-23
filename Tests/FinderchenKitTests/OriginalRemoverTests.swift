import Darwin
import XCTest

@testable import FinderchenKit

/// The originals of a move across volumes while someone else changes them: nothing outside the moved tree goes. The
/// copy lies on the same volume here, which makes no difference to the removal.
final class OriginalRemoverTests: XCTestCase {
    private func copyTree(_ f: TransferFixture) throws -> CopyResult {
        let copier = TreeCopier(control: OperationControl(), onBytes: { _ in }, onFailure: { _ in .cancel })
        return try copier.copy(f.url("X"), to: f.url("copy"))
    }

    private func remove(
        _ result: CopyResult, _ f: TransferFixture, afterLook: ((String) -> Void)? = nil
    ) -> OriginalRemover.Removal {
        let copy = ItemPath(f.url("copy"))
        return OriginalRemover.remove(
            result, source: f.url("X"), copy: copy, identity: Identity(path: copy.path), companions: Companions(),
            afterLook: afterLook)
    }

    private func swap(_ f: TransferFixture, _ relative: String, linkTo target: String) {
        XCTAssertEqual(rename(f.url(relative).path, f.url("aside").path), 0)
        XCTAssertEqual(symlink(f.url(target).path, f.url(relative).path), 0)
    }

    func testRemovesAnUnchangedTree() throws {
        let f = try TransferFixture()
        for name in ["a.txt", "Sub/b.txt", "Sub/Deep/c.txt", "Other/d.txt"] { try f.write("text", "X/" + name) }
        try FileManager.default.createDirectory(at: f.url("X/Empty"), withIntermediateDirectories: true)
        XCTAssertEqual(symlink("a.txt", f.url("X/link").path), 0)

        let result = try copyTree(f)
        var most = 0
        XCTAssertEqual(remove(result, f) { _ in most = max(most, openItems(in: f)) }, .all)

        XCTAssertLessThanOrEqual(most, 2, "the folder around the root and one more")
        XCTAssertFalse(f.exists("X"))
        XCTAssertTrue(f.exists("copy/Sub/Deep/c.txt"))
        XCTAssertEqual(openItems(in: f), 0)
    }

    func testRemovesASingleFile() throws {
        let f = try TransferFixture()
        try f.write("text", "X")

        XCTAssertEqual(remove(try copyTree(f), f), .all)

        XCTAssertFalse(f.exists("X"))
    }

    func testAChangedFileAndItsFoldersStay() throws {
        let f = try TransferFixture()
        for name in ["Sub/a.txt", "b.txt"] { try f.write("text", "X/" + name) }
        let result = try copyTree(f)
        try f.write("changed meanwhile", "X/Sub/a.txt")

        XCTAssertEqual(remove(result, f), .some)

        XCTAssertTrue(f.exists("X/Sub/a.txt"))
        XCTAssertFalse(f.exists("X/b.txt"))
    }

    func testWhatIsGoneAlreadyCountsAsGone() throws {
        let f = try TransferFixture()
        for name in ["Sub/a.txt", "b.txt"] { try f.write("text", "X/" + name) }
        let result = try copyTree(f)
        try FileManager.default.removeItem(at: f.url("X/Sub"))

        XCTAssertEqual(remove(result, f), .all)
    }

    func testAFolderSwappedForALinkRightBeforeAFileGoesLeadsNowhereElse() throws {
        for (swapped, inside) in [("X/Sub", "a.txt"), ("X", "Sub/a.txt")] {
            let f = try TransferFixture()
            try f.write("private", "outside/" + inside)
            try f.write("text", "X/Sub/a.txt")
            let result = try copyTree(f)
            var isSwapped = false

            let removal = remove(result, f) { path in
                guard path.hasSuffix("/a.txt"), !isSwapped else { return }
                isSwapped = true
                self.swap(f, swapped, linkTo: "outside")
            }

            XCTAssertTrue(isSwapped)
            XCTAssertTrue(f.exists("outside/" + inside), swapped)
            XCTAssertNotEqual(removal, .all, swapped)
        }
    }

    func testAFolderSwappedForALinkRightBeforeAFolderGoesLeadsNowhereElse() throws {
        let f = try TransferFixture()
        for name in ["outside/Empty", "X/Sub/Empty"] {
            try FileManager.default.createDirectory(at: f.url(name), withIntermediateDirectories: true)
        }
        let result = try copyTree(f)
        var isSwapped = false

        let removal = remove(result, f) { path in
            guard path.hasSuffix("/Empty") else { return }
            isSwapped = true
            self.swap(f, "X/Sub", linkTo: "outside")
        }

        XCTAssertTrue(isSwapped)
        XCTAssertTrue(f.exists("outside/Empty"))
        XCTAssertNotEqual(removal, .all)
    }

    /// A file server lists what it likes, also a name that leads out of its folder.
    func testANameThatLeadsOutOfTheTreeIsNotFollowed() throws {
        let f = try TransferFixture()
        try f.write("private", "outside/a.txt")
        try f.write("text", "X/b.txt")
        var result = try copyTree(f)
        let listed = f.url("X").appendingPathComponent("../outside/a.txt")
        result.entries.append(CopiedEntry(source: listed, stamp: try FileStamp.read(listed), isFolder: false))

        XCTAssertEqual(remove(result, f), .some)

        XCTAssertTrue(f.exists("outside/a.txt"))
    }
}
