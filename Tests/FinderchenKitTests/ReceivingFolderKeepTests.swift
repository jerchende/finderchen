import Darwin
import XCTest

@testable import FinderchenKit

/// Files that have arrived are kept in a visible folder of the target, never deleted unless the user said so.
final class ReceivingFolderKeepTests: XCTestCase {
    private let keptName = "Empfangene Dateien"

    /// Held until the test ends: the folder goes with it.
    private var temps: [TempFolder] = []

    private func make() throws -> (TempFolder, ReceivingFolder) {
        let temp = try TempFolder()
        temps.append(temp)
        let target = try temp.folder("ziel")
        let folder = try ReceivingFolder.create(in: target, partials: PartialNames(installation: "0badc0de")).get()
        folder.bind()
        return (temp, folder)
    }

    private func names(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    private func write(_ file: String, in folder: ReceivingFolder) throws {
        try Data("neu".utf8).write(to: folder.url.appendingPathComponent(file))
    }

    private var trash: URL { temps[0].url.appendingPathComponent("Trash") }

    private func finish(_ folder: ReceivingFolder, giveUp: (String) -> Bool = { _ in false }, noTrash: Bool = false)
        -> ReceivingFolder.Ending
    {
        try? FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        return folder.finish(giveUp: giveUp, as: keptName, trasher: noTrash ? FakeTrasher.unavailable : FakeTrasher(folder: trash))
    }

    func testAFolderThatCannotBeRenamedStaysHiddenWithEverythingInIt() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        chmod(folder.target.path, 0o555)
        defer { chmod(folder.target.path, 0o755) }
        XCTAssertEqual(finish(folder), .hidden(names: ["shot.png"], trashed: [], notTrashed: []))
        XCTAssertEqual(names(folder.url), ["shot.png"])
        XCTAssertEqual(finish(folder), .empty(trashed: []), "called twice: nothing more happens")
        XCTAssertEqual(names(folder.url), ["shot.png"])
    }

    func testALateReportFindsItsFileInTheKeptFolder() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        guard case let .kept(place, _, _, _) = finish(folder) else { return XCTFail("not kept") }
        guard case let .kept(found) = folder.lateArrival("shot.png") else { return XCTFail("not found where it lies") }
        XCTAssertEqual(found, place)
        guard case .absent = folder.lateArrival("other.png") else { return XCTFail("never there") }
        // Another folder of that name is not ours.
        try FileManager.default.moveItem(at: place, to: folder.target.appendingPathComponent("weg"))
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: place.appendingPathComponent("shot.png"))
        guard case .absent = folder.lateArrival("shot.png") else { return XCTFail("a stranger's folder") }
    }

    func testAGivenUpFileThatVanishedIsNotCalledTrashed() throws {
        let (_, folder) = try make()
        try write("gone.png", in: folder)
        // The other app takes it away in the moment it is given up; there is no Trash.
        let ending = finish(folder, giveUp: { name in
            try? FileManager.default.removeItem(at: folder.url.appendingPathComponent(name))
            return true
        }, noTrash: true)
        XCTAssertEqual(ending, .empty(trashed: []))
    }

    func testAnUnreadableFolderOfOursIsNotCalledMoved() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        chmod(folder.url.path, 0)
        defer { chmod(folder.url.path, 0o700) }
        XCTAssertEqual(finish(folder), .unreadable(trashed: []))
        chmod(folder.url.path, 0o700)
        XCTAssertEqual(names(folder.url), ["shot.png"], "left as it is")
    }

    /// The folder can no longer be read after something went to the Trash: what went is still named as trashed,
    /// not as left in the folder.
    func testAFolderThatTurnsUnreadableAfterTheTrashStillNamesWhatWent() throws {
        let (_, folder) = try make()
        try write("given-up.png", in: folder)
        try write("kept.png", in: folder)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let trasher = LockingTrasher(inner: FakeTrasher(folder: trash), locks: folder.url.path)
        defer { chmod(folder.url.path, 0o700) }
        let ending = folder.finish(giveUp: { $0 == "given-up.png" }, as: keptName, trasher: trasher)
        XCTAssertEqual(ending, .unreadable(trashed: ["given-up.png"]))
        chmod(folder.url.path, 0o700)
        XCTAssertEqual(names(folder.url), ["kept.png"], "left as it is")
    }

    func testAFolderThatWasNeverBoundIsLeftAloneAndOnlyAMissingOneIsMoved() throws {
        let temp = try TempFolder()
        temps.append(temp)
        let target = try temp.folder("ziel")
        let partials = PartialNames(installation: "0badc0de")
        let unbound = try ReceivingFolder.create(in: target, partials: partials).get()
        try write("shot.png", in: unbound)
        XCTAssertEqual(finish(unbound), .unreadable(trashed: []), "there, but not known to be ours")
        XCTAssertEqual(names(unbound.url), ["shot.png"])
        let missing = try ReceivingFolder.create(in: target, partials: partials).get()
        XCTAssertEqual(rmdir(missing.url.path), 0)
        XCTAssertEqual(finish(missing), .moved)
    }

    func testEverythingLeftGetsAFreeVisibleFolder() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        try write("b.jpg", in: folder)
        try write("fremd.txt", in: folder)
        let kept = folder.target.appendingPathComponent(keptName, isDirectory: true)
        XCTAssertEqual(finish(folder), .kept(folder: kept, names: ["b.jpg", "fremd.txt", "shot.png"], trashed: [], notTrashed: []))
        XCTAssertEqual(names(folder.target), [keptName])
        XCTAssertEqual(names(kept), ["b.jpg", "fremd.txt", "shot.png"])
    }

    func testWhatIsGivenUpGoesToTheTrashAndTheRestIsKept() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        try write("b.jpg", in: folder)
        let kept = folder.target.appendingPathComponent(keptName, isDirectory: true)
        XCTAssertEqual(
            finish(folder, giveUp: { $0 == "b.jpg" }),
            .kept(folder: kept, names: ["shot.png"], trashed: ["b.jpg"], notTrashed: []))
        XCTAssertEqual(names(trash), ["b.jpg"])
        XCTAssertEqual(names(kept), ["shot.png"])
    }

    func testAllGivenUpLeavesNothingButTheTrash() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        XCTAssertEqual(finish(folder, giveUp: { _ in true }), .empty(trashed: ["shot.png"]))
        XCTAssertEqual(names(folder.target), [])
        XCTAssertEqual(names(trash), ["shot.png"])
    }

    func testWithoutATrashWhatWasGivenUpStaysVisible() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        let kept = folder.target.appendingPathComponent(keptName, isDirectory: true)
        XCTAssertEqual(
            finish(folder, giveUp: { _ in true }, noTrash: true),
            .kept(folder: kept, names: ["shot.png"], trashed: [], notTrashed: ["shot.png"]))
        XCTAssertEqual(names(kept), ["shot.png"])
    }

    func testTakenNamesAreSkippedAndNothingIsOverwritten() throws {
        let (_, folder) = try make()
        try FileManager.default.createDirectory(
            at: folder.target.appendingPathComponent(keptName), withIntermediateDirectories: false)
        try Data("alt".utf8).write(to: folder.target.appendingPathComponent("\(keptName) 2"))
        try write("shot.png", in: folder)
        XCTAssertEqual(
            finish(folder),
            .kept(folder: folder.target.appendingPathComponent("\(keptName) 3", isDirectory: true), names: ["shot.png"], trashed: [], notTrashed: []))
        XCTAssertEqual(names(folder.target.appendingPathComponent(keptName)), [])
        XCTAssertEqual(try String(contentsOf: folder.target.appendingPathComponent("\(keptName) 2"), encoding: .utf8), "alt")
    }

    func testANameTakenInTheMomentOfTheRenameIsLeftAlone() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        let target = folder.target
        folder.beforeRename = { candidate in
            if candidate == "Empfangene Dateien" {
                try? Data("schnell".utf8).write(to: target.appendingPathComponent(candidate))
            }
        }
        XCTAssertEqual(
            finish(folder),
            .kept(folder: target.appendingPathComponent("\(keptName) 2", isDirectory: true), names: ["shot.png"], trashed: [], notTrashed: []))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent(keptName), encoding: .utf8), "schnell")
    }

    func testOurFolderReplacedBySomethingElseIsNeverTouched() throws {
        let (temp, folder) = try make()
        try write("shot.png", in: folder)
        let away = temp.url.appendingPathComponent("weg")
        try FileManager.default.moveItem(at: folder.url, to: away)
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: false)
        try Data("fremd".utf8).write(to: folder.url.appendingPathComponent("shot.png"))
        XCTAssertEqual(finish(folder, giveUp: { _ in true }), .moved)
        XCTAssertFalse(names(folder.target).contains(keptName))
        XCTAssertEqual(names(folder.url), ["shot.png"], "the other folder is untouched")
        XCTAssertEqual(names(away), ["shot.png"])
        XCTAssertEqual(names(trash), [])
    }

    func testAnEmptyFolderGoes() throws {
        let (_, folder) = try make()
        XCTAssertEqual(finish(folder), .empty(trashed: []))
        XCTAssertEqual(names(folder.target), [])
    }

    func testALinkInsideIsKeptAsALinkAndNeverFollowed() throws {
        let (temp, folder) = try make()
        let outside = try temp.folder("draussen")
        try Data("bleibt".utf8).write(to: outside.appendingPathComponent("wichtig.txt"))
        try FileManager.default.createSymbolicLink(at: folder.url.appendingPathComponent("link"), withDestinationURL: outside)
        try write("shot.png", in: folder)
        XCTAssertEqual(
            finish(folder),
            .kept(folder: folder.target.appendingPathComponent(keptName, isDirectory: true), names: ["link", "shot.png"], trashed: [], notTrashed: []))
        var info = stat()
        XCTAssertEqual(lstat(folder.target.appendingPathComponent("\(keptName)/link").path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(names(outside), ["wichtig.txt"])
    }

    func testAReceivingFolderHasANameOfItsOwnThatTheListHides() throws {
        let (_, folder) = try make()
        let name = folder.url.lastPathComponent
        XCTAssertTrue(name.hasSuffix(".receiving"))
        XCTAssertTrue(PartialNames.matches(name))
        XCTAssertTrue(PartialNames.isReceiving(name))
        XCTAssertFalse(PartialNames.isReceiving(PartialNames(installation: "0badc0de").make()))
    }
}

/// Trashes through `inner`, then takes all rights from `locks`: the folder turns unreadable right after the Trash.
private struct LockingTrasher: Trasher {
    let inner: FakeTrasher
    let locks: String

    func trash(_ url: URL) throws -> URL {
        let landed = try inner.trash(url)
        chmod(locks, 0)
        return landed
    }
}
