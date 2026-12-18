import Darwin
import XCTest

@testable import FinderchenKit

/// Moves an item like a program that takes the URL's path as it is, a trailing slash included: with the slash,
/// `rename` moves what a link points to. Records every URL it gets. Never the user's Trash.
final class SlashKeepingTrasher: Trasher, @unchecked Sendable {
    private let own: TempFolder
    let urls = Log<URL>()
    var folder: URL { own.url }

    init() throws { own = try TempFolder() }

    func trash(_ url: URL) throws -> URL {
        urls.append(url)
        return try Self.move(url, into: folder)
    }

    static func move(_ url: URL, into folder: URL) throws -> URL {
        let target = folder.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent, isDirectory: false)
        guard rename(url.path(percentEncoded: false), target.path) == 0 else { throw FileFailure(url: url, errno: errno) }
        return target
    }
}

/// Every operation on a link to a folder, a link to a file and a dangling link acts on the link and leaves what it
/// points to alone, whether the link comes as the list addresses it or with a trailing slash (as another program may
/// hand it over). Real files throughout; only the Trash is a folder of the test.
@MainActor
final class LinkOperationTests: XCTestCase {
    private enum Spelling: CaseIterable { case listed, slashed }

    /// "src" holds `target/inner`, `file.txt` and the three links; "dest" is empty.
    private func fixture(trasher: (any Trasher)? = nil) throws -> CenterFixture {
        let f = try CenterFixture(trasher: trasher ?? SlashKeepingTrasher())
        try f.files.write("inner", "src/target/inner")
        try f.files.write("file", "src/file.txt")
        try FileManager.default.createDirectory(at: f.url("dest"), withIntermediateDirectories: false)
        XCTAssertEqual(symlink("target", f.url("src/toFolder").path), 0)
        XCTAssertEqual(symlink("file.txt", f.url("src/toFile").path), 0)
        XCTAssertEqual(symlink("nothing", f.url("src/dangling").path), 0)
        return f
    }

    private static let links = ["toFolder": "target", "toFile": "file.txt", "dangling": "nothing"]

    /// The link `name` of "src" as the list builds it, or with a trailing slash.
    private func url(_ f: CenterFixture, _ name: String, _ spelling: Spelling, in folder: String = "src") throws -> URL {
        let item = try XCTUnwrap(try DirectoryReader.read(f.url(folder)).first { $0.name == name }, name)
        XCTAssertTrue(item.isSymlink, name)
        switch spelling {
        case .listed: return item.url(in: f.url(folder))
        case .slashed: return f.url(folder).appendingPathComponent(name, isDirectory: true)
        }
    }

    private func assertLink(
        _ f: CenterFixture, _ relative: String, to destination: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        var info = stat()
        XCTAssertEqual(lstat(f.url(relative).path, &info), 0, relative, file: file, line: line)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK, "\(relative) is a link", file: file, line: line)
        XCTAssertEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: f.url(relative).path), destination,
            file: file, line: line)
    }

    private func assertGone(_ f: CenterFixture, _ relative: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(FileChecks.info(f.url(relative)), "\(relative) is gone", file: file, line: line)
    }

    /// What the links point to is where it was, as it was.
    private func assertTargetsUntouched(_ f: CenterFixture, file: StaticString = #filePath, line: UInt = #line) {
        let folder = FileChecks.info(f.url("src/target"))
        XCTAssertEqual(folder.map { $0.st_mode & S_IFMT }, S_IFDIR, "the target folder stays", file: file, line: line)
        XCTAssertEqual(f.files.text("src/target/inner"), "inner", file: file, line: line)
        XCTAssertEqual(f.files.text("src/file.txt"), "file", file: file, line: line)
        XCTAssertNil(FileChecks.info(f.url("src/nothing")), file: file, line: line)
    }

    private func undo(_ f: CenterFixture, file: StaticString = #filePath, line: UInt = #line) async {
        let outcome = await within("undo") { await f.center.undo(decider: ScriptedDecider()) }
        XCTAssertNil(outcome??.failure, file: file, line: line)
        XCTAssertNotNil(outcome ?? nil, "there was something to undo", file: file, line: line)
    }

    private func transfer(
        _ f: CenterFixture, _ kind: TransferRequest.Kind, _ sources: [URL], to folder: String,
        decider: ScriptedDecider = ScriptedDecider()
    ) async -> OperationOutcome? {
        let request = TransferRequest(kind: kind, sources: sources, folder: f.url(folder))
        return await within("transfer") { await f.center.transfer(request, decider: decider, prepared: {}) }
    }

    /// The test Trash has teeth: given a link with a slash, it moves what the link points to.
    func testTheTestTrashFollowsATrailingSlash() throws {
        let f = try fixture()
        let trash = try SlashKeepingTrasher()
        _ = try trash.trash(f.url("src").appendingPathComponent("toFolder", isDirectory: true))
        assertLink(f, "src/toFolder", to: "target")
        XCTAssertNil(FileChecks.info(f.url("src/target")), "the target went")
    }

    // MARK: - Rename

    func testRenameAndItsUndoActOnTheLink() async throws {
        for spelling in Spelling.allCases {
            for (name, destination) in Self.links {
                let f = try fixture()
                let source = try url(f, name, spelling)
                let result = await within("rename") { await f.center.rename(source, to: "renamed") }
                let renamed = try XCTUnwrap(result).get()
                XCTAssertEqual(renamed.lastPathComponent, "renamed")
                XCTAssertFalse(renamed.hasDirectoryPath, "the new address of a link has no slash either")
                assertLink(f, "src/renamed", to: destination)
                assertGone(f, "src/" + name)
                assertTargetsUntouched(f)

                await undo(f)
                assertLink(f, "src/" + name, to: destination)
                assertGone(f, "src/renamed")
                assertTargetsUntouched(f)
            }
        }
    }

    // MARK: - Copy and move

    func testCopyAndItsUndoActOnTheLink() async throws {
        for spelling in Spelling.allCases {
            for (name, destination) in Self.links {
                let f = try fixture()
                let outcome = await transfer(f, .copy, [try url(f, name, spelling)], to: "dest")
                XCTAssertNil(outcome?.failure)
                assertLink(f, "dest/" + name, to: destination)
                assertLink(f, "src/" + name, to: destination)
                XCTAssertEqual(f.files.storedNames("dest"), [name], "the link, not what it points to")
                assertTargetsUntouched(f)

                await undo(f)
                assertGone(f, "dest/" + name)
                assertLink(f, "src/" + name, to: destination)
                assertTargetsUntouched(f)
            }
        }
    }

    func testMoveOnTheSameVolumeAndItsUndoActOnTheLink() async throws {
        for spelling in Spelling.allCases {
            for (name, destination) in Self.links {
                let f = try fixture()
                let outcome = await transfer(f, .move, [try url(f, name, spelling)], to: "dest")
                XCTAssertNil(outcome?.failure)
                assertLink(f, "dest/" + name, to: destination)
                assertGone(f, "src/" + name)
                assertTargetsUntouched(f)

                await undo(f)
                assertLink(f, "src/" + name, to: destination)
                assertGone(f, "dest/" + name)
                assertTargetsUntouched(f)
            }
        }
    }

    // MARK: - Replace

    /// The link is the old item at the target: it goes to the Trash as a link, and comes back as one.
    func testReplacingALinkAndTheUndoActOnTheLink() async throws {
        for (name, destination) in Self.links {
            let f = try fixture()
            // Links in "dest" to the real targets in "src", so a replace that followed one would take them.
            let absolute = destination == "nothing" ? f.url("src/nothing").path : f.url("src/" + destination).path
            XCTAssertEqual(symlink(absolute, f.url("dest/" + name).path), 0)
            try f.files.write("new", "new/" + name)
            let decider = ScriptedDecider([(.replace, false)])
            let outcome = await transfer(f, .copy, [f.url("new/" + name)], to: "dest", decider: decider)
            XCTAssertNil(outcome?.failure)
            XCTAssertEqual(decider.conflicts.count, 1)
            XCTAssertEqual(f.files.text("dest/" + name), "new")
            assertTargetsUntouched(f)

            await undo(f)
            assertLink(f, "dest/" + name, to: absolute)
            assertTargetsUntouched(f)
        }
    }

    // MARK: - Trash and delete for good

    /// Through the real Trash's own argument: whatever spelling comes, `trashItem` gets the link without a slash, and
    /// a mover that would follow a slash moves the link.
    func testTheTrashAndItsUndoActOnTheLink() async throws {
        for spelling in Spelling.allCases {
            for (name, destination) in Self.links {
                let trash = try SlashKeepingTrasher()
                let passed = Log<URL>()
                let system = SystemTrasher(trashItem: { url in
                    passed.append(url)
                    return try SlashKeepingTrasher.move(url, into: trash.folder)
                })
                let f = try fixture(trasher: system)
                let source = try url(f, name, spelling)
                let outcome = await within("trash") { await f.center.trash([source], decider: ScriptedDecider()) }
                XCTAssertEqual(outcome?.trashed.count, 1)
                XCTAssertEqual(passed.items.count, 1)
                let argument = try XCTUnwrap(passed.items.first)
                XCTAssertFalse(argument.absoluteString.hasSuffix("/"), argument.absoluteString)
                XCTAssertEqual(argument.path, f.url("src/" + name).path)
                assertGone(f, "src/" + name)
                assertTargetsUntouched(f)

                await undo(f)
                assertLink(f, "src/" + name, to: destination)
                assertTargetsUntouched(f)
            }
        }
    }

    /// On a volume without Trash: deleted for good after the question, the link alone. There is no undo for it.
    func testDeleteForGoodRemovesTheLinkOnly() async throws {
        for spelling in Spelling.allCases {
            for name in Self.links.keys {
                let f = try fixture(trasher: FakeTrasher.unavailable)
                let decider = ScriptedDecider(allowsDeletion: true)
                let source = try url(f, name, spelling)
                let outcome = await within("delete") { await f.center.trash([source], decider: decider) }
                XCTAssertEqual(decider.deletionRequests.count, 1)
                XCTAssertEqual(outcome?.deletedForGood.count, 1)
                assertGone(f, "src/" + name)
                assertTargetsUntouched(f)
                XCTAssertNil(f.center.undoAction)
            }
        }
    }
}
