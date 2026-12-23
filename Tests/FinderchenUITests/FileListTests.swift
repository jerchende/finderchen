import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

func file(_ name: String, size: Int64? = 1000, modified: TimeInterval = 1_700_000_000, hidden: Bool = false) -> FileItem {
    FileItem(
        name: name, displayName: name, kind: .file, isSymlink: false, isHidden: hidden,
        size: size, modified: Date(timeIntervalSince1970: modified), fileID: UInt64(abs(name.hashValue % 1_000_000)))
}

func folder(_ name: String) -> FileItem {
    FileItem(
        name: name, displayName: name, kind: .folder, isSymlink: false, isHidden: false,
        size: nil, modified: Date(timeIntervalSince1970: 1_700_000_000), fileID: UInt64(abs(name.hashValue % 1_000_000)))
}

final class Content: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [FileItem]
    private var failure: ReadError?
    init(_ items: [FileItem], failure: ReadError? = nil) { self.items = items; self.failure = failure }

    var value: [FileItem] {
        get { lock.lock(); defer { lock.unlock() }; return items }
        set { lock.lock(); items = newValue; lock.unlock() }
    }

    func read() throws -> [FileItem] {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
        return items
    }
}

final class NoWatcher: FolderWatching, @unchecked Sendable {
    func stop() {}
}

/// A list in a window that is never shown.
@MainActor
final class Harness {
    let content: Content
    let model: FolderModel
    let list: FileListController
    let window: NSWindow
    var opened: [([FileItem], Bool)] = []
    var previews: [[FileItem]] = []
    var sorts: [FinderchenKit.SortOrder.Key] = []

    init(_ items: [FileItem], failure: ReadError? = nil, size: NSSize = NSSize(width: 1000, height: 640)) {
        _ = NSApplication.shared
        // These tests send keys but make no throwaway folder: the sound check starts here too.
        SoundGuard.install()
        content = Content(items, failure: failure)
        let content = content
        model = FolderModel(reader: { _ in try content.read() }, loadingDelay: 1, makeWatcher: { _, _ in NoWatcher() })
        list = FileListController(model: model)
        // The app's window class: a key nobody takes sounds through `Sound`, which tests silence and count.
        window = BrowserWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = list.view
        list.view.frame = NSRect(origin: .zero, size: size)
        list.onOpen = { [unowned self] in opened.append(($0, $1)) }
        list.onPreview = { [unowned self] in previews.append($0) }
        list.onSort = { [unowned self] in sorts.append($0) }
        window.makeFirstResponder(list.table)
    }

    func open(waitingFor count: Int? = nil, file: StaticString = #filePath, line: UInt = #line) {
        model.open(URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
        wait(file: file, line: line) { self.model.state != .loading && (count.map { self.model.rows.count == $0 } ?? true) && self.model.requestedFolder == self.model.folder }
        list.view.layoutSubtreeIfNeeded()
    }

    func wait(file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    var names: [String] { list.table.numberOfRows == 0 ? [] : (0..<list.table.numberOfRows).compactMap { name(at: $0) } }

    func name(at row: Int) -> String? {
        (list.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NameCellView)?.text
    }

    var selectedNames: [String] { list.selectedItems.map(\.name) }

    func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        list.table.keyDown(with: event)
    }

    func type(_ text: String) {
        for character in text { key(String(character), code: Harness.codes[character] ?? 0) }
    }

    func arrowDown() { key(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125) }
    func arrowUp() { key(String(UnicodeScalar(NSUpArrowFunctionKey)!), code: 126) }
    func space() { key(" ", code: 49) }
    func backspace() { key("\u{7F}", code: 51) }
    func escape() { key("\u{1B}", code: 53) }
    func returnKey() { key("\r", code: 36) }

    static let codes: [Character: UInt16] = ["r": 15, "e": 14, "c": 8, "h": 4, "x": 7, "b": 11, "a": 0, "n": 45, "u": 32, "g": 5]
}

@MainActor
final class FileListTests: XCTestCase {
    private func sample() -> [FileItem] {
        [file("Rechnung 1.pdf"), file("Rechnung 2.pdf"), file("Reise.txt"), file("Bericht.txt"), file("Foto.png")]
    }

    private func sidewaysScroller(of h: Harness) -> (enabled: Bool, visible: Bool) {
        let scroll = h.list.view.subviews.compactMap { $0 as? NSScrollView }.first!
        h.list.view.layoutSubtreeIfNeeded()
        return (scroll.hasHorizontalScroller, scroll.hasHorizontalScroller && scroll.horizontalScroller?.isHidden == false)
    }

    func testSidewaysScrollerAppearsOnlyWhenTheColumnsDoNotFit() {
        let wide = Harness(sample(), size: NSSize(width: 1000, height: 640))
        wide.open(waitingFor: 5)
        XCTAssertTrue(sidewaysScroller(of: wide).enabled)
        XCTAssertFalse(sidewaysScroller(of: wide).visible, "everything fits")

        // Sorted by size, the size column cannot hide; with the name it does not fit.
        let narrow = Harness(sample(), size: NSSize(width: 130, height: 640))
        narrow.model.sort = SortOrder(key: .size, ascending: false)
        narrow.open(waitingFor: 5)
        narrow.list.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(sidewaysScroller(of: narrow).enabled)
        XCTAssertTrue(sidewaysScroller(of: narrow).visible, "columns stay reachable")
    }

    func testStatusBarMessagesAreAnnouncedToVoiceOver() {
        let bar = StatusBar(frame: NSRect(x: 0, y: 0, width: 400, height: StatusBar.height))
        var announced: [String] = []
        bar.announce = { announced.append($0) }
        bar.showMessage("Backup ausgeworfen.")
        XCTAssertEqual(announced, ["Backup ausgeworfen."])
        bar.showMessage("Zweite Meldung")
        XCTAssertEqual(announced, ["Backup ausgeworfen.", "Zweite Meldung"])
        // Clearing is silent, and so is a count that changes.
        bar.clearMessage()
        bar.update(filter: "", shown: 3, total: 3, selected: 1)
        XCTAssertEqual(announced.count, 2)
    }

    func testTheStandardAnnouncementHasMediumPriority() {
        let info = StatusBar.announcement("Hallo")
        XCTAssertEqual(info[.announcement] as? String, "Hallo")
        XCTAssertEqual(info[.priority] as? Int, NSAccessibilityPriorityLevel.medium.rawValue)
    }

    func testTypingFilters() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.type("rech")
        XCTAssertEqual(h.model.filter, "rech")
        XCTAssertEqual(h.names, ["Rechnung 1.pdf", "Rechnung 2.pdf"])
        XCTAssertEqual(h.selectedNames, ["Rechnung 1.pdf"])
        h.backspace()
        XCTAssertEqual(h.model.filter, "rec")
        h.escape()
        XCTAssertEqual(h.model.filter, "")
        XCTAssertEqual(h.names.count, 5)
    }

    /// Making rows again for every typed character costs more than the filter itself.
    func testTypingKeepsTheRowViewsAndRefillsThem() {
        let items: [FileItem] = (0..<200).map { index in
            let name = index % 3 == 0 ? "xb \(index).data" : "z \(index).data"
            return file(name, size: Int64(index) * 1000)
        }
        let h = Harness(items)
        h.open(waitingFor: 200)
        let table = h.list.table
        func rowView(_ row: Int) -> FileRowView? { table.rowView(atRow: row, makeIfNecessary: false) as? FileRowView }
        func checkShownRows(line: UInt = #line) {
            h.list.view.layoutSubtreeIfNeeded()
            var shown = 0
            table.enumerateAvailableRowViews { view, row in
                shown += 1
                let item = h.list.items[row]
                XCTAssertEqual((view as? FileRowView)?.item, item, line: line)
                XCTAssertEqual((table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NameCellView)?.text, item.name, line: line)
                XCTAssertEqual(
                    (table.view(atColumn: 2, row: row, makeIfNecessary: false) as? TextCellView)?.text,
                    Formatters.size(item.size), line: line)
            }
            XCTAssertGreaterThan(shown, 10, line: line)
        }
        checkShownRows()
        let before = (0..<10).map { rowView($0) }
        XCTAssertFalse(before.contains { $0 == nil })

        h.type("x")
        checkShownRows()
        XCTAssertEqual(table.numberOfRows, 67)
        for row in 0..<10 { XCTAssertTrue(rowView(row) === before[row], "row \(row) was made again") }

        h.escape()
        checkShownRows()
        XCTAssertEqual(table.numberOfRows, 200)
        for row in 0..<10 { XCTAssertTrue(rowView(row) === before[row], "row \(row) was made again") }
    }

    /// Columns hidden while typing must not come back with the content of other rows.
    func testColumnsHiddenWhileTypingReturnWithTheRightContent() {
        let items: [FileItem] = (0..<60).map { index in
            file(index % 3 == 0 ? "xb \(index).data" : "a \(index).data", size: Int64(index) * 1000)
        }
        let h = Harness(items)
        h.open(waitingFor: 60)
        let table = h.list.table
        func resize(_ width: CGFloat) {
            h.window.setContentSize(NSSize(width: width, height: 640))
            h.list.view.layoutSubtreeIfNeeded()
        }
        resize(300)
        XCTAssertTrue(table.tableColumns[2].isHidden)
        h.type("x")
        h.list.view.layoutSubtreeIfNeeded()
        resize(1000)
        XCTAssertFalse(table.tableColumns[2].isHidden)
        for row in 0..<10 {
            let cell = table.view(atColumn: 2, row: row, makeIfNecessary: true) as? TextCellView
            XCTAssertEqual(cell?.text, Formatters.size(h.list.items[row].size))
        }
    }

    func testBackspaceOnEmptyFilterDoesNothing() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.backspace()
        XCTAssertEqual(h.model.filter, "")
        XCTAssertEqual(h.names.count, 5)
    }

    func testUmlautsAndOptionCharactersFilter() {
        let h = Harness([file("Bär.txt"), file("Bar.txt"), file("Pipe|x.txt")])
        h.open(waitingFor: 3)
        h.key("ä", code: 0)
        XCTAssertEqual(h.model.filter, "ä")
        h.escape()
        h.key("|", code: 26, modifiers: .option)
        XCTAssertEqual(h.model.filter, "|")
        XCTAssertEqual(h.names, ["Pipe|x.txt"])
    }

    func testCommandKeysDoNotType() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        // Without the menu, nobody takes them: one beep each through the app's sound seam, counted, not heard.
        let beeps = ExpectedBeeps(self)
        h.key("c", code: 8, modifiers: .command)
        h.key("a", code: 0, modifiers: .control)
        XCTAssertEqual(h.model.filter, "")
        XCTAssertEqual(beeps.count, 2)
    }

    func testSpace() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.type("rechnung")
        h.space()
        XCTAssertEqual(h.model.filter, "rechnung ")
        XCTAssertTrue(h.previews.isEmpty)
        h.arrowDown()
        XCTAssertEqual(h.selectedNames.count, 1)
        h.space()
        XCTAssertEqual(h.previews.count, 1)
        XCTAssertEqual(h.previews.first?.map(\.name), h.selectedNames)
        XCTAssertEqual(h.model.filter, "rechnung ")
    }

    func testSpaceAfterEscAndClickIsPreview() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.type("r")
        h.escape()
        h.list.table.selectRowIndexes([1], byExtendingSelection: false)
        h.space()
        XCTAssertEqual(h.previews.count, 1)
        h.type("e")
        h.list.table.onMouseDown?(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        h.space()
        XCTAssertEqual(h.previews.count, 2)
        XCTAssertEqual(h.model.filter, "e")
    }

    func testSpaceWithoutSelectionDoesNothing() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.list.table.deselectAll(nil)
        h.space()
        XCTAssertTrue(h.previews.isEmpty)
        XCTAssertEqual(h.model.filter, "")
    }

    func testArrowsMoveSelectionAndWriteModel() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.arrowDown()
        XCTAssertEqual(h.selectedNames, [h.names[0]])
        h.arrowDown()
        XCTAssertEqual(h.selectedNames, [h.names[1]])
        XCTAssertEqual(h.model.selection, [h.names[1]])
        h.arrowUp()
        XCTAssertEqual(h.model.selection, [h.names[0]])
    }

    func testHomeEndAndSelectAll() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.key("\u{F72B}", code: 119)
        XCTAssertEqual(h.selectedNames, [h.names[4]])
        h.key("\u{F729}", code: 115)
        XCTAssertEqual(h.selectedNames, [h.names[0]])
        h.list.table.selectAll(nil)
        XCTAssertEqual(h.model.selection.count, 5)
    }

    func testReturnAndDoubleClickOpen() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.list.table.selectRowIndexes([1, 2], byExtendingSelection: false)
        h.returnKey()
        XCTAssertEqual(h.opened.count, 1)
        XCTAssertEqual(h.opened[0].0.map(\.name), [h.names[1], h.names[2]])
        XCTAssertFalse(h.opened[0].1)
        h.key("\u{3}", code: 76)
        XCTAssertEqual(h.opened.count, 2)
        // A double click on a selected row opens the selection, on another row only that row.
        h.list.openClicked(row: 2, newWindow: false)
        XCTAssertEqual(h.opened[2].0.count, 2)
        h.list.openClicked(row: 4, newWindow: false)
        XCTAssertEqual(h.opened[3].0.map(\.name), [h.names[4]])
        h.list.openClicked(row: -1, newWindow: false)
        XCTAssertEqual(h.opened.count, 4)
    }

    func testDoubleClickTargetsRule() {
        let rule = FileListController.doubleClickTargets
        XCTAssertEqual(rule("b", ["a", "b", "c"]), ["a", "b", "c"])
        XCTAssertEqual(rule("z", ["a", "b", "c"]), ["z"])
        XCTAssertEqual(rule("z", []), ["z"])
        XCTAssertEqual(rule(nil, ["a", "b"]), [])
    }

    func testCommandDoubleClickOpensClickedRowWithPreviousSelection() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        // Command clicking a selected row removed it from the selection; the old one counts.
        h.list.table.selectRowIndexes([0, 1], byExtendingSelection: false)
        let start = h.list.captureClick(row: 1)
        h.list.table.deselectRow(1)
        h.list.openClicked(start, newWindow: true)
        XCTAssertEqual(h.opened[0].0.map(\.name), [h.names[0], h.names[1]])
        XCTAssertTrue(h.opened[0].1)
        h.list.table.deselectAll(nil)
        h.list.openClicked(row: 3, newWindow: true)
        XCTAssertEqual(h.opened[1].0.map(\.name), [h.names[3]])
    }

    func testDoubleClickOpensTheFileClickedFirstAfterAReload() {
        let many = (0..<50).map { file(String(format: "datei %02d.txt", $0)) }
        let h = Harness(many)
        h.open(waitingFor: 50)
        let start = h.list.captureClick(row: 10)
        h.content.value = [file("aaa neu.txt")] + many
        h.model.reload()
        h.wait { h.model.rows.count == 51 }
        h.list.openClicked(start, newWindow: false)
        XCTAssertEqual(h.opened.map { $0.0.map(\.name) }, [["datei 10.txt"]])
        // The clicked file is gone: nothing opens.
        h.content.value = many.filter { $0.name != "datei 10.txt" }
        h.model.reload()
        h.wait { h.model.rows.count == 49 }
        h.list.openClicked(start, newWindow: false)
        XCTAssertEqual(h.opened.count, 1)
        // Another folder is shown: nothing opens.
        let again = h.list.captureClick(row: 3)
        h.model.open(URL(fileURLWithPath: "/"))
        h.wait { h.model.folder.path == "/" }
        h.list.openClicked(again, newWindow: false)
        XCTAssertEqual(h.opened.count, 1)
    }

    /// Presses the mouse in a row of the list, as the table reports it.
    private func press(_ h: Harness, row: Int, count: Int, at time: TimeInterval) {
        let rect = h.list.table.rect(ofRow: row)
        let point = h.list.table.convert(NSPoint(x: 20, y: rect.midY), to: nil)
        h.list.table.onMouseDown?(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: time, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: count, pressure: 1)!)
    }

    func testADoubleClickOpensItsFileOnce() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        press(h, row: 3, count: 1, at: 100)
        press(h, row: 3, count: 2, at: 100.1)
        h.list.openDoubleClicked(newWindow: false)
        XCTAssertEqual(h.opened.map { $0.0.map(\.name) }, [[h.names[3]]])
        // A double click on a header sends the same action without a click in the list.
        h.list.openDoubleClicked(newWindow: false)
        XCTAssertEqual(h.opened.count, 1)
        // The third click of a triple click opens nothing more.
        press(h, row: 3, count: 3, at: 100.2)
        h.list.openDoubleClicked(newWindow: false)
        XCTAssertEqual(h.opened.count, 1)
    }

    func testADoubleClickOnAHeaderDoesNotOpenTheFileClickedBefore() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        press(h, row: 3, count: 1, at: 100)
        h.list.table.sendAction(h.list.table.doubleAction, to: h.list.table.target)
        h.list.openDoubleClicked(newWindow: false)
        XCTAssertEqual(h.opened.count, 0)
    }

    func testASecondClickAfterAMenuOrALongTimeOpensNothing() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        press(h, row: 3, count: 1, at: 100)
        _ = h.list.table.menuProvider?(3)
        press(h, row: 1, count: 2, at: 100.1)
        h.list.openDoubleClicked(newWindow: false)
        XCTAssertEqual(h.opened.count, 0)
        // The first click of this pair went to another view.
        press(h, row: 3, count: 1, at: 200)
        press(h, row: 1, count: 2, at: 200 + 3 * NSEvent.doubleClickInterval)
        h.list.openDoubleClicked(newWindow: false)
        XCTAssertEqual(h.opened.count, 0)
    }

    func testStateChangeAppliesModelSelection() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.list.table.deselectAll(nil)
        h.model.selection = [h.names[2]]
        h.list.modelChanged(.state)
        XCTAssertEqual(h.selectedNames, [h.names[2]])
    }

    func testCommandDoubleClickOpensNewWindow() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.list.openClicked(row: 0, newWindow: true)
        XCTAssertEqual(h.opened.count, 1)
        XCTAssertTrue(h.opened[0].1)
    }

    func testReturnWithoutSelectionDoesNothing() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        h.list.table.deselectAll(nil)
        h.returnKey()
        XCTAssertTrue(h.opened.isEmpty)
    }

    func testHeaderClickSorts() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        let table = h.list.table
        let sizeColumn = table.tableColumns[2]
        h.list.tableView(table, didClick: sizeColumn)
        XCTAssertEqual(h.sorts, [.size])
        // The list does not change the order itself.
        XCTAssertEqual(h.model.sort, .byName)
        XCTAssertNotNil(table.indicatorImage(in: table.tableColumns[0]))
        XCTAssertNil(table.indicatorImage(in: sizeColumn))
        h.model.sort = FinderchenKit.SortOrder(key: .size, ascending: false)
        h.list.refreshSortIndicator()
        XCTAssertNil(table.indicatorImage(in: table.tableColumns[0]))
        XCTAssertEqual(table.indicatorImage(in: sizeColumn)?.name(), "NSDescendingSortIndicator")
        h.model.sort = FinderchenKit.SortOrder(key: .size, ascending: true)
        h.list.refreshSortIndicator()
        XCTAssertEqual(table.indicatorImage(in: sizeColumn)?.name(), "NSAscendingSortIndicator")
    }

    func testReloadKeepsScrollAndSelection() {
        let many = (0..<1000).map { file(String(format: "datei %04d.txt", $0)) }
        let h = Harness(many)
        h.open(waitingFor: 1000)
        h.list.scrollY = 5000 + 10
        let top = h.list.table.row(at: NSPoint(x: 1, y: h.list.scrollY))
        let topName = many[top].name
        let offset = h.list.scrollY - Double(h.list.table.rect(ofRow: top).minY)
        h.list.table.selectRowIndexes([top + 3], byExtendingSelection: false)
        let selected = h.selectedNames
        XCTAssertEqual(selected.count, 1)

        h.content.value = [file("aaa neu.txt")] + many
        h.model.reload()
        h.wait { h.model.rows.count == 1001 }
        let newTop = h.list.table.row(at: NSPoint(x: 1, y: h.list.scrollY))
        XCTAssertEqual(h.model.rows[newTop].name, topName)
        XCTAssertEqual(h.list.scrollY - Double(h.list.table.rect(ofRow: newTop).minY), offset, accuracy: 0.5)
        XCTAssertEqual(h.selectedNames, selected)
        XCTAssertTrue(h.window.firstResponder === h.list.table)
    }

    /// 1000 rows, the one named `selected` chosen and scrolled out of sight.
    private func scrolledAway(from selected: String) -> (h: Harness, many: [FileItem]) {
        let many = (0..<1000).map { file(String(format: "datei %04d.txt", $0), size: Int64($0)) }
        let h = Harness(many)
        h.open(waitingFor: 1000)
        h.list.table.selectRowIndexes([many.firstIndex { $0.name == selected }!], byExtendingSelection: false)
        h.list.scrollY = 5000 + 10
        XCTAssertFalse(isInSight(selected, h), "scrolled away")
        return (h, many)
    }

    private func isInSight(_ name: String, _ h: Harness) -> Bool {
        guard let row = h.list.items.firstIndex(where: { $0.name == name }) else { return false }
        return h.list.table.rows(in: h.list.table.visibleRect).contains(row)
    }

    /// Rows that come or go move neither what is in sight nor the selection, wherever the chosen row is.
    func testRowsThatComeOrGoDoNotScrollToASelectionOutOfSight() {
        let (h, many) = scrolledAway(from: "datei 0002.txt")
        let top = h.list.table.row(at: NSPoint(x: 1, y: h.list.scrollY))
        let offset = h.list.scrollY - Double(h.list.table.rect(ofRow: top).minY)
        func expectTheSamePlace(_ what: String, line: UInt = #line) {
            let now = h.list.table.row(at: NSPoint(x: 1, y: h.list.scrollY))
            XCTAssertEqual(h.model.rows[now].name, many[top].name, what, line: line)
            XCTAssertEqual(h.list.scrollY - Double(h.list.table.rect(ofRow: now).minY), offset, accuracy: 0.5, what, line: line)
        }
        for count in 1...3 {
            h.content.value = (0..<count).map { file("aaa \($0).txt") } + many
            h.model.reload()
            h.wait { h.model.rows.count == 1000 + count }
            expectTheSamePlace("\(count) rows above")
            XCTAssertEqual(h.selectedNames, ["datei 0002.txt"])
        }
        // One of two chosen rows goes.
        h.list.table.selectRowIndexes([5, 700], byExtendingSelection: false)
        h.list.scrollY = h.list.table.rect(ofRow: top + 3).minY + offset
        h.content.value = many.filter { $0.name != "datei 0002.txt" }
        h.model.reload()
        h.wait { h.model.rows.count == 999 }
        expectTheSamePlace("a chosen row went")
        XCTAssertEqual(h.selectedNames, ["datei 0697.txt"])
    }

    private func isWhollyInSight(_ name: String, _ h: Harness) -> Bool {
        guard let row = h.list.items.firstIndex(where: { $0.name == name }) else { return false }
        let rect = h.list.table.rect(ofRow: row)
        return Double(rect.minY) >= h.list.scrollY - 0.5 && Double(rect.maxY) <= h.list.scrollY + rowsHeight(h) + 0.5
    }

    /// The height of the part of the list that shows rows.
    private func rowsHeight(_ h: Harness) -> Double {
        guard let clip = h.list.table.enclosingScrollView?.contentView else { return 0 }
        return Double(clip.bounds.height - clip.contentInsets.top - clip.contentInsets.bottom)
    }

    /// Hits that stream in above a chosen row at the top of the list do not push it out of sight.
    func testAChosenRowInSightStaysInSight() {
        let many = (0..<100).map { file(String(format: "datei %04d.txt", $0)) }
        let h = Harness(many)
        h.open(waitingFor: 100)
        h.list.table.selectRowIndexes([0], byExtendingSelection: false)
        for count in stride(from: 5, through: 60, by: 5) {
            h.content.value = (0..<count).map { file(String(format: "aaa %04d.txt", $0)) } + many
            h.model.reload()
            h.wait { h.model.rows.count == 100 + count }
            XCTAssertTrue(isWhollyInSight("datei 0000.txt", h), "\(count) rows above")
            XCTAssertEqual(h.selectedNames, ["datei 0000.txt"])
            if count == 5 { XCTAssertEqual(h.list.scrollY, 0, accuracy: 0.5, "it is in sight without scrolling") }
        }
    }

    /// Of several chosen rows the first one in sight stays there; one above does not pull the list back.
    func testOfSeveralChosenRowsTheFirstInSightStays() {
        let (h, many) = scrolledAway(from: "datei 0002.txt")
        let top = h.list.table.row(at: NSPoint(x: 1, y: h.list.scrollY))
        let chosen = many[top + 4].name
        h.list.table.selectRowIndexes([2, top + 4], byExtendingSelection: false)
        let stem = many[top + 2].name.dropLast(4)
        h.content.value = many + (0..<100).map { file("\(stem) \($0).txt") }
        h.model.reload()
        h.wait { h.model.rows.count == 1100 }
        XCTAssertTrue(isWhollyInSight(chosen, h))
        XCTAssertFalse(isInSight("datei 0002.txt", h))
        XCTAssertEqual(h.selectedNames, ["datei 0002.txt", chosen])
    }

    /// A chosen row that is cut off at the edge of the list is no reason to move it.
    func testAChosenRowPartlyInSightDoesNotMoveTheList() {
        let (h, many) = scrolledAway(from: "datei 0002.txt")
        let table = h.list.table
        for atTheTop in [true, false] {
            h.content.value = many
            h.model.reload()
            h.wait { h.model.rows.count == 1000 }
            let row = 300
            h.list.scrollY = Double(table.rect(ofRow: row).midY) - (atTheTop ? 0 : rowsHeight(h))
            table.selectRowIndexes([row], byExtendingSelection: false)
            let before = h.list.scrollY
            for count in 1...3 {
                h.content.value = (0..<count).map { file("aaa \($0).txt") } + many
                h.model.reload()
                h.wait { h.model.rows.count == 1000 + count }
                XCTAssertEqual(
                    h.list.scrollY, before + Double(count) * ListMetrics.rowHeight, accuracy: 0.5, "top: \(atTheTop), \(count)")
            }
        }
    }

    /// What the user asks for still brings the chosen row into sight.
    func testAReasonStillScrollsToTheSelection() {
        // Another order.
        let sorted = scrolledAway(from: "datei 0002.txt").h
        sorted.model.sort = FinderchenKit.SortOrder(key: .size, ascending: false)
        sorted.wait { sorted.model.rows.first?.name == "datei 0999.txt" }
        XCTAssertTrue(isInSight("datei 0002.txt", sorted), "sorted")

        // A filter begins and ends.
        let filtered = scrolledAway(from: "datei 0002.txt").h
        filtered.type("e")
        XCTAssertEqual(filtered.selectedNames, ["datei 0000.txt"])
        XCTAssertTrue(isInSight("datei 0000.txt", filtered), "the first match")
        filtered.list.clearFilter()
        filtered.content.value = filtered.content.value + [file("rest 1.txt"), file("rest 2.txt")]
        filtered.model.reload()
        filtered.wait { filtered.model.rows.count == 1002 }
        filtered.type("re")
        filtered.list.table.selectRowIndexes([1], byExtendingSelection: false)
        filtered.list.clearFilter()
        XCTAssertEqual(filtered.selectedNames, ["rest 2.txt"])
        XCTAssertTrue(isInSight("rest 2.txt", filtered), "the filter is gone")

        // What an operation placed, renamed or brought back.
        let (placed, many) = scrolledAway(from: "datei 0002.txt")
        placed.model.select(whenShown: ["zzz.txt"])
        placed.content.value = many + [file("zzz.txt")]
        placed.model.reload()
        placed.wait { placed.model.rows.count == 1001 }
        XCTAssertEqual(placed.selectedNames, ["zzz.txt"])
        XCTAssertTrue(isInSight("zzz.txt", placed), "newly selected")
    }

    /// A click on a header that leaves the rows as they are is no reason to scroll later, when rows come.
    func testAnOrderThatChangesNothingDoesNotScrollLater() {
        let (h, many) = scrolledAway(from: "datei 0002.txt")
        h.model.sort = FinderchenKit.SortOrder(key: .kind, ascending: true)
        h.content.value = [file("aaa neu.txt")] + many
        h.model.reload()
        h.wait { h.model.rows.count == 1001 }
        XCTAssertEqual(h.model.rows.map(\.name).prefix(2), ["aaa neu.txt", "datei 0000.txt"])
        XCTAssertFalse(isInSight("datei 0002.txt", h))
        XCTAssertEqual(h.selectedNames, ["datei 0002.txt"])
    }

    func testReplacedScrollsToTopAndScrollYCanBeRestored() {
        let many = (0..<1000).map { file(String(format: "datei %04d.txt", $0)) }
        let h = Harness(many)
        h.open(waitingFor: 1000)
        h.list.scrollY = 3000
        h.open(waitingFor: 1000)
        XCTAssertEqual(h.list.scrollY, 3000, accuracy: 0.5, "same folder keeps its position")
        h.model.open(URL(fileURLWithPath: "/"))
        h.wait { h.model.folder.path == "/" }
        XCTAssertEqual(h.list.scrollY, 0, accuracy: 0.5)
        h.list.scrollY = 1200
        XCTAssertEqual(h.list.scrollY, 1200, accuracy: 0.5)
    }

    func testFormatters() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        func date(_ d: Int, _ m: Int, _ y: Int, _ hh: Int, _ mm: Int) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hh, minute: mm))!
        }
        let now = date(16, 12, 2026, 18, 0)
        XCTAssertEqual(Formatters.date(date(16, 12, 2026, 17, 8), now: now), "Heute, 17:08")
        XCTAssertEqual(Formatters.date(date(15, 12, 2026, 14, 30), now: now), "Gestern, 14:30")
        XCTAssertEqual(Formatters.date(date(14, 12, 2026, 22, 27), now: now), "14.12.26, 22:27")
        XCTAssertEqual(Formatters.date(date(1, 1, 2026, 0, 5), now: now), "01.01.26, 00:05")
        XCTAssertEqual(Formatters.date(.distantPast, now: now), "–")
        XCTAssertEqual(Formatters.size(182_000), "182 KB")
        XCTAssertEqual(Formatters.size(nil), "–")
        XCTAssertEqual(Formatters.size(0), "0 Byte")
        XCTAssertEqual(Formatters.size(999), "999 Byte")
        XCTAssertEqual(Formatters.size(999_600), "1,0 MB")
        XCTAssertEqual(Formatters.size(18_400_000), "18,4 MB")
        XCTAssertEqual(Formatters.size(128_000_000_000), "128 GB")
        XCTAssertEqual(Formatters.size(1_200_000_000_000), "1,2 TB")
    }

    func testErrorAndEmptyTexts() {
        let denied = Harness([], failure: .noPermission)
        denied.open()
        XCTAssertEqual(denied.list.messageText, "Kein Zugriff auf diesen Ordner")

        let empty = Harness([])
        empty.open()
        XCTAssertEqual(empty.list.messageText, "Dieser Ordner ist leer.")

        let h = Harness(sample())
        h.open(waitingFor: 5)
        XCTAssertNil(h.list.messageText)
        h.type("xxx")
        XCTAssertEqual(h.list.messageText, "Kein Treffer. Esc zeigt wieder alles.")
        h.escape()
        XCTAssertNil(h.list.messageText)
    }

    func testStatusBar() {
        let h = Harness((0..<20).map { file("datei \($0).txt") } + [file("Rechnung.pdf")])
        h.open(waitingFor: 21)
        let bar = h.list.statusBar
        XCTAssertEqual(bar.countText, "21 Objekte")
        h.list.table.selectRowIndexes([5], byExtendingSelection: false)
        XCTAssertEqual(bar.countText, "1 von 21 ausgewählt")
        h.list.table.deselectAll(nil)
        XCTAssertEqual(bar.countText, "21 Objekte")
        XCTAssertNil(bar.freeSpaceText)
        h.list.freeBytes = 128_000_000_000
        XCTAssertEqual(bar.freeSpaceText, "128 GB frei")
        h.list.freeBytes = nil
        XCTAssertNil(bar.freeSpaceText)
        h.list.table.selectRowIndexes([0, 1, 2], byExtendingSelection: false)
        XCTAssertEqual(bar.countText, "3 von 21 ausgewählt")
        h.type("rech")
        XCTAssertEqual(bar.countText, "1 von 21")
        XCTAssertEqual(bar.chipText, "Filter: rech")
        bar.clickClear()
        XCTAssertEqual(h.model.filter, "")
        XCTAssertFalse(bar.isChipVisible)
        XCTAssertEqual(bar.countText, "1 von 21 ausgewählt", "the first match stays selected")
        let single = Harness([file("a.txt")])
        single.open(waitingFor: 1)
        XCTAssertEqual(single.list.statusBar.countText, "1 Objekt")
    }

    func testCellsShowDatesSizesAndDashes() {
        let h = Harness([folder("Ordner A"), file("a.txt", size: 182_000, modified: 0), file("b.txt", size: nil)])
        h.open(waitingFor: 3)
        func text(_ column: Int, _ row: Int) -> String? {
            (h.list.table.view(atColumn: column, row: row, makeIfNecessary: true) as? TextCellView)?.text
        }
        XCTAssertEqual(text(2, 0), "–")
        XCTAssertEqual(text(3, 0), "Ordner")
        XCTAssertEqual(text(2, 1), "182 KB")
        XCTAssertEqual(text(2, 2), "–")
    }

    func testDragWritesFileURLs() throws {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        let writer = h.list.tableView(h.list.table, pasteboardWriterForRow: 0)
        let url = try XCTUnwrap(writer as? NSURL)
        XCTAssertEqual(url.lastPathComponent, h.names[0])
        XCTAssertEqual(url.deletingLastPathComponent?.standardizedFileURL.path, h.model.folder.standardizedFileURL.path)
    }

    func testRowAccessibilityReadsNameKindSizeAndDate() {
        let h = Harness([file("Bericht.txt", size: 182_000, modified: 0)])
        h.open(waitingFor: 1)
        let row = h.list.table.rowView(atRow: 0, makeIfNecessary: true) as? FileRowView
        let label = row?.accessibilityLabel() ?? ""
        XCTAssertTrue(label.hasPrefix("Bericht.txt, "), label)
        XCTAssertTrue(label.contains("182 KB"), label)
    }

    func testNoWindowIsVisible() {
        let h = Harness(sample())
        h.open(waitingFor: 5)
        XCTAssertFalse(h.window.isVisible)
    }
}

@MainActor
final class IconProviderTests: XCTestCase {
    private let light = NSAppearance(named: .aqua)!
    private let dark = NSAppearance(named: .darkAqua)!

    func testIconsAreCachedPerAppearance() {
        let provider = IconProvider()
        let root = URL(fileURLWithPath: "/")
        let inLight = provider.icon(for: file("a.pdf"), in: root, appearance: light) { _ in }
        let inDark = provider.icon(for: file("a.pdf"), in: root, appearance: dark) { _ in }
        XCTAssertFalse(inLight === inDark)
        XCTAssertTrue(inDark === provider.icon(for: file("c.pdf"), in: root, appearance: dark) { _ in })
    }

    func testRenderedIconsHoldOnlyBitmaps() {
        let image = IconProvider.render(NSWorkspace.shared.icon(for: .folder), dark: true)
        XCTAssertEqual(image.representations.count, 2)
        XCTAssertTrue(image.representations.allSatisfy { $0 is NSBitmapImageRep })
    }

    func testBadgeIsTintedForEveryLook() throws {
        func brightness(_ look: TextStyle.Look, dark: Bool) throws -> CGFloat {
            let badge = try XCTUnwrap(NameCellView.badge(look: look, dark: dark))
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            badge.draw(in: NSRect(x: 0, y: 0, width: 32, height: 32))
            NSGraphicsContext.restoreGraphicsState()
            var best: CGFloat = 0
            var hits = 0
            for x in 0..<32 { for y in 0..<32 {
                guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.9 else { continue }
                hits += 1
                best = max(best, c.redComponent)
            } }
            XCTAssertGreaterThan(hits, 0)
            return best
        }
        XCTAssertGreaterThan(try brightness(.selected, dark: true), 0.9)
        XCTAssertGreaterThan(try brightness(.normal, dark: true), 0.4, "not black in dark mode")
        XCTAssertLessThan(try brightness(.normal, dark: false), 0.5)
    }

    func testTypeIconsAreCachedByExtension() {
        let provider = IconProvider()
        let root = URL(fileURLWithPath: "/")
        let first = provider.icon(for: file("a.pdf"), in: root, appearance: light) { _ in XCTFail("files have no async icon") }
        let second = provider.icon(for: file("b.PDF"), in: root, appearance: light) { _ in }
        XCTAssertTrue(first === second)
        XCTAssertEqual(provider.pendingCount, 0)
    }

    func testFolderIconArrivesLaterAndOldRequestsAreDropped() {
        // The worker is held in its first icon until all ten requests are made, so the numbers do not depend on how
        // fast the main thread is.
        let entered = DispatchSemaphore(value: 0)
        let hold = DispatchSemaphore(value: 0)
        let first = OnceFlag()
        let provider = IconProvider(backlogLimit: 3) { path in
            if first.take() {
                entered.signal()
                hold.wait()
            }
            return NSWorkspace.shared.icon(forFile: path)
        }
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let arrived = expectation(description: "icon")
        arrived.assertForOverFulfill = false
        var delivered = 0
        func request(_ index: Int) {
            _ = provider.icon(for: folder("finderchen-icons-\(index)"), in: root, appearance: light) { _ in delivered += 1; arrived.fulfill() }
        }
        request(0)
        XCTAssertEqual(entered.wait(timeout: .now() + 30), .success, "the worker loads the first icon")
        for index in 1..<10 { request(index) }
        XCTAssertEqual(provider.pendingCount, 4, "limit 3 plus the one being loaded")
        hold.signal()
        wait(for: [arrived], timeout: 30)
        let deadline = Date().addingTimeInterval(30)
        while provider.pendingCount > 0 && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(provider.pendingCount, 0)
        XCTAssertEqual(delivered, 4)
    }

    /// True the first time only; safe from any thread.
    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        func take() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if taken { return false }
            taken = true
            return true
        }
    }
}
