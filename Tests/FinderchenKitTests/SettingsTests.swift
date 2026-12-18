import XCTest
@testable import FinderchenKit

final class JSONStoreTests: XCTestCase {
    func testMissingFileGivesDefaultAndCreatesNothing() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("sub/store.json")
        let store = JSONStore(file: file, default: ViewSettings(showHidden: false))
        XCTAssertEqual(store.value.showHidden, false)
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    }

    func testSetCreatesParentFoldersAndSurvivesReload() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("a/b/store.json")
        let store = JSONStore(file: file, default: ViewSettings(showHidden: false))
        store.value = ViewSettings(showHidden: true)
        XCTAssertTrue(store.value.showHidden)
        store.flush()
        let again = JSONStore(file: file, default: ViewSettings(showHidden: false))
        XCTAssertTrue(again.value.showHidden)
    }

    func testLastValueReachesDiskAfterQuickSets() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("store.json")
        let store = JSONStore(file: file, default: 0)
        for number in 1...200 { store.value = number }
        store.flush()
        XCTAssertEqual(JSONStore(file: file, default: 0).value, 200)
    }

    func testDamagedFileFallsBackAndIsKept() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("store.json")
        try Data("{ not json".utf8).write(to: file)
        let store = JSONStore(file: file, default: ViewSettings(showHidden: true))
        XCTAssertTrue(store.value.showHidden)
        let kept = temp.url.appendingPathComponent("store.json.defekt")
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "{ not json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testDamagedFileNeverReplacesAnOlderDefekt() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("store.json")
        let kept = temp.url.appendingPathComponent("store.json.defekt")
        try Data("old".utf8).write(to: kept)
        try Data("new".utf8).write(to: file)
        _ = JSONStore(file: file, default: 0)
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "old")
        let second = temp.url.appendingPathComponent("store.json.defekt.2")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        // And again: each damaged file keeps its own copy.
        try Data("newer".utf8).write(to: file)
        _ = JSONStore(file: file, default: 0)
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: temp.url.appendingPathComponent("store.json.defekt.3"), encoding: .utf8), "newer")
    }

    func testWriteErrorKeepsValueInMemory() throws {
        let temp = try TempFolder()
        // A plain file where the parent folder should be makes every write fail.
        let blocker = temp.url.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let store = JSONStore(file: blocker.appendingPathComponent("store.json"), default: 1)
        store.value = 2
        store.flush()
        XCTAssertEqual(store.value, 2)
    }

    func testUnreadableFileIsNeitherRenamedNorOverwritten() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("store.json")
        try Data("5".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        let store = JSONStore(file: file, default: 1)
        XCTAssertFalse(store.isWritable)
        XCTAssertEqual(store.value, 1)
        store.value = 2
        store.flush()
        XCTAssertEqual(store.value, 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "5")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".defekt"))
    }

    func testFailedRenameDoesNotOverwriteDamagedFile() throws {
        let temp = try TempFolder()
        let folder = try temp.folder("locked")
        let file = folder.appendingPathComponent("store.json")
        try Data("{ broken".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let store = JSONStore(file: file, default: 1)
        XCTAssertFalse(store.isWritable)
        store.value = 2
        store.flush()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{ broken")
    }

    func testSavedWindowRoundTrips() throws {
        let window = SavedWindow(folder: URL(fileURLWithPath: "/tmp/demo", isDirectory: true), frame: "1 2 3 4")
        let data = try JSONEncoder().encode([window])
        let back = try JSONDecoder().decode([SavedWindow].self, from: data)
        XCTAssertEqual(back, [window])
    }

    func testSavedWindowKeepsSidebarWidthAndReadsOldFiles() throws {
        let window = SavedWindow(folder: URL(fileURLWithPath: "/tmp/demo", isDirectory: true), frame: "1 2 3 4", sidebarWidth: 240)
        let back = try JSONDecoder().decode([SavedWindow].self, from: try JSONEncoder().encode([window]))
        XCTAssertEqual(back.first?.sidebarWidth, 240)
        let old = Data(#"[{"folder":"file:///tmp/demo/","frame":"1 2 3 4"}]"#.utf8)
        XCTAssertNil(try JSONDecoder().decode([SavedWindow].self, from: old).first?.sidebarWidth)
    }

    func testTheFolderForNewWindowsIsKeptAndOldFilesHaveNone() throws {
        let folder = URL(fileURLWithPath: "/tmp/demo", isDirectory: true)
        let settings = ViewSettings(showHidden: true, newWindowFolder: folder)
        let back = try JSONDecoder().decode(ViewSettings.self, from: try JSONEncoder().encode(settings))
        XCTAssertEqual(back.newWindowFolder, folder)
        let old = try JSONDecoder().decode(ViewSettings.self, from: Data(#"{"showHidden":true,"accessHintDismissed":true}"#.utf8))
        XCTAssertNil(old.newWindowFolder, "none set: the default, Downloads")
        XCTAssertTrue(old.showHidden && old.accessHintDismissed)
    }
}

final class FolderSortsTests: XCTestCase {
    private let downloads = URL(fileURLWithPath: "/users/demo/Downloads", isDirectory: true)

    private func sorts() -> FolderSorts { FolderSorts(downloads: downloads) }

    func testSortDefaults() throws {
        let value = sorts()
        XCTAssertEqual(value.order(for: downloads), .newestFirst)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/users/demo/Other")), .byName)
    }

    func testSetOrderSurvivesReload() throws {
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("sorts.json")
        let store = JSONStore(file: file, default: sorts())
        let size = SortOrder(key: .size, ascending: false)
        store.value.set(size, for: URL(fileURLWithPath: "/x/y"))
        store.flush()
        let again = JSONStore(file: file, default: sorts())
        XCTAssertEqual(again.value.order(for: URL(fileURLWithPath: "/x/y")), size)
    }

    func testPathSpellingsAreTheSameFolder() {
        var value = sorts()
        let size = SortOrder(key: .size, ascending: true)
        value.set(size, for: URL(fileURLWithPath: "/a/b/", isDirectory: true))
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/b")), size)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/./b")), size)
    }

    func testSettingTheDefaultRemovesTheEntry() throws {
        var value = sorts()
        let folder = URL(fileURLWithPath: "/a/b")
        value.set(.newestFirst, for: folder)
        value.set(.byName, for: folder)
        value.set(.byName, for: downloads)
        XCTAssertEqual(value.order(for: downloads), .byName)
        value.set(.newestFirst, for: downloads)
        let text = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        XCTAssertFalse(text.contains("/a/b"))
        XCTAssertFalse(text.contains("Downloads"))
        XCTAssertEqual(value.order(for: downloads), .newestFirst)
    }

    func testOneBadEntryKeepsTheOthers() throws {
        let json = """
        {"orders": {"/a": {"key": "size", "ascending": true},
                    "/b": {"key": "bogus", "ascending": true},
                    "/c": 7}}
        """
        let value = try JSONDecoder().decode(FolderSorts.self, from: Data(json.utf8))
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a")), SortOrder(key: .size, ascending: true))
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/b")), .byName)
    }

    func testMoveTakesSubfoldersButNotSiblings() {
        var value = sorts()
        let size = SortOrder(key: .size, ascending: true)
        let kind = SortOrder(key: .kind, ascending: true)
        value.set(size, for: URL(fileURLWithPath: "/a/b"))
        value.set(size, for: URL(fileURLWithPath: "/a/b/c/d"))
        value.set(kind, for: URL(fileURLWithPath: "/a/bc"))
        value.move(from: URL(fileURLWithPath: "/a/b"), to: URL(fileURLWithPath: "/z/q"))
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/z/q")), size)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/z/q/c/d")), size)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/b")), .byName)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/b/c/d")), .byName)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/bc")), kind)
    }

    func testOldEntriesAtTheTargetNoLongerApply() {
        var value = sorts()
        let size = SortOrder(key: .size, ascending: true)
        let kind = SortOrder(key: .kind, ascending: true)
        value.set(size, for: URL(fileURLWithPath: "/a/old"))
        value.set(size, for: URL(fileURLWithPath: "/a/old/sub"))
        value.set(kind, for: URL(fileURLWithPath: "/a/oldies"))
        value.move(from: URL(fileURLWithPath: "/a/new"), to: URL(fileURLWithPath: "/a/old"))
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/old")), .byName)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/old/sub")), .byName)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/oldies")), kind)

        value.set(kind, for: URL(fileURLWithPath: "/a/old"))
        value.set(size, for: URL(fileURLWithPath: "/a/old/sub"))
        value.set(size, for: URL(fileURLWithPath: "/a/new"))
        value.move(from: URL(fileURLWithPath: "/a/new"), to: URL(fileURLWithPath: "/a/old"))
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/old")), size)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/old/sub")), .byName)
        XCTAssertEqual(value.order(for: URL(fileURLWithPath: "/a/new")), .byName)
    }

    func testAFilePairDisturbsNothing() {
        var value = sorts()
        let size = SortOrder(key: .size, ascending: true)
        value.set(size, for: URL(fileURLWithPath: "/a/g"))
        value.set(size, for: URL(fileURLWithPath: "/a/f.txt.d"))
        value.set(size, for: URL(fileURLWithPath: "/a/g.txt.d"))
        let before = value
        value.move(from: URL(fileURLWithPath: "/a/f.txt"), to: URL(fileURLWithPath: "/a/g.txt"))
        XCTAssertEqual(value, before)
    }
}

final class FavoritesTests: XCTestCase {
    private func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    func testInitialOrder() {
        let names = Favorites.initial.folders.map(\.lastPathComponent)
        XCTAssertEqual(names, ["Downloads", "Documents", "Applications"])
    }

    func testInsertingTwiceMovesInsteadOfDoubling() {
        var value = Favorites(folders: [url("/a"), url("/b"), url("/c")])
        value.insert(url("/c/"), at: 0)
        XCTAssertEqual(value.folders.map(\.path), ["/c", "/a", "/b"])
        value.insert(url("/a"), at: 99)
        XCTAssertEqual(value.folders.map(\.path), ["/c", "/b", "/a"])
        value.insert(url("/n"), at: -5)
        XCTAssertEqual(value.folders.map(\.path), ["/n", "/c", "/b", "/a"])
    }

    func testMoveUsesIndexAfterMove() {
        var value = Favorites(folders: [url("/a"), url("/b"), url("/c")])
        value.move(from: 0, to: 2)
        XCTAssertEqual(value.folders.map(\.path), ["/b", "/c", "/a"])
        value.move(from: 2, to: 0)
        XCTAssertEqual(value.folders.map(\.path), ["/a", "/b", "/c"])
        value.move(from: 5, to: 0)
        value.move(from: 0, to: 9)
        XCTAssertEqual(value.folders.map(\.path), ["/a", "/b", "/c"])
    }

    func testOneBadEntryKeepsTheOthers() throws {
        let json = #"{"folders": ["file:///a/", 5, "file:///b/"]}"#
        let value = try JSONDecoder().decode(Favorites.self, from: Data(json.utf8))
        XCTAssertEqual(value.folders.map(\.path), ["/a", "/b"])
    }

    func testMovingAFolderTakesItsFavoritesAlong() {
        var value = Favorites(folders: [url("/a/b"), url("/c"), url("/a/b/deep"), url("/a/bc")])
        value.move(from: url("/a/b"), to: url("/z/q"))
        XCTAssertEqual(value.folders.map(\.path), ["/z/q", "/c", "/z/q/deep", "/a/bc"])
    }

    func testAFavoriteMovedOntoAFavoriteStaysOnce() {
        var value = Favorites(folders: [url("/x"), url("/a/b"), url("/y"), url("/z/q"), url("/a/b/s"), url("/z/q/s")])
        value.move(from: url("/a/b"), to: url("/z/q"))
        XCTAssertEqual(value.folders.map(\.path), ["/x", "/z/q", "/y", "/z/q/s"])
    }

    func testAnOutdatedFavoriteAtTheTargetStays() {
        var value = Favorites(folders: [url("/z/q"), url("/c"), url("/z/q/s"), url("/z/qq")])
        value.move(from: url("/a/x"), to: url("/z/q"))
        XCTAssertEqual(value.folders.map(\.path), ["/z/q", "/c", "/z/q/s", "/z/qq"], "it now names the moved folder")
        value.move(from: url("/c"), to: url("/c/"))
        XCTAssertEqual(value.folders.map(\.path), ["/z/q", "/c", "/z/q/s", "/z/qq"])
    }

    func testOnlyAFavoriteALandingFavoriteHitsGoes() {
        var value = Favorites(folders: [url("/a/b"), url("/z/q"), url("/z/q/t")])
        value.move(from: url("/a/b"), to: url("/z/q"))
        XCTAssertEqual(value.folders.map(\.path), ["/z/q", "/z/q/t"])
    }

    func testRemoveIgnoresOutOfRange() {
        var value = Favorites(folders: [url("/a"), url("/b")])
        value.remove(at: 7)
        value.remove(at: -1)
        value.remove(at: 0)
        XCTAssertEqual(value.folders.map(\.path), ["/b"])
    }
}

final class NavigationHistoryTests: XCTestCase {
    private func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    private func entry(_ path: String, _ selection: Set<String> = [], _ scroll: Double = 0) -> NavigationHistory.Entry {
        NavigationHistory.Entry(folder: url(path), selection: selection, scrollY: scroll)
    }

    func testHistory() {
        var history = NavigationHistory(start: url("/a"))
        XCTAssertFalse(history.canGoBack)
        XCTAssertFalse(history.canGoForward)
        history.visit(url("/b"), leaving: entry("/a", ["x"], 10))
        history.visit(url("/c"), leaving: entry("/b", ["y"], 20))
        XCTAssertEqual(history.current, url("/c"))

        let b = history.back(leaving: entry("/c", ["z"], 30))
        XCTAssertEqual(b, entry("/b", ["y"], 20))
        XCTAssertEqual(history.current, url("/b"))
        XCTAssertTrue(history.canGoForward)

        let a = history.back(leaving: entry("/b", ["y2"], 21))
        XCTAssertEqual(a, entry("/a", ["x"], 10))
        XCTAssertFalse(history.canGoBack)
        XCTAssertNil(history.back(leaving: entry("/a")))

        let again = history.forward(leaving: entry("/a", ["x2"], 11))
        XCTAssertEqual(again, entry("/b", ["y2"], 21))
        history.visit(url("/d"), leaving: entry("/b"))
        XCTAssertFalse(history.canGoForward)
        XCTAssertNil(history.forward(leaving: entry("/d")))
    }

    func testDiscardingAndReplacing() {
        var history = NavigationHistory(start: url("/a"))
        history.visit(url("/b"), leaving: entry("/a"))
        history.visit(url("/c"), leaving: entry("/b"))
        history.visit(url("/d"), leaving: entry("/c"))
        XCTAssertEqual(history.backFolders, [url("/c"), url("/b"), url("/a")])
        XCTAssertEqual(history.back(leaving: entry("/d"), keeping: [false])?.folder, url("/b"))
        XCTAssertEqual(history.current, url("/b"))
        XCTAssertEqual(history.forwardFolders, [url("/d")])
        history.replaceCurrent(with: url("/x"))
        XCTAssertEqual(history.current, url("/x"))
        XCTAssertEqual(history.backFolders, [url("/a")])
        XCTAssertEqual(history.forward(leaving: entry("/x"), keeping: [false, false, false, false, false]), nil)
    }

    func testKeptEntriesStayReachable() {
        var history = NavigationHistory(start: url("/a"))
        history.visit(url("/b"), leaving: entry("/a"))
        history.visit(url("/c"), leaving: entry("/b"))
        history.visit(url("/d"), leaving: entry("/c"))
        // "c" could not be checked, "b" exists: back goes to b, c stays between b and d.
        XCTAssertEqual(history.back(leaving: entry("/d"), keeping: [true])?.folder, url("/b"))
        XCTAssertEqual(history.forwardFolders, [url("/c"), url("/d")])
        XCTAssertEqual(history.backFolders, [url("/a")])
        // Too many entries to pass: nothing changes.
        XCTAssertNil(history.back(leaving: entry("/b"), keeping: [false, false, false]))
        XCTAssertEqual(history.backFolders, [url("/a")])
    }

    func testForwardKeepsPassedEntriesReachable() {
        var history = NavigationHistory(start: url("/a"))
        history.visit(url("/b"), leaving: entry("/a"))
        history.visit(url("/c"), leaving: entry("/b"))
        history.visit(url("/d"), leaving: entry("/c"))
        for _ in 0..<3 { _ = history.back(leaving: entry(history.current.path)) }
        XCTAssertEqual(history.current, url("/a"))
        XCTAssertEqual(history.forwardFolders, [url("/b"), url("/c"), url("/d")])
        // "b" is gone, "c" could not be checked, "d" exists.
        XCTAssertEqual(history.forward(leaving: entry("/a"), keeping: [false, true])?.folder, url("/d"))
        XCTAssertEqual(history.current, url("/d"))
        XCTAssertEqual(history.backFolders, [url("/c"), url("/a")], "c stays, in order; b is dropped")
        XCTAssertTrue(history.forwardFolders.isEmpty)
        XCTAssertNil(history.forward(leaving: entry("/d"), keeping: [true]))
    }

    func testVisitingCurrentFolderAddsNothing() {
        var history = NavigationHistory(start: url("/a"))
        history.visit(url("/a/"), leaving: entry("/a"))
        XCTAssertFalse(history.canGoBack)
    }

    func testLimitDropsOldest() {
        var history = NavigationHistory(start: url("/f0"))
        for number in 1...150 {
            history.visit(url("/f\(number)"), leaving: entry("/f\(number - 1)"))
        }
        var steps = 0
        var last: NavigationHistory.Entry?
        while let previous = history.back(leaving: entry("/x")) {
            steps += 1
            last = previous
        }
        XCTAssertEqual(steps, 100)
        XCTAssertEqual(last?.folder, url("/f50"))
    }
}

final class PathInputTests: XCTestCase {
    private func resolve(_ text: String, _ temp: TempFolder, home: URL? = nil) -> PathInput.Target {
        PathInput.resolve(text, relativeTo: temp.url, home: home ?? temp.url.appendingPathComponent("home"))
    }

    func testPathInput() throws {
        let temp = try TempFolder()
        let home = try temp.folder("home")
        let docs = try temp.folder("home/docs")
        try Data().write(to: docs.appendingPathComponent("note.txt"))
        let sub = try temp.folder("work/sub")
        let spaced = try temp.folder("my folder")
        func folder(_ url: URL) -> PathInput.Target { .folder(url.standardizedFileURL) }

        XCTAssertEqual(resolve("~", temp), folder(home))
        XCTAssertEqual(resolve("~/docs", temp), folder(docs))
        XCTAssertEqual(resolve(docs.path, temp), folder(docs))
        XCTAssertEqual(resolve("work/sub", temp), folder(sub))
        XCTAssertEqual(resolve("work/sub/..", temp), folder(sub.deletingLastPathComponent()))
        XCTAssertEqual(resolve("  \(docs.path)\n", temp), folder(docs))
        XCTAssertEqual(resolve("\"my folder\"", temp), folder(spaced))
        XCTAssertEqual(resolve("'my folder'", temp), folder(spaced))
        XCTAssertEqual(resolve("my\\ folder", temp), folder(spaced))
        XCTAssertEqual(resolve("file://\(docs.path)", temp), folder(docs))
        XCTAssertEqual(
            resolve("file://" + spaced.path.replacingOccurrences(of: " ", with: "%20"), temp),
            folder(spaced))
        XCTAssertEqual(
            resolve("~/docs/note.txt", temp),
            .file(docs.appendingPathComponent("note.txt").standardizedFileURL))
    }

    func testNonsense() throws {
        let temp = try TempFolder()
        XCTAssertEqual(resolve("", temp), .notFound)
        XCTAssertEqual(resolve("   \n", temp), .notFound)
        XCTAssertEqual(resolve("no/such/place", temp), .notFound)
        XCTAssertEqual(resolve("~someone", temp), .notFound)
        XCTAssertEqual(resolve("\"\"", temp), .notFound)
    }

    func testLiteralTextWinsOverEscapes() throws {
        let temp = try TempFolder()
        let literal = try temp.folder("a\\ b")
        try temp.folder("a b")
        XCTAssertEqual(resolve("a\\ b", temp), .folder(literal.standardizedFileURL))
    }

    func testPackageCountsAsFolderAndSymlinkIsNotResolved() throws {
        let temp = try TempFolder()
        let package = try temp.folder("Thing.app")
        XCTAssertEqual(resolve("Thing.app", temp), .folder(package.standardizedFileURL))
        let target = try temp.folder("target")
        let link = temp.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertEqual(resolve("link", temp), .folder(URL(fileURLWithPath: link.path, isDirectory: true).standardizedFileURL))
    }
}
