import Foundation
import XCTest
@testable import FinderchenKit

final class DirectoryReaderTests: XCTestCase {
    func testReadsNamesSizesDatesAndKinds() throws {
        let temp = try TempFolder()
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try temp.file("data.txt", size: 1234, modified: date)
        try temp.folder("Sub")
        try temp.folder("X.app")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: temp.url.appendingPathComponent("linkToFolder"),
                                  withDestinationURL: temp.url.appendingPathComponent("Sub"))
        try fm.createSymbolicLink(at: temp.url.appendingPathComponent("linkToApp"),
                                  withDestinationURL: temp.url.appendingPathComponent("X.app"))
        try fm.createSymbolicLink(at: temp.url.appendingPathComponent("broken"),
                                  withDestinationURL: temp.url.appendingPathComponent("does-not-exist"))
        try temp.file(".hidden")
        try temp.file("flagged")
        var values = URLResourceValues()
        values.isHidden = true
        var flaggedURL = temp.url.appendingPathComponent("flagged")
        try flaggedURL.setResourceValues(values)

        let items = try DirectoryReader.read(temp.url)
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        XCTAssertEqual(items.count, 8)

        let file = try XCTUnwrap(byName["data.txt"])
        XCTAssertEqual(file.kind, .file)
        XCTAssertEqual(file.size, 1234)
        XCTAssertEqual(file.modified.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(file.displayName, "data.txt")
        XCTAssertFalse(file.isSymlink)
        XCTAssertFalse(file.isHidden)
        XCTAssertNotEqual(file.fileID, 0)

        XCTAssertEqual(byName["Sub"]?.kind, .folder)
        XCTAssertNil(byName["Sub"]?.size)
        XCTAssertEqual(byName["X.app"]?.kind, .package)
        XCTAssertNil(byName["X.app"]?.size)

        XCTAssertEqual(byName["linkToFolder"]?.kind, .folder)
        XCTAssertEqual(byName["linkToFolder"]?.isSymlink, true)
        XCTAssertEqual(byName["linkToApp"]?.kind, .package)
        XCTAssertEqual(byName["linkToApp"]?.isSymlink, true)
        XCTAssertEqual(byName["broken"]?.kind, .file)
        XCTAssertEqual(byName["broken"]?.isSymlink, true)

        XCTAssertEqual(byName[".hidden"]?.isHidden, true)
        XCTAssertEqual(byName["flagged"]?.isHidden, true)
    }

    func testReadsMoreThanOneBuffer() throws {
        let temp = try TempFolder()
        for index in 0..<5000 {
            try temp.file("file-with-a-fairly-long-name-\(index).txt")
        }
        let items = try DirectoryReader.read(temp.url)
        XCTAssertEqual(items.count, 5000)
        XCTAssertEqual(Set(items.map(\.name)).count, 5000)
    }

    func testReadingFiveThousandFilesIsFast() throws {
        let temp = try TempFolder()
        for index in 0..<5000 {
            try temp.file("file-\(index).txt")
        }
        let start = Date()
        let items = try DirectoryReader.read(temp.url)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(items.count, 5000)
        XCTAssertLessThan(elapsed, 0.25)
    }

    func testErrors() throws {
        let temp = try TempFolder()
        XCTAssertThrowsError(try DirectoryReader.read(temp.url.appendingPathComponent("missing"))) {
            XCTAssertEqual($0 as? ReadError, .notFound)
        }

        try temp.file("plain.txt")
        XCTAssertThrowsError(try DirectoryReader.read(temp.url.appendingPathComponent("plain.txt"))) {
            XCTAssertEqual($0 as? ReadError, .notAFolder)
        }

        let locked = try temp.folder("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        XCTAssertThrowsError(try DirectoryReader.read(locked)) {
            XCTAssertEqual($0 as? ReadError, .noPermission)
        }
    }

    func testFallbackMatchesBulkResult() throws {
        let temp = try TempFolder()
        try temp.file("a.txt", size: 10, modified: Date(timeIntervalSince1970: 1_500_000_000))
        try temp.file(".dot")
        try temp.folder("Sub")
        try temp.folder("Y.app")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: temp.url.appendingPathComponent("l"),
                                  withDestinationURL: temp.url.appendingPathComponent("Sub"))
        try fm.createSymbolicLink(at: temp.url.appendingPathComponent("b"),
                                  withDestinationURL: temp.url.appendingPathComponent("nope"))

        let bulk = try DirectoryReader.read(temp.url).sorted { $0.name < $1.name }
        let fallback = try DirectoryReader.readWithReaddir(temp.url).sorted { $0.name < $1.name }
        XCTAssertEqual(bulk.count, 6)
        XCTAssertEqual(bulk, fallback)
    }

    func testDisplayNames() throws {
        let applications = URL(fileURLWithPath: "/Applications")
        XCTAssertEqual(FolderNames.displayName(of: applications),
                       FileManager.default.displayName(atPath: "/Applications"))
        let temp = try TempFolder()
        let own = try temp.folder("Eigener Ordner")
        XCTAssertEqual(FolderNames.displayName(of: own), "Eigener Ordner")
    }
}
