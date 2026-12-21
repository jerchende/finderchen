import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

@MainActor
final class PathBarTests: XCTestCase {
    private func bar(width: CGFloat, names: [String]) -> (PathBar, [URL]) {
        let bar = PathBar(frame: NSRect(x: 0, y: 0, width: width, height: PathBar.height))
        var url = URL(fileURLWithPath: "/", isDirectory: true)
        var segments: [(url: URL, name: String)] = [(url, "Macintosh HD")]
        for name in names {
            url = url.appendingPathComponent(name, isDirectory: true)
            segments.append((url, name))
        }
        bar.setSegments(segments)
        bar.layoutSubtreeIfNeeded()
        return (bar, segments.map(\.url))
    }

    func testPathSegments() {
        let names = ["Benutzer", "ich", "Projekte", "Quartalsabschluss", "Belege", "Eingang"]
        let (wide, urls) = bar(width: 900, names: names)
        XCTAssertEqual(wide.visibleTitles, ["Macintosh HD"] + names)
        XCTAssertTrue(wide.collapsedTitles.isEmpty)

        let (narrow, _) = bar(width: 300, names: names)
        XCTAssertEqual(narrow.visibleTitles.first, "Macintosh HD")
        XCTAssertEqual(narrow.visibleTitles.last, "Eingang")
        XCTAssertTrue(narrow.visibleTitles.contains("…"))
        XCTAssertFalse(narrow.collapsedTitles.isEmpty)
        // The segments next to the folder stay longest; the collapsed ones are the ones after the top.
        XCTAssertEqual(narrow.collapsedTitles.first, "Benutzer")

        var clicked: [URL] = []
        wide.onSelect = { clicked.append($0) }
        wide.clickSegment(at: 2)
        wide.clickSegment(at: urls.count - 1)
        XCTAssertEqual(clicked, [urls[2]])
    }

    func testALongPathLeavesRoomToClick() {
        let long = "Ein Ordner mit einem wirklich sehr langen Namen, der nie ganz passt"
        for names in [["Benutzer", "ich", "Projekte", "Quartalsabschluss", "Belege", "Eingang"], ["Eins", "Zwei", long], [long, long, "Ende"]] {
            // The bar next to the sidebar is never narrower than 320 points.
            for width in stride(from: CGFloat(320), through: 900, by: 20) {
                let (bar, _) = bar(width: width, names: names)
                XCTAssertGreaterThanOrEqual(bar.pathAreaForTests.freeArea.width, PathBar.minimumFreeWidth, "\(names.last!) at \(width)")
            }
        }
    }

    func testCollapsedMenuListsHiddenSegments() {
        let names = ["Benutzer", "ich", "Projekte", "Quartalsabschluss", "Belege", "Eingang"]
        let (narrow, urls) = bar(width: 300, names: names)
        let menu = narrow.collapsedMenu()
        XCTAssertEqual(menu.items.count, narrow.collapsedTitles.count)
        var chosen: URL?
        narrow.onSelect = { chosen = $0 }
        let item = menu.items[0]
        _ = item.target?.perform(item.action, with: item)
        XCTAssertNotNil(chosen)
        XCTAssertTrue(urls.contains(chosen!))
    }

    // MARK: - Copy path from the bar

    private func copyItem(_ menu: NSMenu?) -> NSMenuItem? { menu?.items.first }

    func testRightClickOnASegmentOffersCopyPathForThatFolder() throws {
        let names = ["Benutzer", "ich", "Projekte"]
        let (bar, urls) = bar(width: 900, names: names)
        var copied: [URL] = []
        bar.onCopyPath = { copied.append($0) }
        let point = try XCTUnwrap(bar.segmentCenterForTests(at: 2))
        let menu = try XCTUnwrap(bar.contextMenu(at: point))
        XCTAssertEqual(menu.items.map(\.title), [Strings.copyPath])
        let item = menu.items[0]
        _ = item.target?.perform(item.action, with: item)
        XCTAssertEqual(copied, [urls[2]])
    }

    func testRightClickOnTheLastSegmentAndTheFreeAreaCopiesTheShownFolder() throws {
        let (bar, urls) = bar(width: 900, names: ["Benutzer", "ich"])
        var copied: [URL] = []
        bar.onCopyPath = { copied.append($0) }
        for point in [try XCTUnwrap(bar.segmentCenterForTests(at: urls.count - 1)), try XCTUnwrap(bar.freePointForTests)] {
            let menu = try XCTUnwrap(bar.contextMenu(at: point))
            XCTAssertEqual(menu.items.map(\.title), [Strings.copyPath])
            let item = menu.items[0]
            _ = item.target?.perform(item.action, with: item)
        }
        XCTAssertEqual(copied, [urls.last!, urls.last!])
    }

    func testRightClickOnTheCollapsedSegmentsOffersNothing() throws {
        let (narrow, _) = bar(width: 300, names: ["Benutzer", "ich", "Projekte", "Quartalsabschluss", "Belege", "Eingang"])
        XCTAssertFalse(narrow.collapsedTitles.isEmpty)
        let point = try XCTUnwrap(narrow.ellipsisCenterForTests)
        XCTAssertNil(narrow.contextMenu(at: point))
    }

    func testRightClickOnAGapOffersNothing() {
        let (bar, _) = bar(width: 900, names: ["Benutzer"])
        XCTAssertNil(bar.contextMenu(at: NSPoint(x: -50, y: 5)))
    }

    func testVeryNarrowBarShrinksFirstAndLast() {
        let (narrow, _) = bar(width: 150, names: ["Eine", "Sehr", "Lange Beschriftung des letzten Ordners"])
        XCTAssertEqual(narrow.visibleTitles.first, "Macintosh HD")
        XCTAssertEqual(narrow.visibleTitles.last, "Lange Beschriftung des letzten Ordners")
    }

    func testPlan() {
        let fits = PathSegments.plan(widths: [50, 50, 50], available: 300, separator: 10, ellipsis: 20)
        XCTAssertTrue(fits.hidden.isEmpty)
        let collapses = PathSegments.plan(widths: [50, 50, 50, 50, 50], available: 150, separator: 10, ellipsis: 20)
        XCTAssertEqual(collapses.hidden, 1..<4)
        let longName = PathSegments.plan(widths: [500, 500], available: 300, separator: 10, ellipsis: 20)
        XCTAssertTrue(longName.hidden.isEmpty)
        XCTAssertLessThanOrEqual(longName.widths.reduce(0, +) + 10, 300.5)
        let shortAndLong = PathSegments.plan(widths: [60, 500], available: 200, separator: 10, ellipsis: 20)
        XCTAssertEqual(shortAndLong.widths, [60, 130], "the short name stays whole")
        XCTAssertEqual(PathSegments.plan(widths: [], available: 100, separator: 10, ellipsis: 20).widths, [])
    }

    func testSegmentFolders() {
        func paths(_ path: String) -> [String] {
            PathSegments.folders(for: URL(fileURLWithPath: path, isDirectory: true)).map(\.path)
        }
        XCTAssertEqual(paths("/"), ["/"])
        XCTAssertEqual(paths("/Users/someone/Downloads"), ["/", "/Users", "/Users/someone", "/Users/someone/Downloads"])
        XCTAssertEqual(paths("/Volumes/Backup"), ["/Volumes/Backup"])
        XCTAssertEqual(paths("/Volumes/Backup/Fotos/2026"), ["/Volumes/Backup", "/Volumes/Backup/Fotos", "/Volumes/Backup/Fotos/2026"])
        XCTAssertEqual(paths("/Volumes"), ["/", "/Volumes"])
    }

    func testNamesComeFromTheBackground() {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var onMain = false
        }
        let seen = Seen()
        let names = DisplayNames(fetch: { url in
            seen.lock.lock()
            if Thread.isMainThread { seen.onMain = true }
            seen.lock.unlock()
            return "Name " + url.lastPathComponent
        })
        var resolved: [String]?
        let urls = [URL(fileURLWithPath: "/", isDirectory: true), URL(fileURLWithPath: "/Users", isDirectory: true)]
        let first = names.names(for: urls) { resolved = $0 }
        XCTAssertEqual(first, ["/", "Users"])
        waitUntil { resolved == ["Name /", "Name Users"] }
        seen.lock.lock()
        XCTAssertFalse(seen.onMain)
        seen.lock.unlock()
        XCTAssertEqual(names.names(for: urls) { _ in XCTFail("cached") }, ["Name /", "Name Users"])
    }

    func testNamesAreNotLookedUpTwiceWhileRunning() {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            let gate = DispatchSemaphore(value: 0)
        }
        let counter = Counter()
        let names = DisplayNames(fetch: { url in
            counter.lock.lock()
            counter.count += 1
            counter.lock.unlock()
            counter.gate.wait()
            return "N " + url.lastPathComponent
        })
        let urls = [URL(fileURLWithPath: "/Users", isDirectory: true)]
        var first: [String]?
        var second: [String]?
        _ = names.names(for: urls) { first = $0 }
        _ = names.names(for: urls) { second = $0 }
        // The first lookup has started (and is held at the gate) before anything is answered.
        waitUntil { counter.lock.lock(); defer { counter.lock.unlock() }; return counter.count >= 1 }
        counter.gate.signal()
        waitUntil { first != nil && second != nil }
        XCTAssertEqual(counter.count, 1)
        counter.lock.lock()
        counter.lock.unlock()
        // The next navigation looks again.
        _ = names.names(for: urls) { _ in }
        counter.gate.signal()
        waitUntil { counter.count == 2 }
    }

    func testAHungNameDoesNotHoldBackTheOthers() {
        final class Gate: @unchecked Sendable { let hold = DispatchSemaphore(value: 0) }
        let gate = Gate()
        let names = DisplayNames(fetch: { url in
            if url.lastPathComponent == "Hung" { _ = gate.hold.wait(timeout: .now() + 30) }
            return "N " + (url.path == "/" ? "root" : url.lastPathComponent)
        })
        let urls = ["/", "/Hung", "/Hung/Deeper"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        var seen: [[String]] = []
        _ = names.names(for: urls) { seen.append($0) }
        waitUntil { seen.last?.first == "N root" && seen.last?.last == "N Deeper" }
        XCTAssertEqual(seen.last?[1], "Hung", "the hung one keeps its plain name")
        gate.hold.signal()
        waitUntil { seen.last?[1] == "N Hung" }
    }

    func testColumnsHideArtFirstThenGroesse() {
        let minimums: [FinderchenKit.SortOrder.Key: CGFloat] = [.name: 100, .modified: 100, .size: 80, .kind: 90]
        XCTAssertEqual(ColumnFit.hidden(available: 400, minimums: minimums), [])
        XCTAssertEqual(ColumnFit.hidden(available: 369, minimums: minimums), [.kind])
        XCTAssertEqual(ColumnFit.hidden(available: 280, minimums: minimums), [.kind])
        XCTAssertEqual(ColumnFit.hidden(available: 279, minimums: minimums), [.kind, .size])
        XCTAssertEqual(ColumnFit.hidden(available: 10, minimums: minimums), [.kind, .size])
        // Sorted by "Art": that column stays and "Größe" goes first.
        XCTAssertEqual(ColumnFit.hidden(available: 369, minimums: minimums, sortedBy: .kind), [.size])
        XCTAssertEqual(ColumnFit.hidden(available: 290, minimums: minimums, sortedBy: .kind), [.size])
        XCTAssertEqual(ColumnFit.hidden(available: 289, minimums: minimums, sortedBy: .kind), [.size])
        XCTAssertEqual(ColumnFit.hidden(available: 10, minimums: minimums, sortedBy: .kind), [.size], "the sorted column never hides")
        XCTAssertEqual(ColumnFit.hidden(available: 369, minimums: minimums, sortedBy: .size), [.kind])
        XCTAssertEqual(ColumnFit.hidden(available: 10, minimums: minimums, sortedBy: .size), [.kind], "the sorted column never hides")
        XCTAssertEqual(ColumnFit.hidden(available: 10, minimums: minimums, sortedBy: .name), [.kind, .size])
        XCTAssertEqual(ColumnFit.available(contentWidth: 370, insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 16), spacing: 12), 328)
        // Real minimums: dates and sizes keep their full width at the smallest window.
        let narrow = ColumnFit.hidden(available: 370, minimums: ColumnFit.minimums)
        XCTAssertFalse(narrow.contains(.size))
        XCTAssertTrue(narrow.contains(.kind))
        XCTAssertTrue(ColumnFit.hidden(available: 1000, minimums: ColumnFit.minimums).isEmpty)
    }

    func testDoubleClickActionFollowsTheSystemSetting() {
        XCTAssertEqual(TitleBarGesture.doubleClick(for: "Maximize"), .zoom)
        XCTAssertEqual(TitleBarGesture.doubleClick(for: "Minimize"), .minimize)
        XCTAssertEqual(TitleBarGesture.doubleClick(for: "None"), .none)
        XCTAssertEqual(TitleBarGesture.doubleClick(for: nil), .zoom)
        XCTAssertEqual(TitleBarGesture.doubleClick(for: nil, legacyMinimize: true), .minimize)
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, clicks: Int = 1, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    /// Places in the path in window coordinates: the middle of every visible segment, of every gap
    /// between two of them, and of the free area.
    private func places(in bar: PathBar) -> (segments: [NSPoint], gaps: [NSPoint], free: NSPoint) {
        bar.window?.contentView?.layoutSubtreeIfNeeded()
        let area = bar.pathAreaForTests
        func point(_ x: CGFloat) -> NSPoint { area.convert(NSPoint(x: x, y: area.bounds.midY), to: nil) }
        let frames = area.subviews.filter { !$0.isHidden }.map(\.frame).sorted { $0.minX < $1.minX }
        return (frames.map { point($0.midX) }, area.separatorXs.map(point), point(area.freeArea.midX))
    }

    func testOnlyTheFreeAreaLightsUpAndExplainsItself() throws {
        let scratch = try Scratch()
        let deep = try scratch.folder("one/two")
        let window = BrowserWindowController(folder: deep, select: [], services: try testServices(scratch))
        window.waitForRows(of: deep)
        waitUntil { window.pathBar.visibleTitles.last == "two" }
        let host = try XCTUnwrap(window.window)
        host.setContentSize(NSSize(width: 1400, height: 500))
        let area = window.pathBar.pathAreaForTests
        let places = places(in: window.pathBar)
        XCTAssertGreaterThan(places.segments.count, 2)
        XCTAssertEqual(places.gaps.count, places.segments.count - 1)

        XCTAssertFalse(area.isHighlighted)
        area.mouseEntered(with: mouse(.mouseMoved, at: places.segments[0], in: host))
        XCTAssertFalse(area.isHighlighted)
        for point in places.segments + places.gaps {
            area.mouseMoved(with: mouse(.mouseMoved, at: places.free, in: host))
            XCTAssertTrue(area.isHighlighted)
            area.mouseMoved(with: mouse(.mouseMoved, at: point, in: host))
            XCTAssertFalse(area.isHighlighted, "at \(point)")
        }
        XCTAssertNil(area.toolTip, "a tooltip of the whole strip would also show over the segments")

        // Not left over when the path comes back after editing.
        area.mouseMoved(with: mouse(.mouseMoved, at: places.free, in: host))
        window.pathBar.beginEditing(text: "/")
        window.pathBar.cancelEditing()
        XCTAssertFalse(area.isHighlighted)
    }

    func testClickBetweenTheSegmentsDoesNotEdit() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = BrowserWindowController(folder: a, select: [], services: try testServices(scratch))
        window.waitForRows(of: a)
        let host = try XCTUnwrap(window.window)
        let gap = try XCTUnwrap(places(in: window.pathBar).gaps.first)
        NSApp.postEvent(mouse(.leftMouseUp, at: gap, in: host), atStart: false)
        window.pathBar.pathAreaForTests.mouseDown(with: mouse(.leftMouseDown, at: gap, in: host))
        // The single click is decided when its timer (the double click interval) has run or was cancelled.
        waitUntil { !window.pathBar.pathAreaGesture.hasPendingClickForTests }
        drainMainQueue()
        XCTAssertFalse(window.pathBar.isEditing)
    }

    func testDoubleClickOnFreeAreaIsATitleBarClickNotAnEdit() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = BrowserWindowController(folder: a, select: [], services: try testServices(scratch))
        window.waitForRows(of: a)
        let host = try XCTUnwrap(window.window)
        var doubleClicks = 0
        window.pathBar.pathAreaGesture.onDoubleClick = { _ in doubleClicks += 1 }
        let free = places(in: window.pathBar).free
        window.pathBar.pathAreaForTests.mouseDown(with: mouse(.leftMouseDown, at: free, clicks: 2, in: host))
        XCTAssertEqual(doubleClicks, 1)
        // The single click is decided when its timer (the double click interval) has run or was cancelled.
        waitUntil { !window.pathBar.pathAreaGesture.hasPendingClickForTests }
        drainMainQueue()
        XCTAssertFalse(window.pathBar.isEditing)
    }

    func testSingleClickOpensTheFieldAfterTheDoubleClickInterval() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = BrowserWindowController(folder: a, select: [], services: try testServices(scratch))
        window.waitForRows(of: a)
        let host = try XCTUnwrap(window.window)
        let free = places(in: window.pathBar).free
        NSApp.postEvent(mouse(.leftMouseUp, at: free, in: host), atStart: false)
        window.pathBar.pathAreaForTests.mouseDown(with: mouse(.leftMouseDown, at: free, in: host))
        XCTAssertFalse(window.pathBar.isEditing, "not before the double click interval has passed")
        waitUntil { window.pathBar.isEditing }
    }

    // MARK: - In a window

    func testClickOnSegmentOpensIt() throws {
        let scratch = try Scratch()
        let deep = try scratch.folder("one/two/three")
        let window = BrowserWindowController(folder: deep, select: [], services: try testServices(scratch))
        window.waitForRows(of: deep)
        let count = PathSegments.folders(for: deep).count
        waitUntil { window.pathBar.visibleTitles.last == "three" }
        window.pathBar.clickSegment(at: count - 3)
        let target = scratch.url.appendingPathComponent("one", isDirectory: true)
        window.waitForRows(of: target)
        XCTAssertEqual(window.model.rows.map(\.name), ["two"])
        window.pathBar.clickSegment(at: PathSegments.folders(for: target).count - 1)
        XCTAssertTrue(window.model.folder.isSamePlace(as: target))
    }

    func testPathBarGetsClicksInTheTitleBar() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = BrowserWindowController(folder: a, select: [], services: try testServices(scratch))
        window.waitForRows(of: a)
        let host = try XCTUnwrap(window.window)
        host.setContentSize(NSSize(width: 960, height: 600))
        host.contentView?.layoutSubtreeIfNeeded()
        let frameView = try XCTUnwrap(host.contentView?.superview)
        let bar = window.pathBar
        XCTAssertGreaterThan(bar.bounds.height, 30)
        for x in [bar.bounds.maxX - 30, bar.bounds.midX] {
            let point = bar.convert(NSPoint(x: x, y: bar.bounds.midY), to: nil)
            let hit = frameView.hitTest(point)
            XCTAssertNotNil(hit)
            XCTAssertTrue(hit?.isDescendant(of: bar) ?? false, "hit \(String(describing: hit)) at x \(x)")
        }
        XCTAssertFalse(bar.mouseDownCanMoveWindow)
        // The bar sits level with the window buttons.
        let zoom = try XCTUnwrap(host.standardWindowButton(.zoomButton))
        let buttonMid = bar.convert(zoom.convert(NSPoint(x: 0, y: zoom.bounds.midY), to: nil), from: nil).y
        XCTAssertEqual(buttonMid, bar.bounds.midY, accuracy: 2)
    }

    func testPathEntry() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        try scratch.file("a/here.txt")
        try scratch.file("b/note.txt")
        let window = BrowserWindowController(folder: a, select: [], services: try testServices(scratch))
        window.waitForRows(of: a)

        window.enterPath(nil)
        XCTAssertTrue(window.pathBar.isEditing)
        XCTAssertEqual(window.pathBar.text, a.path)

        // A file opens its folder and selects the file.
        window.pathBar.text = b.appendingPathComponent("note.txt").path
        window.pathBar.submit()
        window.waitForRows(of: b)
        waitUntil { window.list.selectedItems.map(\.name) == ["note.txt"] }
        XCTAssertFalse(window.pathBar.isEditing)

        // Nonsense keeps the field open and says so.
        window.enterPath(nil)
        window.pathBar.text = "no/such/place"
        window.pathBar.submit()
        waitUntil { window.pathBar.errorText != nil }
        XCTAssertEqual(window.pathBar.errorText, "Ordner nicht gefunden")
        XCTAssertTrue(window.pathBar.isEditing)
        XCTAssertTrue(window.model.folder.isSamePlace(as: b))

        // Esc closes it.
        window.pathBar.cancelEditing()
        XCTAssertFalse(window.pathBar.isEditing)
        XCTAssertNil(window.pathBar.errorText)
    }

    func testShortcutsOfTheListStandDownWhileThePathIsEdited() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        try scratch.folder("a/inner")
        let window = BrowserWindowController(folder: a, select: ["inner"], services: try testServices(scratch))
        window.waitForRows(of: a)
        waitUntil { window.list.selectedItems.map(\.name) == ["inner"] }
        let open = NSMenuItem(title: "", action: #selector(BrowserActions.openSelection(_:)), keyEquivalent: "")
        let enclosing = NSMenuItem(title: "", action: #selector(BrowserActions.goToEnclosingFolder(_:)), keyEquivalent: "")
        XCTAssertTrue(window.validateMenuItem(open))
        XCTAssertTrue(window.validateMenuItem(enclosing))

        // In the field Command+Down and Command+Up move the cursor; the list must not react.
        window.enterPath(nil)
        XCTAssertTrue(window.pathBar.isEditing)
        XCTAssertFalse(window.validateMenuItem(open))
        XCTAssertFalse(window.validateMenuItem(enclosing))

        // Command+A, C, X and V belong to the field editor: it comes first in the chain and answers them. The window
        // answers copy, cut and paste for the files, but refuses them while a text is edited.
        XCTAssertFalse(window.responds(to: #selector(NSText.selectAll(_:))))
        for selector in [#selector(NSText.selectAll(_:)), #selector(NSText.copy(_:)), #selector(NSText.cut(_:)), #selector(NSText.paste(_:))] {
            XCTAssertTrue(window.window?.firstResponder?.responds(to: selector) == true)
        }
        for selector in [#selector(NSText.copy(_:)), #selector(NSText.cut(_:)), #selector(NSText.paste(_:))] {
            XCTAssertFalse(window.validateMenuItem(NSMenuItem(title: "", action: selector, keyEquivalent: "")))
        }

        window.pathBar.cancelEditing()
        XCTAssertTrue(window.validateMenuItem(open))
        XCTAssertTrue(window.validateMenuItem(enclosing))
    }

    func testFolderEntryNavigatesAndLateAnswerAfterEscIsIgnored() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let b = try scratch.folder("b")
        let window = BrowserWindowController(folder: a, select: [], services: try testServices(scratch))
        window.waitForRows(of: a)
        window.enterPath(nil)
        window.pathBar.text = b.path
        window.pathBar.submit()
        window.pathBar.cancelEditing()
        // The answer of the lookup comes back after Esc; wait for it, then see that it changed nothing.
        waitUntil { window.pathAnswersForTests == 1 }
        XCTAssertTrue(window.model.requestedFolder.isSamePlace(as: a))

        window.enterPath(nil)
        window.pathBar.text = b.path
        window.pathBar.submit()
        window.waitForRows(of: b)
        XCTAssertFalse(window.pathBar.isEditing)
    }

    func testEnterAndEscapeCommandsOfTheField() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = BrowserWindowController(folder: a, select: [], services: try testServices(scratch))
        window.waitForRows(of: a)
        var submitted: [String] = []
        window.pathBar.onSubmit = { submitted.append($0) }
        window.enterPath(nil)
        let field = NSTextField()
        let editor = NSTextView()
        XCTAssertTrue(window.pathBar.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(submitted, [a.path])
        XCTAssertTrue(window.pathBar.isEditing)
        XCTAssertTrue(window.pathBar.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(window.pathBar.isEditing)
        XCTAssertFalse(window.pathBar.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))))
    }

    func testLosingFocusClosesTheField() throws {
        let scratch = try Scratch()
        let a = try scratch.folder("a")
        let window = BrowserWindowController(folder: a, select: [], services: try testServices(scratch))
        window.waitForRows(of: a)
        window.enterPath(nil)
        window.pathBar.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        XCTAssertFalse(window.pathBar.isEditing)
    }
}
