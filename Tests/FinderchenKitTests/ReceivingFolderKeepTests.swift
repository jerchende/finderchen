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

    func testAFolderThatCannotBeRenamedStaysWithEverythingInIt() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        chmod(folder.target.path, 0o555)
        defer { chmod(folder.target.path, 0o755) }
        XCTAssertEqual(folder.keep(["shot.png"], as: keptName), .failed(names: ["shot.png"], removed: []))
        XCTAssertEqual(folder.remove(), [])
        XCTAssertEqual(names(folder.url), ["shot.png"])
    }

    func testTheWantedFilesGetAFreeVisibleFolderAndTheRestGoes() throws {
        let (_, folder) = try make()
        try write("shot.png", in: folder)
        try write("b.jpg", in: folder)
        try write("fremd.txt", in: folder)
        let result = folder.keep(["shot.png", "b.jpg"], as: keptName)
        let kept = folder.target.appendingPathComponent(keptName, isDirectory: true)
        XCTAssertEqual(result, .kept(folder: kept, names: ["b.jpg", "shot.png"], removed: ["fremd.txt"]))
        XCTAssertEqual(names(folder.target), [keptName])
        XCTAssertEqual(names(kept), ["b.jpg", "shot.png"])
        XCTAssertEqual(folder.remove(), [], "remove does nothing once kept")
        XCTAssertEqual(names(kept), ["b.jpg", "shot.png"])
        XCTAssertEqual(folder.keep(["shot.png"], as: keptName), .nothingLeft, "called twice")
        XCTAssertEqual(names(folder.target), [keptName])
    }

    func testTakenNamesAreSkippedAndNothingIsOverwritten() throws {
        let (_, folder) = try make()
        try FileManager.default.createDirectory(
            at: folder.target.appendingPathComponent(keptName), withIntermediateDirectories: false)
        try Data("alt".utf8).write(to: folder.target.appendingPathComponent("\(keptName) 2"))
        try write("shot.png", in: folder)
        let result = folder.keep(["shot.png", "link"], as: keptName)
        XCTAssertEqual(result, .kept(folder: folder.target.appendingPathComponent("\(keptName) 3", isDirectory: true), names: ["shot.png"], removed: []))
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
        let result = folder.keep(["shot.png", "link"], as: keptName)
        XCTAssertEqual(result, .kept(folder: target.appendingPathComponent("\(keptName) 2", isDirectory: true), names: ["shot.png"], removed: []))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent(keptName), encoding: .utf8), "schnell")
    }

    func testOurFolderReplacedBySomethingElseIsNeverRenamed() throws {
        let (temp, folder) = try make()
        try write("shot.png", in: folder)
        let away = temp.url.appendingPathComponent("weg")
        try FileManager.default.moveItem(at: folder.url, to: away)
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: false)
        try Data("fremd".utf8).write(to: folder.url.appendingPathComponent("shot.png"))
        XCTAssertEqual(folder.keep(["shot.png"], as: keptName), .failed(names: ["shot.png"], removed: []))
        XCTAssertEqual(folder.remove(), [], "nothing is removed after a failure")
        XCTAssertFalse(names(folder.target).contains(keptName))
        XCTAssertEqual(names(folder.url), ["shot.png"], "the other folder is untouched")
        XCTAssertEqual(names(away), ["shot.png"])
    }

    func testAnEmptyFolderOrOneWithNothingWantedKeepsNothing() throws {
        let (_, folder) = try make()
        XCTAssertEqual(folder.keep(["shot.png"], as: keptName), .nothingLeft)
        try write("fremd.txt", in: folder)
        try write("shot.png", in: folder)
        XCTAssertEqual(folder.keep(["shot.png"], letGo: { $0 == "shot.png" }, as: keptName), .nothingLeft)
        XCTAssertEqual(names(folder.url), ["fremd.txt", "shot.png"], "left to remove, which names it")
        XCTAssertEqual(folder.remove().sorted(), ["fremd.txt", "shot.png"])
        XCTAssertEqual(names(folder.target), [])
    }

    func testALinkInsideIsRemovedAsALinkAndNeverFollowed() throws {
        let (temp, folder) = try make()
        let outside = try temp.folder("draussen")
        try Data("bleibt".utf8).write(to: outside.appendingPathComponent("wichtig.txt"))
        try FileManager.default.createSymbolicLink(at: folder.url.appendingPathComponent("link"), withDestinationURL: outside)
        try write("shot.png", in: folder)
        let result = folder.keep(["shot.png"], as: keptName)
        XCTAssertEqual(result, .kept(folder: folder.target.appendingPathComponent(keptName, isDirectory: true), names: ["shot.png"], removed: ["link"]))
        XCTAssertEqual(names(folder.target.appendingPathComponent(keptName)), ["shot.png"])
        XCTAssertEqual(names(outside), ["wichtig.txt"])
    }

    func testAKeptLinkStaysALink() throws {
        let (temp, folder) = try make()
        let outside = try temp.folder("draussen")
        try FileManager.default.createSymbolicLink(at: folder.url.appendingPathComponent("link"), withDestinationURL: outside)
        let result = folder.keep(["shot.png", "link"], as: keptName)
        XCTAssertEqual(result, .kept(folder: folder.target.appendingPathComponent(keptName, isDirectory: true), names: ["link"], removed: []))
        var info = stat()
        XCTAssertEqual(lstat(folder.target.appendingPathComponent("\(keptName)/link").path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
    }
}
