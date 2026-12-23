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

    func testAliasesAndProgramsAreKnown() throws {
        let temp = try TempFolder()
        for name in ["tool", "a.txt", "README", "plain"] { try temp.file(name) }
        for name in ["tool", "a.txt", "README"] { XCTAssertEqual(chmod(temp.url.appendingPathComponent(name).path, 0o755), 0) }
        XCTAssertEqual(symlink("tool", temp.url.appendingPathComponent("link.pdf").path), 0)
        let data = try temp.url.appendingPathComponent("a.txt").bookmarkData(
            options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(data, to: temp.url.appendingPathComponent("alias.pdf"))

        let items = Dictionary(uniqueKeysWithValues: try DirectoryReader.read(temp.url).map { ($0.name, $0) })

        XCTAssertEqual(items.values.filter(\.isAlias).map(\.name), ["alias.pdf"])
        XCTAssertEqual(Set(items.values.filter(\.isExecutable).map(\.name)), ["tool", "a.txt", "README"])
        XCTAssertEqual(Set(items.values.filter { FileKinds.name(for: $0) == "Alias" }.map(\.name)), ["alias.pdf", "link.pdf"])
        XCTAssertEqual(items.values.filter(FileKinds.isProgram).map(\.name), ["tool"])
        XCTAssertEqual(items["tool"].map(FileKinds.name), "Programm")
    }

    func testNamesOfRowsCannotHideTheirExtension() {
        XCTAssertEqual(FileNames.displayed("Rechnung.pdf\n.app"), "Rechnung.pdf\u{FFFD}.app")
        XCTAssertEqual(FileNames.displayed("a\u{202E}fdp.app"), "a\u{FFFD}fdp.app")
        for name in ["\u{05D7}\u{05E9}\u{200F}.7z", "Übersicht 1:2.txt", "👨‍👩‍👧.png"] {
            XCTAssertEqual(FileNames.displayed(name), FileNames.shown(name))
        }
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
        // A sanity bound for a slow machine, five times what a fast one needs; not a benchmark.
        XCTAssertLessThan(elapsed, 1.25)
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

        // Mode 0 does not lock out root.
        guard geteuid() != 0 else { return }
        let locked = try temp.folder("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        XCTAssertThrowsError(try DirectoryReader.read(locked)) {
            XCTAssertEqual($0 as? ReadError, .noPermission)
        }
    }

    /// The search's check: a folder on the start folder's device passes, on another device (a mount point) it does
    /// not; a link fails as the last part and, checked from the first part, also on the way.
    func testIsSearchableChecksKindDeviceAndEveryPart() throws {
        let temp = try TempFolder()
        let outside = try TempFolder()
        try temp.folder("a/b")
        try outside.folder("b")
        try FileManager.default.createSymbolicLink(
            at: temp.url.appendingPathComponent("link"), withDestinationURL: outside.url)
        try temp.file("plain")
        let device = try XCTUnwrap(DirectoryReader.device(of: temp.url))
        XCTAssertTrue(DirectoryReader.isSearchable("a/b", below: temp.url, device: device, checkingFrom: 0))
        XCTAssertFalse(DirectoryReader.isSearchable("a/b", below: temp.url, device: device &+ 1, checkingFrom: 0))
        XCTAssertFalse(DirectoryReader.isSearchable("a/b", below: temp.url, device: device &+ 1, checkingFrom: 1))
        XCTAssertFalse(DirectoryReader.isSearchable("link", below: temp.url, device: device, checkingFrom: 0))
        XCTAssertFalse(DirectoryReader.isSearchable("plain", below: temp.url, device: device, checkingFrom: 0))
        XCTAssertFalse(DirectoryReader.isSearchable("missing", below: temp.url, device: device, checkingFrom: 0))
        XCTAssertFalse(DirectoryReader.isSearchable("link/b", below: temp.url, device: device, checkingFrom: 0))
        XCTAssertTrue(
            DirectoryReader.isSearchable("link/b", below: temp.url, device: device, checkingFrom: 1),
            "only the last part: the link on the way is followed, which is why the scan checks every part after a read")
        XCTAssertTrue(DirectoryReader.isSearchable("", below: temp.url, device: device, checkingFrom: 0))
    }

    func testMountPointsAreMarked() throws {
        let volumes = URL(fileURLWithPath: "/System/Volumes", isDirectory: true)
        for items in [try DirectoryReader.read(volumes), try DirectoryReader.readWithReaddir(volumes)] {
            let data = try XCTUnwrap(items.first { $0.name == "Data" })
            XCTAssertTrue(data.isMountPoint)
        }
        let temp = try TempFolder()
        try temp.folder("Sub")
        try temp.file("f")
        for items in [try DirectoryReader.read(temp.url), try DirectoryReader.readWithReaddir(temp.url)] {
            XCTAssertEqual(items.count, 2)
            XCTAssertFalse(items.contains { $0.isMountPoint })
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

    func testFoldersWithUnknownExtensionsStayFolders() throws {
        let temp = try TempFolder()
        for name in ["Ordner.v2", "a.txt", "v1.2", "Backup.2024", "com.example"] {
            try temp.folder(name)
        }
        try temp.folder("Real.app")
        for items in [try DirectoryReader.read(temp.url), try DirectoryReader.readWithReaddir(temp.url)] {
            let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
            for name in ["Ordner.v2", "a.txt", "v1.2", "Backup.2024", "com.example"] {
                XCTAssertEqual(byName[name]?.kind, .folder, name)
            }
            XCTAssertEqual(byName["Real.app"]?.kind, .package)
        }
    }

    func testConcurrentReads() throws {
        let temp = try TempFolder()
        var expected: [Set<String>] = []
        var folders: [URL] = []
        for folderIndex in 0..<8 {
            let folder = try temp.folder("f\(folderIndex)")
            let inner = TempFolderView(folder)
            var names = Set<String>()
            for index in 0..<300 {
                let name = "n\(folderIndex)-\(index).txt"
                try inner.touch(name)
                names.insert(name)
            }
            folders.append(folder)
            expected.append(names)
        }
        let lock = NSLock()
        var failures = 0
        DispatchQueue.concurrentPerform(iterations: 64) { iteration in
            let slot = iteration % folders.count
            let names = (try? DirectoryReader.read(folders[slot]))?.map(\.name)
            if names.map(Set.init) != expected[slot] || names?.count != 300 {
                lock.lock(); failures += 1; lock.unlock()
            }
        }
        XCTAssertEqual(failures, 0)
    }

    func testReadAppliesLocalizedNames() throws {
        let root = try DirectoryReader.read(URL(fileURLWithPath: "/"))
        let applications = try XCTUnwrap(root.first { $0.name == "Applications" })
        XCTAssertEqual(applications.displayName, FileManager.default.displayName(atPath: "/Applications"))

        let temp = try TempFolder()
        try temp.folder("Plain")
        let items = try DirectoryReader.read(temp.url)
        XCTAssertEqual(items.first?.displayName, "Plain")
    }
}

private struct TempFolderView {
    let url: URL
    init(_ url: URL) { self.url = url }
    func touch(_ name: String) throws {
        try Data().write(to: url.appendingPathComponent(name))
    }
}
