import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// A settings file that cannot be written is said once in the status bar of the front window.
@MainActor
final class SettingsNoticeTests: XCTestCase {
    private func lockedFolder(_ scratch: Scratch) throws -> URL {
        let folder = try scratch.folder("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        return folder
    }

    /// Called after the stores were flushed: a write that failed has put its report on the main queue by then, so one
    /// turn of the main queue after it brings every report that is coming.
    private func settle() {
        drainMainQueue()
    }

    func testFailedFavoritesAreSaidOnceInPlainGerman() throws {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let locked = try lockedFolder(scratch)
        services.favorites = JSONStore(file: locked.appendingPathComponent("favorites.json"), default: Favorites(folders: []))
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: try scratch.folder("a"))
        let bar = window.list.statusBar
        let folder = try scratch.folder("fav")

        services.favorites.value = Favorites(folders: [folder])
        waitUntil { bar.messageText != nil }
        let text = try XCTUnwrap(bar.messageText)
        XCTAssertEqual(text, Strings.favoritesNotSaved(cause: EACCES))
        XCTAssertTrue(text.contains("Rechte"), "the cause in our own words")
        XCTAssertFalse(text.contains("/"), "no path")
        XCTAssertFalse(text.contains("favorites.json"), "no file name")

        bar.clearMessage()
        services.favorites.value = Favorites(folders: [folder, try scratch.folder("fav2")])
        services.favorites.flush()
        settle()
        XCTAssertNil(bar.messageText, "once per file and start")
    }

    func testWorkingStoresSayNothing() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: try scratch.folder("a"))
        services.favorites.value = Favorites(folders: [try scratch.folder("fav")])
        services.sorts.value = FolderSorts()
        services.view.value = ViewSettings(showHidden: true)
        services.flushStores()
        settle()
        XCTAssertNil(window.list.statusBar.messageText)
        XCTAssertEqual(manager.pendingNotices, 0)
    }

    func testWithoutWindowTheNextOneShowsIt() throws {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        services.favorites = JSONStore(
            file: try lockedFolder(scratch).appendingPathComponent("favorites.json"), default: Favorites(folders: []))
        let manager = WindowManager(services: services, showsWindows: false)
        services.favorites.value = Favorites(folders: [try scratch.folder("fav")])
        waitUntil { manager.pendingNotices == 1 }
        let window = manager.newWindow(at: try scratch.folder("a"))
        waitUntil { window.list.statusBar.messageText == Strings.favoritesNotSaved(cause: EACCES) }
        XCTAssertEqual(manager.pendingNotices, 0)
        XCTAssertEqual(manager.lostMessages, [], "not given up as lost")
    }

    func testSeveralFilesAreSaidOneAfterTheOther() throws {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let locked = try lockedFolder(scratch)
        services.favorites = JSONStore(file: locked.appendingPathComponent("favorites.json"), default: Favorites(folders: []))
        services.view = JSONStore(file: locked.appendingPathComponent("view.json"), default: ViewSettings())
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: try scratch.folder("a"))
        let bar = window.list.statusBar
        bar.messageDuration = 0.05
        services.favorites.value = Favorites(folders: [try scratch.folder("fav")])
        services.view.value = ViewSettings(showHidden: true)
        var seen: [String] = []
        let deadline = Date().addingTimeInterval(30)
        while seen.count < 2 && Date() < deadline {
            if let text = bar.messageText, seen.last != text { seen.append(text) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertEqual(Set(seen), [Strings.favoritesNotSaved(cause: EACCES), Strings.viewNotSaved(cause: EACCES)])
        XCTAssertEqual(seen.count, 2)
    }

    /// An error without words of our own adds nothing: the message is exactly the one without a cause.
    func testAnErrorWithoutWordsOfOurOwnGivesTheMessageWithoutCause() throws {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        // A plain file where the folder should be: the write fails with "not a folder".
        let blocker = try scratch.file("blocker")
        services.favorites = JSONStore(file: blocker.appendingPathComponent("favorites.json"), default: Favorites(folders: []))
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: try scratch.folder("a"))
        services.favorites.value = Favorites(folders: [try scratch.folder("fav")])
        waitUntil { window.list.statusBar.messageText != nil }
        XCTAssertEqual(window.list.statusBar.messageText, Strings.favoritesNotSaved())
        XCTAssertFalse(try XCTUnwrap(window.list.statusBar.messageText).contains("Rechte"))
    }

    func testCausesComeFromTheTableOfFileFailures() {
        XCTAssertTrue(Strings.favoritesNotSaved(cause: EPERM).contains("Rechte"))
        XCTAssertTrue(Strings.favoritesNotSaved(cause: EROFS).contains("nur gelesen"))
        XCTAssertTrue(Strings.favoritesNotSaved(cause: EDQUOT).contains("nicht genug Platz"))
        XCTAssertEqual(Strings.favoritesNotSaved(cause: ENOTDIR), Strings.favoritesNotSaved())
    }
}
