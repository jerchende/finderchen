import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// "Öffnen mit" in the context menu and what a choice does. Invented applications only; no menu and no window is shown.
@MainActor
final class OpenWithTests: XCTestCase {
    private nonisolated static func app(_ name: String) -> AppInfo {
        AppInfo(url: URL(fileURLWithPath: "/invented/\(name).app", isDirectory: true), bundleID: nil, name: name, version: nil)
    }

    private let viewer = OpenWithTests.app("Viewer")
    private let editor = OpenWithTests.app("Editor")
    private let writer = OpenWithTests.app("Writer")

    private func choices(standard: AppInfo?, others: [AppInfo]) -> AppChoices {
        AppChoices(
            standard: standard.map { .init(app: $0, title: $0.name) }, others: others.map { .init(app: $0, title: $0.name) })
    }

    private func package(_ name: String) -> FileItem {
        FileItem(
            name: name, displayName: name, kind: .package, isSymlink: false, isHidden: false,
            size: nil, modified: Date(timeIntervalSince1970: 1_700_000_000), fileID: 7)
    }

    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
    }

    private final class Pending {
        var types: [[UTType]] = []
        var apps: [@MainActor (AppChoices) -> Void] = []
        var icons: [(urls: [URL], deliver: @MainActor ([NSImage]) -> Void)] = []
        var chosen: [OpenWithMenu.Choice] = []
    }

    /// Actions whose lookups wait until the test answers them.
    private func actions(_ pending: Pending) -> ContextMenu.Actions {
        var actions = ContextMenu.Actions()
        actions.openWith = { _, _, choice in pending.chosen.append(choice) }
        actions.loadApps = { types, deliver in
            pending.types.append(types)
            pending.apps.append(deliver)
        }
        actions.loadIcons = { urls, deliver in pending.icons.append((urls, deliver)) }
        return actions
    }

    private func submenu(_ title: String, of menu: NSMenu, file: StaticString = #filePath, line: UInt = #line) throws -> NSMenu {
        try XCTUnwrap(menu.items.first { $0.title == title }?.submenu, "no submenu \(title)", file: file, line: line)
    }

    // MARK: - The menu

    func testAFileHasBothEntriesTheSecondInPlaceOfTheFirstWithShift() throws {
        let pending = Pending()
        let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions(pending))
        XCTAssertEqual(titles(menu), ["Öffnen", "Öffnen mit", "Immer öffnen mit", "-", "Vorschau", "Pfad kopieren"])
        guard menu.numberOfItems > 2 else { return }
        let (once, always) = (menu.items[1], menu.items[2])
        XCTAssertFalse(once.isAlternate)
        XCTAssertEqual(once.keyEquivalentModifierMask, [])
        XCTAssertTrue(always.isAlternate)
        XCTAssertEqual(always.keyEquivalentModifierMask, .shift)
        XCTAssertEqual([once.keyEquivalent, always.keyEquivalent], ["", ""])
        XCTAssertNotNil(once.submenu)
        XCTAssertNotNil(always.submenu)
        XCTAssertTrue(once.isEnabled)
        XCTAssertTrue(always.isEnabled)
        XCTAssertEqual(pending.types, [[.plainText]], "one lookup for both submenus")
    }

    func testAPackageThatIsNoApplicationHasBothEntries() {
        let menu = ContextMenu.menu(for: [package("Letter.rtfd")], actions: actions(Pending()))
        XCTAssertEqual(Array(titles(menu).prefix(4)), ["Öffnen", "Öffnen mit", "Immer öffnen mit", "Paketinhalt zeigen"])
    }

    func testFoldersApplicationsAndEmptySpaceHaveNeitherEntry() {
        let pending = Pending()
        let actions = actions(pending)
        for items in [[folder("dir")], [package("Thing.app")], [file("a.txt"), folder("dir")], [package("Thing.APP"), file("a.txt")], []] {
            let shown = titles(ContextMenu.menu(for: items, actions: actions))
            XCTAssertFalse(shown.contains("Öffnen mit"), "\(items.map(\.name))")
            XCTAssertFalse(shown.contains("Immer öffnen mit"), "\(items.map(\.name))")
        }
        XCTAssertTrue(pending.types.isEmpty, "nothing to look up")
    }

    func testTheSubmenusSayLoadingUntilTheApplicationsAreThereAndThenFillThemselves() throws {
        let pending = Pending()
        let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions(pending))
        for title in ["Öffnen mit", "Immer öffnen mit"] {
            let sub = try submenu(title, of: menu)
            XCTAssertEqual(titles(sub), ["Lädt…"])
            XCTAssertEqual(sub.items.first?.isEnabled, false)
        }
        try XCTUnwrap(pending.apps.first)(choices(standard: viewer, others: [editor, writer]))
        for title in ["Öffnen mit", "Immer öffnen mit"] {
            let sub = try submenu(title, of: menu)
            XCTAssertEqual(titles(sub), ["Viewer (Standard)", "-", "Editor", "Writer", "-", "Anderes Programm…"])
            XCTAssertTrue(sub.items.allSatisfy { $0.isSeparatorItem || $0.isEnabled })
        }
        XCTAssertEqual(pending.icons.map(\.urls), [[viewer.url, editor.url, writer.url]])
        let icons = [viewer, editor, writer].map { _ in NSImage(size: NSSize(width: 16, height: 16)) }
        try XCTUnwrap(pending.icons.first).deliver(icons)
        for title in ["Öffnen mit", "Immer öffnen mit"] {
            let images = try submenu(title, of: menu).items.map(\.image)
            XCTAssertEqual(images.map { $0.map(ObjectIdentifier.init) },
                [ObjectIdentifier(icons[0]), nil, ObjectIdentifier(icons[1]), ObjectIdentifier(icons[2]), nil, nil])
        }
    }

    func testTheSubmenuWithoutADefaultOrWithoutOtherApplications() throws {
        func filled(_ found: AppChoices) throws -> [String] {
            let pending = Pending()
            let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions(pending))
            try XCTUnwrap(pending.apps.first)(found)
            return titles(try submenu("Öffnen mit", of: menu))
        }
        XCTAssertEqual(try filled(choices(standard: nil, others: [editor])), ["Editor", "-", "Anderes Programm…"])
        XCTAssertEqual(try filled(choices(standard: viewer, others: [])), ["Viewer (Standard)", "-", "Anderes Programm…"])
        XCTAssertEqual(try filled(choices(standard: nil, others: [])), ["Anderes Programm…"])
    }

    func testAChoiceSaysWhichApplicationAndWhetherForAlways() throws {
        let pending = Pending()
        let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions(pending))
        try XCTUnwrap(pending.apps.first)(choices(standard: viewer, others: [editor]))
        let once = try submenu("Öffnen mit", of: menu)
        let always = try submenu("Immer öffnen mit", of: menu)
        for sub in [once, always] {
            for title in ["Viewer (Standard)", "Editor", "Anderes Programm…"] {
                sub.fire(at: sub.indexOfItem(withTitle: title))
            }
        }
        XCTAssertEqual(pending.chosen, [
            .app(viewer, always: false), .app(editor, always: false), .other(always: false),
            .app(viewer, always: true), .app(editor, always: true), .other(always: true),
        ])
    }

    func testWithoutAnExtensionThereIsNoAlways() throws {
        let menu = ContextMenu.menu(for: [file("README")], actions: actions(Pending()))
        XCTAssertEqual(menu.items.first { $0.title == "Öffnen mit" }?.isEnabled, true)
        XCTAssertEqual(menu.items.first { $0.title == "Immer öffnen mit" }?.isEnabled, false)
    }

    func testALateDeliveryAfterTheMenuIsGoneChangesNothing() throws {
        let pending = Pending()
        let actions = actions(pending)
        weak var menu: NSMenu?
        weak var sub: NSMenu?
        autoreleasepool {
            let built = ContextMenu.menu(for: [file("a.txt")], actions: actions)
            menu = built
            sub = built.items.first { $0.title == "Öffnen mit" }?.submenu
        }
        XCTAssertNil(menu, "the waiting delivery keeps no menu")
        XCTAssertNil(sub, "the waiting delivery keeps no submenu")
        try XCTUnwrap(pending.apps.first)(choices(standard: viewer, others: []))
        XCTAssertTrue(pending.icons.isEmpty, "no icons for a menu that is gone")
        XCTAssertTrue(pending.chosen.isEmpty)
    }

    func testTheMenuDoesNotWaitForTheApplications() {
        var actions = actions(Pending())
        actions.loadApps = { _, _ in }
        let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions)
        XCTAssertEqual(menu.items.first { $0.title == "Öffnen mit" }?.submenu.map(titles), ["Lädt…"])
    }

    // MARK: - In a window

    /// Where and under which appearance an icon was drawn.
    private final class DrawLog: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [(onMain: Bool, dark: Bool)] = []

        var drawings: [(onMain: Bool, dark: Bool)] { lock.lock(); defer { lock.unlock() }; return made }

        func add(onMain: Bool, dark: Bool) { lock.lock(); made.append((onMain, dark)); lock.unlock() }
    }

    private struct Setup {
        let scratch: Scratch
        let manager: WindowManager
        let window: BrowserWindowController
        let folder: URL
        let opened: OpenerLog
        let apps: FakeApps

        @MainActor func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    }

    /// `choose`: what the panel of "Anderes Programm…" answers.
    private func setup(
        files: [String], apps: FakeApps = FakeApps(), choose: URL? = nil, appIcon: (@Sendable (URL) -> NSImage)? = nil
    ) throws -> Setup {
        let scratch = try Scratch()
        let start = try scratch.folder("s")
        for path in files { try scratch.file("s/" + path, size: 3) }
        let opened = OpenerLog()
        var services = try testServices(scratch, opened: opened, apps: apps)
        services.chooseApp = { _, answer in answer(choose) }
        if let appIcon { services.appIcon = appIcon }
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: start)
        window.waitForRows(of: start)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return Setup(scratch: scratch, manager: manager, window: window, folder: start, opened: opened, apps: apps)
    }

    private func textApps() -> FakeApps {
        FakeApps([.plainText: [viewer, editor]], defaults: [.plainText: viewer])
    }

    /// The submenu of the context menu of the selected rows, once it is filled.
    private func filled(
        _ title: String, row: Int, in s: Setup, file: StaticString = #filePath, line: UInt = #line
    ) throws -> NSMenu {
        let sub = try submenu(title, of: s.window.list.contextMenu(forRow: row), file: file, line: line)
        waitUntil(file: file, line: line) { titles(sub) != ["Lädt…"] }
        return sub
    }

    private func pick(_ entry: String, in sub: NSMenu, file: StaticString = #filePath, line: UInt = #line) {
        let index = sub.indexOfItem(withTitle: entry)
        XCTAssertGreaterThanOrEqual(index, 0, "no entry \(entry) in \(titles(sub))", file: file, line: line)
        if index >= 0 { sub.fire(at: index) }
    }

    func testTheApplicationsArriveWhileAMenuIsOpen() throws {
        // AppKit puts the mode of menu tracking among the common modes; an open menu runs the loop in it.
        _ = NSApplication.shared
        let s = try setup(files: ["a.txt"], apps: textApps())
        let sub = try submenu("Öffnen mit", of: s.window.list.contextMenu(forRow: 0))
        let deadline = Date().addingTimeInterval(30)
        while (titles(sub) == ["Lädt…"] || sub.items.first?.image == nil) && Date() < deadline {
            _ = RunLoop.current.run(mode: .eventTracking, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(titles(sub), ["Viewer (Standard)", "-", "Editor", "-", "Anderes Programm…"])
        XCTAssertNotNil(sub.items.first?.image, "the icons arrive the same way")
    }

    /// The system's icons render when first drawn, so the menu gets pixels drawn beforehand.
    func testTheIconsAreDrawnOffTheMainThreadAt16PointsForTheAppearanceOfTheWindow() throws {
        for (name, dark) in [(NSAppearance.Name.darkAqua, true), (.aqua, false)] {
            let log = DrawLog()
            let s = try setup(files: ["a.txt"], apps: textApps(), appIcon: { _ in
                NSImage(size: NSSize(width: 512, height: 512), flipped: false) { _ in
                    log.add(onMain: Thread.isMainThread, dark: IconProvider.isDark(.currentDrawing()))
                    return true
                }
            })
            s.window.window?.appearance = NSAppearance(named: name)
            let sub = try filled("Öffnen mit", row: 0, in: s)
            waitUntil { sub.items.first?.image != nil }
            let image = try XCTUnwrap(sub.items.first?.image)
            XCTAssertEqual(image.size, NSSize(width: 16, height: 16))
            XCTAssertFalse(image.representations.isEmpty)
            XCTAssertTrue(image.representations.allSatisfy { $0 is NSBitmapImageRep }, "\(image.representations)")
            XCTAssertFalse(log.drawings.isEmpty)
            XCTAssertTrue(log.drawings.allSatisfy { !$0.onMain && $0.dark == dark }, "\(log.drawings)")
        }
    }

    func testThreeFilesOpenWithOneCallAndChangeNoDefault() throws {
        let s = try setup(files: ["a.txt", "b.txt", "c.txt"], apps: textApps())
        s.window.confirmOpening = { _, _ in XCTFail("must not ask for three") }
        s.window.list.table.selectAll(nil)
        pick("Editor", in: try filled("Öffnen mit", row: 1, in: s))
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [["a.txt", "b.txt", "c.txt"].map { s.url($0).path }])
        XCTAssertEqual(s.opened.with.map(\.app), [editor.url])
        XCTAssertTrue(s.opened.urls.isEmpty, "not with the default application")
        XCTAssertTrue(s.apps.changes.isEmpty)
    }

    func testElevenFilesAskFirst() throws {
        let s = try setup(files: (0..<11).map { "f\($0).txt" }, apps: textApps())
        var asked: [Int] = []
        var proceed: (() -> Void)?
        s.window.confirmOpening = { count, go in asked.append(count); proceed = go }
        s.window.list.table.selectAll(nil)
        pick("Editor", in: try filled("Öffnen mit", row: 0, in: s))
        XCTAssertEqual(asked, [11])
        XCTAssertTrue(s.opened.with.isEmpty, "nothing before the answer")
        proceed?()
        XCTAssertEqual(s.opened.with.map(\.urls.count), [11])
    }

    func testAnotherApplicationIsAskedForAndCancellingOpensNothing() throws {
        let cancelled = try setup(files: ["a.txt"], apps: textApps())
        pick("Anderes Programm…", in: try filled("Öffnen mit", row: 0, in: cancelled))
        XCTAssertTrue(cancelled.opened.with.isEmpty)
        XCTAssertTrue(cancelled.opened.urls.isEmpty)

        let s = try setup(files: ["a.txt"], apps: textApps(), choose: writer.url)
        pick("Anderes Programm…", in: try filled("Öffnen mit", row: 0, in: s))
        XCTAssertEqual(s.opened.with.map(\.app), [writer.url])
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [[s.url("a.txt").path]])
        XCTAssertTrue(s.apps.changes.isEmpty)
    }

    func testAlwaysOpensOnceAndLeavesTheDefaultAlone() throws {
        let s = try setup(files: ["a.txt"], apps: textApps())
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        XCTAssertEqual(s.opened.with.map(\.app), [editor.url])
        XCTAssertTrue(s.apps.changes.isEmpty)
    }

    func testAHitOfASearchOpensUnderItsOwnAddress() throws {
        let s = try setup(files: ["x.txt", "b/x.txt"], apps: textApps())
        s.window.model.search(for: "x")
        waitUntil { s.window.model.searchState?.phase == .finished && s.window.model.rows.count == 2 }
        addTeardownBlock { @MainActor in
            s.window.model.endSearch()
            waitUntil { s.window.model.liveScansForTests == 0 && s.window.model.liveWatchersForTests == 0 }
        }
        let row = try XCTUnwrap(s.window.list.items.firstIndex { $0.key == "b/x.txt" })
        pick("Editor", in: try filled("Öffnen mit", row: row, in: s))
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [[s.url("b/x.txt").path]])
    }

    func testAnOpenRenameIsFinishedFirstAndTheFileOpensUnderItsNewName() throws {
        let s = try setup(files: ["a.txt"], apps: textApps())
        s.window.list.showSelection(["a.txt"])
        let sub = try filled("Öffnen mit", row: 0, in: s)
        s.window.renameSelection(nil)
        let session = try XCTUnwrap(s.window.renameSession)
        let text = try XCTUnwrap(session.field.currentEditor() as? NSTextView)
        text.selectAll(nil)
        text.insertText("b.txt", replacementRange: text.selectedRange)
        pick("Editor", in: sub)
        XCTAssertTrue(s.opened.with.isEmpty, "not before the rename is answered")
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [[s.url("b.txt").path]])
        XCTAssertTrue(FileManager.default.fileExists(atPath: s.url("b.txt").path))
    }
}
