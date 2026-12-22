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

    /// The applications of the entry, with Shift down if it has to be there for the title.
    private func submenu(_ title: String, of menu: NSMenu, file: StaticString = #filePath, line: UInt = #line) throws -> NSMenu {
        let item = try XCTUnwrap(menu.items.compactMap { $0 as? OpenWithItem }.first, "no entry", file: file, line: line)
        press(title == "Immer öffnen mit" ? .shift : [])
        item.followKeys()
        XCTAssertEqual(item.title, title, file: file, line: line)
        return item.apps
    }

    // MARK: - The menu

    /// The item, with Shift as the test says.
    private func item(of menu: NSMenu) throws -> OpenWithItem {
        try XCTUnwrap(menu.items.compactMap { $0 as? OpenWithItem }.first)
    }

    private func press(_ keys: NSEvent.ModifierFlags) {
        OpenWithItem.modifiers = { keys }
    }

    override func setUp() async throws { press([]) }
    override func tearDown() async throws { OpenWithItem.modifiers = { NSEvent.modifierFlags } }

    func testShiftChangesTheOneEntryAndKeepsItsSubmenu() throws {
        let pending = Pending()
        let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions(pending))
        XCTAssertEqual(titles(menu), ["Öffnen", "Öffnen mit", "-", "Vorschau", "Pfad kopieren"])
        let item = try item(of: menu)
        let sub = try XCTUnwrap(item.submenu)
        try XCTUnwrap(pending.apps.first)(choices(standard: viewer, others: [editor]))
        let entries = sub.items
        press(.shift)
        item.followKeys()
        XCTAssertEqual(titles(menu), ["Öffnen", "Immer öffnen mit", "-", "Vorschau", "Pfad kopieren"])
        XCTAssertTrue(item.submenu === sub)
        XCTAssertEqual(sub.items, entries, "an open submenu keeps its entries")
        XCTAssertTrue(item.isEnabled)
        press([])
        item.followKeys()
        XCTAssertEqual(item.title, "Öffnen mit")
        XCTAssertEqual(pending.types, [[.plainText]], "one lookup")
    }

    func testTheOpenMenuFollowsShiftByItselfUntilItCloses() throws {
        _ = NSApplication.shared
        let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions(Pending()))
        let item = try item(of: menu)
        let delegate = try XCTUnwrap(menu.delegate)
        XCTAssertTrue(delegate === item)
        func run(until done: () -> Bool, atMost seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() && Date() < deadline {
                _ = RunLoop.current.run(mode: .eventTracking, before: Date().addingTimeInterval(0.01))
            }
        }
        item.menuNeedsUpdate(menu)
        XCTAssertEqual(item.title, "Öffnen mit")
        let width = menu.size.width
        item.menuWillOpen(menu)
        press(.shift)
        run(until: { item.title == "Immer öffnen mit" }, atMost: 30)
        XCTAssertEqual(item.title, "Immer öffnen mit")
        XCTAssertEqual(menu.size.width, width, "the submenu does not move")
        item.menuDidClose(menu)
        press([])
        run(until: { false }, atMost: 0.2)
        XCTAssertEqual(item.title, "Immer öffnen mit", "nothing runs once the menu is closed")
    }

    func testShiftHeldBeforeTheMenuOpensCounts() throws {
        let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions(Pending()))
        press(.shift)
        try item(of: menu).menuNeedsUpdate(menu)
        XCTAssertEqual(try item(of: menu).title, "Immer öffnen mit")
    }

    func testAPackageThatIsNoApplicationHasTheEntry() {
        let menu = ContextMenu.menu(for: [package("Letter.rtfd")], actions: actions(Pending()))
        XCTAssertEqual(Array(titles(menu).prefix(4)), ["Öffnen", "Öffnen mit", "Paketinhalt zeigen", "-"])
    }

    func testFoldersApplicationsAndEmptySpaceHaveNoEntry() {
        let pending = Pending()
        let actions = actions(pending)
        for items in [[folder("dir")], [package("Thing.app")], [file("a.txt"), folder("dir")], [package("Thing.APP"), file("a.txt")], []] {
            let shown = titles(ContextMenu.menu(for: items, actions: actions))
            XCTAssertFalse(shown.contains("Öffnen mit"), "\(items.map(\.name))")
        }
        XCTAssertTrue(pending.types.isEmpty, "nothing to look up")
    }

    func testTheSubmenuSaysLoadingUntilTheApplicationsAreThereAndThenFillsItself() throws {
        let pending = Pending()
        let menu = ContextMenu.menu(for: [file("a.txt")], actions: actions(pending))
        let sub = try submenu("Öffnen mit", of: menu)
        XCTAssertEqual(titles(sub), ["Lädt…"])
        XCTAssertEqual(sub.items.first?.isEnabled, false)
        press(.shift)
        try item(of: menu).followKeys()
        press([])
        try item(of: menu).followKeys()
        XCTAssertEqual(sub.items.first?.isEnabled, false, "Shift does not switch it on")
        try XCTUnwrap(pending.apps.first)(choices(standard: viewer, others: [editor, writer]))
        XCTAssertEqual(titles(sub), ["Viewer (Standard)", "-", "Editor", "Writer", "-", "Anderes Programm…"])
        XCTAssertTrue(sub.items.allSatisfy { $0.isSeparatorItem || $0.isEnabled })
        XCTAssertEqual(pending.icons.map(\.urls), [[viewer.url, editor.url, writer.url]])
        let icons = [viewer, editor, writer].map { _ in NSImage(size: NSSize(width: 16, height: 16)) }
        try XCTUnwrap(pending.icons.first).deliver(icons)
        XCTAssertEqual(sub.items.map { $0.image.map(ObjectIdentifier.init) },
            [ObjectIdentifier(icons[0]), nil, ObjectIdentifier(icons[1]), ObjectIdentifier(icons[2]), nil, nil])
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
        let sub = try submenu("Öffnen mit", of: menu)
        for keys: NSEvent.ModifierFlags in [[], .shift] {
            press(keys)
            try item(of: menu).followKeys()
            for title in ["Viewer (Standard)", "Editor", "Anderes Programm…"] {
                sub.fire(at: sub.indexOfItem(withTitle: title))
            }
        }
        XCTAssertEqual(pending.chosen, [
            .app(viewer, always: false), .app(editor, always: false), .other(always: false),
            .app(viewer, always: true), .app(editor, always: true), .other(always: true),
        ])
    }

    func testWithoutAnExtensionNothingCanBeChosenForAlways() throws {
        for shiftFirst in [false, true] {
            let pending = Pending()
            let menu = ContextMenu.menu(for: [file("README")], actions: actions(pending))
            let item = try item(of: menu)
            press(shiftFirst ? .shift : [])
            item.followKeys()
            try XCTUnwrap(pending.apps.first)(choices(standard: viewer, others: [editor]))
            press(.shift)
            item.followKeys()
            XCTAssertEqual(item.title, "Immer öffnen mit")
            XCTAssertTrue(item.apps.items.allSatisfy { $0.isSeparatorItem || !$0.isEnabled })
            press([])
            item.followKeys()
            XCTAssertTrue(item.apps.items.allSatisfy { $0.isSeparatorItem || $0.isEnabled })
        }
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
        files: [String], apps: FakeApps = FakeApps(), choose: URL? = nil, ownBundleID: String? = nil,
        appIcon: (@Sendable (URL) -> NSImage)? = nil
    ) throws -> Setup {
        let scratch = try Scratch()
        let start = try scratch.folder("s")
        for path in files { try scratch.file("s/" + path, size: 3) }
        let opened = OpenerLog()
        var services = try testServices(scratch, opened: opened, apps: apps, bundleID: ownBundleID)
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
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.opened.with.map(\.app), [writer.url])
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [[s.url("a.txt").path]])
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

    // MARK: - Always

    private func askingApps() -> FakeApps {
        FakeApps(
            [.plainText: [viewer, editor], .pdf: [viewer, editor]], defaults: [.plainText: viewer, .pdf: viewer], asks: true)
    }

    private func bar(_ window: BrowserWindowController) -> StatusBar { window.list.statusBar }

    private static let waitingForText =
        "Warte auf macOS: .txt-Dateien immer mit „Editor“ öffnen."
    private static let waitingForPDF =
        "Warte auf macOS: .pdf-Dateien immer mit „Editor“ öffnen."

    func testAlwaysChangesTheDefaultWaitsForTheAnswerAndThenOpens() throws {
        let s = try setup(files: ["a.txt", "b.txt"], apps: askingApps())
        s.window.list.table.selectAll(nil)
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        XCTAssertEqual(s.apps.changes.map(\.app), [editor.url])
        XCTAssertEqual(s.apps.changes.map(\.type), [.plainText])
        XCTAssertEqual(bar(s.window).shownText, Self.waitingForText)
        drainMainQueue()
        XCTAssertTrue(s.opened.with.isEmpty, "nothing opens over the question")

        s.apps.answer(accept: true)
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.opened.with.map(\.app), [editor.url])
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [["a.txt", "b.txt"].map { s.url($0).path }])
        XCTAssertEqual(bar(s.window).shownText, ".txt-Dateien öffnen jetzt mit „Editor“.")
        XCTAssertFalse(bar(s.window).holdsStayingMessage)
        bar(s.window).clearMessage()
        XCTAssertNil(bar(s.window).shownText, "the hint went with the answer")
    }

    func testKeepingTheOldApplicationStillOpensWithTheChosenOne() throws {
        let s = try setup(files: ["a.txt"], apps: askingApps())
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        s.apps.answer(accept: false)
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.opened.with.map(\.app), [editor.url])
        XCTAssertEqual(bar(s.window).shownText, "Unverändert: .txt-Dateien öffnen weiter mit „Viewer“.")
        XCTAssertTrue(bar(s.window).holdsStayingMessage, "the chosen application may cover the window now")
        bar(s.window).clearMessage()
        XCTAssertNil(bar(s.window).shownText)
    }

    func testTheDefaultOfTodayIsNotAskedForAndOpens() throws {
        let s = try setup(files: ["a.txt"], apps: askingApps())
        pick("Viewer (Standard)", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertTrue(s.apps.changes.isEmpty)
        XCTAssertEqual(bar(s.window).shownText, ".txt-Dateien öffnen schon mit „Viewer“.")
    }

    func testAlwaysWithAnotherApplicationThatHasToBeChosen() throws {
        let s = try setup(files: ["a.txt"], apps: textApps(), choose: writer.url)
        pick("Anderes Programm…", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.apps.changes.map(\.app), [writer.url])
        XCTAssertEqual(s.opened.with.map(\.app), [writer.url])
        XCTAssertEqual(bar(s.window).shownText, ".txt-Dateien öffnen jetzt mit „Writer“.")
    }

    func testElevenFilesAskBeforeTheDefaultChanges() throws {
        let s = try setup(files: (0..<11).map { "f\($0).txt" }, apps: textApps())
        var proceed: (() -> Void)?
        s.window.confirmOpening = { _, go in proceed = go }
        s.window.list.table.selectAll(nil)
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        XCTAssertNotNil(proceed)
        XCTAssertNil(bar(s.window).waitingText, "nothing has begun")
        proceed?()
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.apps.changes.count, 1)
        XCTAssertEqual(s.opened.with.map(\.urls.count), [11])
    }

    func testAFileRenamedToANameWithoutAnExtensionOnlyOpens() throws {
        let s = try setup(files: ["a.txt"], apps: textApps())
        s.window.list.showSelection(["a.txt"])
        let sub = try filled("Immer öffnen mit", row: 0, in: s)
        s.window.renameSelection(nil)
        let session = try XCTUnwrap(s.window.renameSession)
        let text = try XCTUnwrap(session.field.currentEditor() as? NSTextView)
        text.selectAll(nil)
        text.insertText("README", replacementRange: text.selectedRange)
        pick("Editor", in: sub)
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [[s.url("README").path]])
        XCTAssertTrue(s.apps.changes.isEmpty, "never the default for files of unknown type")
    }

    func testALinkOpensUnderItsOwnAddress() throws {
        let s = try setup(files: ["target.txt"], apps: textApps())
        try FileManager.default.createSymbolicLink(atPath: s.url("link.txt").path, withDestinationPath: "target.txt")
        s.window.reload()
        waitUntil { s.window.list.items.count == 2 }
        let row = try XCTUnwrap(s.window.list.items.firstIndex { $0.name == "link.txt" })
        pick("Editor", in: try filled("Immer öffnen mit", row: row, in: s))
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [[s.url("link.txt").path]])
    }

    func testTheHintLeavesALaterMessageAloneAndDoesNotComeBackAfterTheAnswer() throws {
        let s = try setup(files: ["a.txt"], apps: askingApps())
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        let bar = bar(s.window)
        bar.showMessage("Etwas anderes.")
        XCTAssertEqual(bar.shownText, "Etwas anderes.", "a later message covers the hint")
        bar.clearMessage()
        XCTAssertEqual(bar.shownText, Self.waitingForText, "macOS still waits")
        bar.showMessage("Noch etwas.")
        bar.waitingText = nil
        XCTAssertEqual(bar.shownText, "Noch etwas.", "the end of the hint leaves the message")
        bar.clearMessage()
        XCTAssertNil(bar.shownText)
        s.apps.answer(accept: true)
        waitUntil { !s.opened.with.isEmpty }
        bar.clearMessage()
        XCTAssertNil(bar.shownText)
    }

    func testTwoChangesInOneWindowWaitForEachOtherAndEachSaysItsEnd() throws {
        let s = try setup(files: ["a.txt", "b.pdf"], apps: askingApps())
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        pick("Editor", in: try filled("Immer öffnen mit", row: 1, in: s))
        waitUntil { s.window.defaultAppHints.count == 2 }
        XCTAssertEqual(bar(s.window).shownText, Self.waitingForText, "the older one, whose question is open")
        XCTAssertEqual(s.apps.changes.map(\.type), [.plainText])

        s.apps.answer(accept: true)
        waitUntil { s.opened.with.count == 1 && s.apps.isAsking }
        XCTAssertEqual(bar(s.window).shownText, ".txt-Dateien öffnen jetzt mit „Editor“.")
        bar(s.window).clearMessage()
        XCTAssertEqual(bar(s.window).shownText, Self.waitingForPDF)
        XCTAssertEqual(s.apps.changes.map(\.type), [.plainText, .pdf])

        s.apps.answer(accept: false)
        waitUntil { s.opened.with.count == 2 }
        XCTAssertEqual(bar(s.window).shownText, "Unverändert: .pdf-Dateien öffnen weiter mit „Viewer“.")
        bar(s.window).clearMessage()
        XCTAssertNil(bar(s.window).shownText)
    }

    func testTwoWindowsWaitForEachOtherAndEachShowsItsOwn() throws {
        let s = try setup(files: ["a.txt", "b.pdf"], apps: askingApps())
        let other = s.manager.newWindow(at: s.folder)
        other.waitForRows(of: s.folder)
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        let sub = try submenu("Immer öffnen mit", of: other.list.contextMenu(forRow: 1))
        waitUntil { titles(sub) != ["Lädt…"] }
        pick("Editor", in: sub)
        waitUntil { other.defaultAppHints.count == 1 }
        XCTAssertEqual(bar(s.window).shownText, Self.waitingForText)
        XCTAssertEqual(bar(other).shownText, Self.waitingForPDF)
        XCTAssertEqual(s.apps.changes.map(\.type), [.plainText], "one question at a time, also from two windows")
        s.apps.answer(accept: true)
        waitUntil { s.opened.with.count == 1 && s.apps.isAsking }
        XCTAssertEqual(bar(s.window).shownText, ".txt-Dateien öffnen jetzt mit „Editor“.")
        XCTAssertEqual(bar(other).shownText, Self.waitingForPDF)
        s.apps.answer(accept: true)
        waitUntil { s.opened.with.count == 2 }
        XCTAssertEqual(bar(other).shownText, ".pdf-Dateien öffnen jetzt mit „Editor“.")
        XCTAssertEqual(bar(s.window).shownText, ".txt-Dateien öffnen jetzt mit „Editor“.")
    }

    func testAResultJoinsAMessageThatWaitsToBeSeen() throws {
        let s = try setup(files: ["a.txt", "b.pdf"], apps: askingApps())
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        pick("Editor", in: try filled("Immer öffnen mit", row: 1, in: s))
        waitUntil { s.window.defaultAppHints.count == 2 }
        s.apps.answer(accept: false)
        waitUntil { s.opened.with.count == 1 && s.apps.isAsking }
        s.apps.answer(accept: true)
        waitUntil { s.opened.with.count == 2 }
        XCTAssertEqual(
            bar(s.window).shownText,
            "Unverändert: .txt-Dateien öffnen weiter mit „Viewer“. .pdf-Dateien öffnen jetzt mit „Editor“.")
        XCTAssertTrue(bar(s.window).holdsStayingMessage)
    }

    func testAResultFromAClosedWindowJoinsAMessageThatWaitsOnTheOther() throws {
        let s = try setup(files: ["a.txt"], apps: askingApps())
        let other = s.manager.newWindow(at: s.folder)
        other.waitForRows(of: s.folder)
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        s.window.close()
        bar(other).showMessage("Etwas blieb liegen.", staysUntilSeen: true)
        s.apps.answer(accept: true)
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(bar(other).shownText, "Etwas blieb liegen. .txt-Dateien öffnen jetzt mit „Editor“.")
        XCTAssertTrue(bar(other).holdsStayingMessage)
    }

    func testAWindowClosedBeforeTheAnswerIsReleasedAndTheResultShowsOnAnother() throws {
        let s = try setup(files: ["a.txt"], apps: askingApps())
        weak var closed: BrowserWindowController?
        weak var closedWindow: NSWindow?
        try autoreleasepool {
            let window = s.manager.newWindow(at: s.folder)
            window.waitForRows(of: s.folder)
            let sub = try submenu("Immer öffnen mit", of: window.list.contextMenu(forRow: 0))
            waitUntil { titles(sub) != ["Lädt…"] }
            pick("Editor", in: sub)
            waitUntil { s.apps.isAsking }
            closed = window
            closedWindow = window.window
            window.close()
        }
        waitUntil { closed == nil && closedWindow == nil }
        XCTAssertTrue(s.opened.with.isEmpty)
        XCTAssertNil(bar(s.window).shownText, "the hint belonged to the window that is gone")
        s.apps.answer(accept: false)
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(s.opened.with.map(\.app), [editor.url])
        XCTAssertEqual(s.opened.with.map { $0.urls.map(\.path) }, [[s.url("a.txt").path]])
        XCTAssertEqual(bar(s.window).shownText, "Unverändert: .txt-Dateien öffnen weiter mit „Viewer“.")
        XCTAssertTrue(bar(s.window).holdsStayingMessage)
    }

    func testAClosedWindowThatIsStillHeldHandsTheResultOnToo() throws {
        let s = try setup(files: ["a.txt"], apps: askingApps())
        var elsewhere: [(text: String, stays: Bool)] = []
        s.window.handOnMessage = { [opened = s.opened] in
            XCTAssertEqual(opened.with.count, 1, "the file opens before the text shows")
            elsewhere.append(($0, $1))
        }
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        s.window.close()
        s.apps.answer(accept: true)
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(elsewhere.map(\.text), [".txt-Dateien öffnen jetzt mit „Editor“."])
        XCTAssertEqual(elsewhere.map(\.stays), [false])
        XCTAssertNil(bar(s.window).messageText)
    }

    /// The end waits for the next window: an alert would hold back the reveal that opens it.
    func testAnEndWithoutAWindowWaitsForTheNextOneAndHoldsNothingBack() throws {
        let s = try setup(files: ["a.txt"], apps: askingApps())
        var alerts: [String] = []
        s.manager.presentAlert = { alerts.append($0) }
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { s.apps.isAsking }
        s.window.close()
        XCTAssertTrue(s.manager.controllers.isEmpty)
        s.apps.answer(accept: false)
        waitUntil { !s.opened.with.isEmpty }
        drainMainQueue()
        XCTAssertEqual(s.manager.pendingNotices, 1)
        s.manager.reveal([s.url("a.txt")])
        waitUntil { s.manager.controllers.first?.list.selectedItems.map(\.name) == ["a.txt"] }
        let next = try XCTUnwrap(s.manager.controllers.first)
        XCTAssertEqual(bar(next).messageText, "Unverändert: .txt-Dateien öffnen weiter mit „Viewer“.")
        XCTAssertTrue(bar(next).holdsStayingMessage)
        XCTAssertEqual(alerts, [], "no alert was asked for")
        XCTAssertEqual(s.manager.lostMessages, [])
    }

    func testTheHintShowsBeforeTheApplicationIsLookedAt() throws {
        let gate = DispatchSemaphore(value: 0)
        let apps = textApps()
        let s = try setup(files: ["a.txt"], apps: apps, choose: writer.url)
        let sub = try filled("Immer öffnen mit", row: 0, in: s)
        apps.infoGate = gate
        defer { gate.signal() }
        pick("Anderes Programm…", in: sub)
        XCTAssertEqual(bar(s.window).shownText, "Warte auf macOS: .txt-Dateien immer mit „Writer“ öffnen.")
        XCTAssertTrue(s.apps.changes.isEmpty)
        gate.signal()
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertNil(bar(s.window).waitingText)
    }

    func testFinderchenItselfIsRefusedOnceAndAlways() throws {
        let own = AppInfo(url: URL(fileURLWithPath: "/invented/Copy.app"), bundleID: "test.own", name: "finderchen", version: nil)
        for title in ["Öffnen mit", "Immer öffnen mit"] {
            // Chosen in the panel, and in the menu, where the system may list it.
            for entry in ["Anderes Programm…", "finderchen"] {
                let s = try setup(
                    files: ["a.txt"], apps: FakeApps([.plainText: [viewer, own]], defaults: [.plainText: viewer]), choose: own.url,
                    ownBundleID: "test.own")
                pick(entry, in: try filled(title, row: 0, in: s))
                waitUntil(5) { bar(s.window).messageText != nil || !s.opened.with.isEmpty }
                XCTAssertEqual(
                    bar(s.window).messageText, "Mit finderchen selbst lässt sich das nicht öffnen. Wähl ein anderes Programm.",
                    "\(title), \(entry)")
                XCTAssertNil(bar(s.window).waitingText)
                XCTAssertTrue(s.opened.with.isEmpty, "\(title), \(entry)")
                XCTAssertTrue(s.apps.changes.isEmpty, "\(title), \(entry)")
            }
        }
    }

    /// Without a key or main window: the app is not in front.
    func testAFailureToOpenShowsOnTheBrowserWindowUsedLast() throws {
        _ = NSApplication.shared
        let queue = DialogQueue.shared
        let before = queue.frontWindow
        defer { queue.frontWindow = before }
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        queue.frontWindow = { window }
        XCTAssertNil(NSApp.keyWindow ?? NSApp.mainWindow)
        XCTAssertTrue(Opener.sheetWindow === window)
    }

    func testAFileWhoseOwnChoiceCannotBeRemovedIsNamed() throws {
        let s = try setup(files: ["a.txt"], apps: textApps())
        let path = s.url("a.txt").path
        XCTAssertEqual(setxattr(path, "com.apple.LaunchServices.OpenWith", "x", 1, 0, XATTR_NOFOLLOW), 0)
        XCTAssertEqual(chmod(path, 0o444), 0)
        pick("Editor", in: try filled("Immer öffnen mit", row: 0, in: s))
        waitUntil { !s.opened.with.isEmpty }
        XCTAssertEqual(
            bar(s.window).shownText,
            ".txt-Dateien öffnen jetzt mit „Editor“. Falls für „a.txt“ ein eigenes Programm festgelegt ist, gilt das vielleicht weiter.")
        XCTAssertTrue(bar(s.window).holdsStayingMessage)
    }

    // MARK: - The texts

    private func end(_ results: [(UTType, DefaultAppChange.Result)], kept: [String] = [], _ items: [FileItem]) -> String {
        Strings.defaultAppEnd(
            .init(
                results: results.map { .init(type: $0.0, result: $0.1) },
                keptOverrides: kept.map { URL(fileURLWithPath: "/invented/\($0)") }),
            app: editor, for: items)
    }

    func testTheTextsOfOneType() {
        let one = [file("a.pdf")]
        XCTAssertEqual(end([(.pdf, .changed)], one), ".pdf-Dateien öffnen jetzt mit „Editor“.")
        XCTAssertEqual(end([(.pdf, .alreadySet)], one), ".pdf-Dateien öffnen schon mit „Editor“.")
        XCTAssertEqual(end([(.pdf, .unchanged(viewer))], one), "Unverändert: .pdf-Dateien öffnen weiter mit „Viewer“.")
        XCTAssertEqual(
            end([(.pdf, .unchanged(nil))], one), "Unverändert: Für .pdf-Dateien ist kein Standardprogramm festgelegt.")
    }

    func testTheTextNamesTheExtensionsOfTheFilesAndCallsAPackageAPackage() throws {
        let package = package("d.rtfd")
        let rtfd = try XCTUnwrap(AppChoices.type(of: package))
        XCTAssertEqual(end([(rtfd, .changed)], [package]), ".rtfd-Pakete öffnen jetzt mit „Editor“.")
        let pictures = [file("a.JPG"), file("b.jpeg"), file("c.jpg")]
        XCTAssertEqual(end([(.jpeg, .changed)], pictures), ".jpg- und .jpeg-Dateien öffnen jetzt mit „Editor“.")
        XCTAssertEqual(
            Strings.waitingForDefaultApp(editor.name, for: [file("a.txt"), package, file("b.pdf")]),
            "Warte auf macOS: .txt- und .pdf-Dateien und .rtfd-Pakete immer mit „Editor“ öffnen.")
    }

    func testSeveralTypesMakeOneText() {
        let items = [file("a.pdf"), file("b.txt"), file("c.png"), file("d.html"), file("e.jpg"), file("f.zip")]
        XCTAssertEqual(
            end([(.pdf, .changed), (.plainText, .changed)], items), ".pdf- und .txt-Dateien öffnen jetzt mit „Editor“.")
        XCTAssertEqual(
            end([
                (.pdf, .unchanged(viewer)), (.plainText, .changed), (.png, .alreadySet), (.html, .unchanged(viewer)),
                (.jpeg, .unchanged(writer)), (.zip, .unchanged(nil)),
            ], kept: ["b.txt", "c.png"], items),
            ".txt-Dateien öffnen jetzt mit „Editor“. .png-Dateien öffnen schon mit „Editor“. "
                + "Unverändert: .pdf- und .html-Dateien öffnen weiter mit „Viewer“. "
                + "Unverändert: .jpg-Dateien öffnen weiter mit „Writer“. "
                + "Unverändert: Für .zip-Dateien ist kein Standardprogramm festgelegt. "
                + "Falls für „b.txt“ und „c.png“ eigene Programme festgelegt sind, gelten die vielleicht weiter.")
    }

    func testTheTextsWhenSomethingElseChangedTheDefault() {
        let one = [file("a.pdf")]
        XCTAssertEqual(end([(.pdf, .other(writer))], one), "Nicht wie gewählt: .pdf-Dateien öffnen jetzt mit „Writer“.")
        XCTAssertEqual(
            end([(.pdf, .other(nil))], one), "Nicht wie gewählt: Für .pdf-Dateien ist jetzt kein Standardprogramm festgelegt.")
    }

    func testAnotherVersionOfTheChosenApplicationCarriesItsVersion() {
        func version(_ version: String?, id: String = "test.editor") -> AppInfo {
            AppInfo(url: URL(fileURLWithPath: "/invented/\(version ?? "none").app"), bundleID: id, name: "Editor", version: version)
        }
        func end(_ results: [(UTType, DefaultAppChange.Result)]) -> String {
            Strings.defaultAppEnd(
                .init(results: results.map { .init(type: $0.0, result: $0.1) }, keptOverrides: []), app: version("1.0"),
                for: [file("a.pdf"), file("b.txt")])
        }
        XCTAssertEqual(end([(.pdf, .unchanged(version("2.0")))]), "Unverändert: .pdf-Dateien öffnen weiter mit „Editor (2.0)“.")
        XCTAssertEqual(
            end([(.pdf, .unchanged(version("2.0"))), (.plainText, .changed)]),
            ".txt-Dateien öffnen jetzt mit „Editor (1.0)“. Unverändert: .pdf-Dateien öffnen weiter mit „Editor (2.0)“.")
        XCTAssertEqual(end([(.pdf, .unchanged(version(nil)))]), "Unverändert: .pdf-Dateien öffnen weiter mit „Editor“.")
        XCTAssertEqual(
            end([(.pdf, .unchanged(version("2.0", id: "test.namesake")))]), "Unverändert: .pdf-Dateien öffnen weiter mit „Editor“.")
        XCTAssertEqual(end([(.pdf, .changed)]), ".pdf-Dateien öffnen jetzt mit „Editor“.")
    }

    // MARK: - The hint in the status bar

    private func freeBar(_ width: CGFloat) -> StatusBar {
        let bar = StatusBar(frame: NSRect(x: 0, y: 0, width: width, height: StatusBar.height))
        bar.messageDuration = 60
        return bar
    }

    func testVoiceOverHearsTheHintOnceAndOnlyWhenItShows() {
        let bar = freeBar(600)
        var spoken: [String] = []
        bar.announce = { spoken.append($0) }
        bar.waitingText = "Warte."
        XCTAssertEqual(spoken, ["Warte."])
        bar.showMessage("Fertig.")
        bar.waitingText = "Warte auf das Nächste."
        XCTAssertEqual(spoken, ["Warte.", "Fertig."], "a message covers it")
        bar.onMessageEnd = { [weak bar] in
            bar?.onMessageEnd = nil
            bar?.showMessage("Noch etwas.")
        }
        bar.clearMessage()
        XCTAssertEqual(spoken, ["Warte.", "Fertig.", "Noch etwas."], "the next message follows at once")
        bar.clearMessage()
        XCTAssertEqual(spoken.last, "Warte auf das Nächste.", "now it shows")
        bar.showMessage("Und noch etwas.")
        bar.clearMessage()
        XCTAssertEqual(spoken.count, 5, "not again after every message")
        bar.showMessage("Zuletzt.")
        bar.waitingText = nil
        bar.clearMessage()
        XCTAssertEqual(spoken.last, "Zuletzt.")
    }

    func testTheHintGivesWayToTheFilterAndKeepsItsTextInTheTooltip() throws {
        let filter = "Urlaubsfotos am Meer"
        let wide = freeBar(1200)
        wide.update(filter: filter, shown: 3, total: 20, selected: 0)
        wide.layoutSubtreeIfNeeded()
        let chip = try XCTUnwrap(wide.frames.chip?.width)

        let bar = freeBar(320)
        bar.update(filter: filter, shown: 3, total: 20, selected: 0)
        bar.waitingText = Self.waitingForText
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(try XCTUnwrap(bar.frames.chip?.width), chip, accuracy: 1, "the filter keeps its text")
        XCTAssertLessThan(bar.frames.left.maxX, 320)
        XCTAssertTrue(bar.subviews.contains { $0.toolTip == Self.waitingForText && !$0.isHidden })
    }
}
