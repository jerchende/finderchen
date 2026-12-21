import Foundation
import XCTest

@testable import FinderchenKit

final class NameScanTests: XCTestCase {
    private func make(_ temp: TempFolder, _ path: String) throws {
        let url = temp.url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    private func scan(
        _ root: URL, _ text: String, showHidden: Bool = false, below: [String] = [""], limit: Int = NameScan.hitLimit,
        reader: @escaping FolderModel.Reader = { try DirectoryReader.read($0) },
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> [ScanBatch] {
        let log = Log<ScanBatch>()
        NameScan(
            root: root, query: NameQuery(text), showHidden: showHidden, below: below, limit: limit, reader: reader, now: now,
            deliver: { log.append($0) }
        ).run()
        return log.items
    }

    private func keys(_ batches: [ScanBatch]) -> [String] { batches.flatMap { $0.hits.map(\.key) } }

    func testFindsNamesOnEveryLevel() throws {
        let temp = try TempFolder()
        try make(temp, "note-root.txt")
        try make(temp, "a/note-1.txt")
        try make(temp, "a/b/c/note-3.txt")
        try make(temp, "a/b/notes/inside.txt")
        try make(temp, "a/b/note.app/inside.txt")
        let batches = scan(temp.url, "note")
        XCTAssertEqual(
            keys(batches).sorted(),
            ["a/b/c/note-3.txt", "a/b/note.app", "a/b/notes", "a/note-1.txt", "note-root.txt"])
        let hit = try XCTUnwrap(batches.flatMap(\.hits).first { $0.name == "note-3.txt" })
        XCTAssertEqual(hit.location, "a/b/c")
        XCTAssertEqual(try XCTUnwrap(batches.flatMap(\.hits).first { $0.name == "note-root.txt" }).location, "")
        XCTAssertEqual(
            batches.flatMap(\.readFolders).sorted(), ["", "a", "a/b", "a/b/c", "a/b/notes"])
        XCTAssertEqual(batches.filter(\.isFinished).count, 1)
        XCTAssertTrue(try XCTUnwrap(batches.last).isFinished)
        XCTAssertEqual(batches.flatMap(\.unreadable), [])
    }

    func testBreadthFirst() throws {
        let temp = try TempFolder()
        for top in ["p", "q", "r"] {
            for mid in ["x", "y"] { try make(temp, "\(top)/\(mid)/z/file.txt") }
        }
        let depths = Log<Int>()
        let root = temp.url
        _ = scan(root, "file", reader: { url in
            let location = FileItem.key(of: url, below: root) ?? ""
            depths.append(location.isEmpty ? 0 : location.split(separator: "/").count)
            return try DirectoryReader.read(url)
        })
        XCTAssertEqual(depths.items.count, 1 + 3 + 6 + 6)
        XCTAssertEqual(depths.items, depths.items.sorted())
    }

    func testEachFileOnceNothingBehindLinksPackagesOrMounts() throws {
        let temp = try TempFolder()
        let outside = try TempFolder()
        try outside.file("hit-outside.txt")
        try make(temp, "hit-file.txt")
        try make(temp, "sub/hit-sub.txt")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: temp.url.appendingPathComponent("sub/hit-up"), withDestinationURL: temp.url)
        try fm.createSymbolicLink(at: temp.url.appendingPathComponent("hit-out"), withDestinationURL: outside.url)
        try make(temp, "hit.app/hit-inside.txt")
        try make(temp, "hit-mount/hit-behind.txt")
        let root = temp.url
        let batches = scan(root, "hit", reader: { url in
            try DirectoryReader.read(url).map { item in
                var item = item
                if item.name == "hit-mount" { item.isMountPoint = true }
                return item
            }
        })
        let found = keys(batches)
        XCTAssertEqual(
            found.sorted(),
            ["hit-file.txt", "hit-mount", "hit-out", "hit.app", "sub/hit-sub.txt", "sub/hit-up"])
        XCTAssertEqual(Set(found).count, found.count, "every key exactly once")
        for forbidden in ["hit-inside.txt", "hit-behind.txt", "hit-outside.txt"] {
            XCTAssertFalse(found.contains { $0.hasSuffix(forbidden) }, forbidden)
        }
        XCTAssertTrue(try XCTUnwrap(batches.last).isFinished)
    }

    func testHiddenOnlyWhenShown() throws {
        let temp = try TempFolder()
        try make(temp, "b.txt")
        try make(temp, ".a.txt")
        try make(temp, ".versteckt/inner.txt")
        XCTAssertEqual(keys(scan(temp.url, "txt")), ["b.txt"])
        XCTAssertEqual(keys(scan(temp.url, "txt", showHidden: true)).sorted(), [".a.txt", ".versteckt/inner.txt", "b.txt"])
    }

    func testUnreadableFoldersAreCounted() throws {
        try XCTSkipIf(geteuid() == 0, "mode 0 does not lock out root")
        let temp = try TempFolder()
        try make(temp, "ok/hit.txt")
        try make(temp, "0000/hit-no.txt")
        let locked = temp.url.appendingPathComponent("0000").path
        addTeardownBlock { chmod(locked, 0o700) }
        XCTAssertEqual(chmod(locked, 0), 0)
        let batches = scan(temp.url, "hit")
        XCTAssertEqual(batches.flatMap(\.unreadable), ["0000"])
        XCTAssertEqual(keys(batches), ["ok/hit.txt"])
        XCTAssertNil(batches.last?.failure)
    }

    func testCancelEndsDeliveries() throws {
        let temp = try TempFolder()
        try make(temp, "hit-root.txt")
        try make(temp, "sub/hit-sub.txt")
        let reached = expectation(description: "held in the second folder")
        let finished = expectation(description: "run returned")
        let hold = Hold(reached)
        let log = Log<ScanBatch>()
        let scan = NameScan(
            root: temp.url, query: NameQuery("hit"), showHidden: false,
            reader: { url in
                let items = try DirectoryReader.read(url)
                if url.lastPathComponent == "sub" { hold.wait() }
                return items
            },
            deliver: { log.append($0) })
        Thread.detachNewThread {
            scan.run()
            finished.fulfill()
        }
        wait(for: [reached], timeout: 30)
        XCTAssertEqual(log.items.count, 1, "the first hit was delivered")
        scan.cancel()
        hold.release()
        wait(for: [finished], timeout: 30)
        XCTAssertEqual(log.items.count, 1, "nothing is delivered after cancel")
    }

    func testBatchesAreSpaced() throws {
        let temp = try TempFolder()
        for index in 1...3 {
            try make(temp, "d\(index)/hit-\(index).txt")
            try make(temp, "d\(index)/e/other.txt")
        }
        // Reads in order: the start folder, three folders with a hit, three without; the clock moves per read.
        let times: [TimeInterval] = [0.15, 0.16, 0.2, 0.27, 0.3, 0.38, 0.39]
        let clock = Log<TimeInterval>()
        let reads = Log<Int>()
        let batches = scan(
            temp.url, "hit",
            reader: { url in
                reads.append(0)
                clock.append(times[reads.items.count - 1])
                return try DirectoryReader.read(url)
            },
            now: { clock.items.last ?? 0 })
        // 0.15: progress only, 0.1 after the start; 0.16: first hit at once; 0.2: too soon; 0.27: 0.11 after the last;
        // 0.3 and 0.38: no hit, 0.38 is 0.11 after the last; 0.39: nothing new until the final one.
        XCTAssertEqual(batches.map(\.hits.count), [0, 1, 2, 0, 0])
        XCTAssertEqual(batches.map(\.readFolders.count), [1, 1, 2, 2, 1])
        XCTAssertEqual(batches.map(\.isFinished), [false, false, false, false, true])
    }

    func testStopsAtTheLimit() throws {
        let temp = try TempFolder()
        for index in 0..<5 {
            for file in 0..<10 { try make(temp, "d\(index)/hit-\(file).txt") }
        }
        let batches = scan(temp.url, "hit", limit: 10)
        XCTAssertEqual(keys(batches).count, 10)
        XCTAssertEqual(batches.filter(\.isCapped).count, 1)
        let last = try XCTUnwrap(batches.last)
        XCTAssertTrue(last.isCapped && last.isFinished)
        XCTAssertEqual(batches.filter(\.isFinished).count, 1)
        let exact = scan(temp.url, "hit-0", limit: 5)
        XCTAssertEqual(keys(exact).count, 5)
        XCTAssertFalse(exact.contains { $0.isCapped }, "exactly the limit is not capped")
    }

    func testBelowLimitsTheScan() throws {
        let temp = try TempFolder()
        try make(temp, "hit-root.txt")
        try make(temp, "a/hit-a.txt")
        try make(temp, "a/b/hit-b.txt")
        try make(temp, "c/hit-c.txt")
        XCTAssertEqual(keys(scan(temp.url, "hit", below: ["a", "a/b"])).sorted(), ["a/b/hit-b.txt", "a/hit-a.txt"])
    }

    /// Every folder read names the subfolders the scan enters from it, with the number they were listed under.
    func testTheFoldersToEnterAreDeliveredWithTheirNumbers() throws {
        let temp = try TempFolder()
        for path in ["a/b/x.txt", "c/x.txt", "p.app/in/x.txt", ".h/x.txt"] { try make(temp, path) }
        func number(_ path: String) throws -> UInt64 {
            var info = stat()
            XCTAssertEqual(lstat(temp.url.appendingPathComponent(path).path, &info), 0)
            return info.st_ino
        }
        var folderIDs: [String: [String: UInt64]] = [:]
        for batch in scan(temp.url, "nothing") { folderIDs.merge(batch.folderIDs) { $1 } }
        XCTAssertEqual(folderIDs, ["": ["a": try number("a"), "c": try number("c")], "a": ["a/b": try number("a/b")]])
    }

    /// A folder replaced by a link between its listing and its read is not entered.
    func testAFolderReplacedByALinkAfterItsListingIsNotEntered() throws {
        let temp = try TempFolder()
        let outside = try TempFolder()
        try make(temp, "a/hit-a.txt")
        try make(temp, "hit-root.txt")
        try outside.file("hit-out.txt")
        let root = temp.url
        let a = root.appendingPathComponent("a")
        let batches = scan(root, "hit", reader: { url in
            let items = try DirectoryReader.read(url)
            if url == root {
                try FileManager.default.removeItem(at: a)
                try FileManager.default.createSymbolicLink(at: a, withDestinationURL: outside.url)
            }
            return items
        })
        XCTAssertEqual(keys(batches), ["hit-root.txt"])
        XCTAssertEqual(batches.flatMap(\.readFolders), [""])
    }

    /// A folder already read, replaced by a link before its subfolders are read: nothing read through the link is kept,
    /// and nothing below it is entered.
    func testAParentReplacedByALinkAfterItsReadIsNotFollowed() throws {
        let temp = try TempFolder()
        let outside = try TempFolder()
        try make(temp, "a/b/x.txt")
        try make(outside, "b/hit-out.txt")
        try make(outside, "b/c/hit-deep.txt")
        let root = temp.url
        let a = root.appendingPathComponent("a")
        // `a` is replaced when the read of `a/b` begins: after `a` was read and checked, after the cheap check of
        // `a/b`, so that read goes through the link and only the check after it can tell.
        let batches = scan(root, "hit", reader: { url in
            if url.lastPathComponent == "b" {
                try FileManager.default.removeItem(at: a)
                try FileManager.default.createSymbolicLink(at: a, withDestinationURL: outside.url)
            }
            return try DirectoryReader.read(url)
        })
        XCTAssertEqual(keys(batches), [])
        XCTAssertEqual(batches.flatMap(\.readFolders).sorted(), ["", "a"])
    }

    func testMissingRoot() throws {
        let temp = try TempFolder()
        let batches = scan(temp.url.appendingPathComponent("gone"), "x")
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first?.failure, .notFound)
        XCTAssertEqual(batches.first?.isFinished, true)
        XCTAssertTrue(batches.first?.hits.isEmpty ?? false)
    }
}
