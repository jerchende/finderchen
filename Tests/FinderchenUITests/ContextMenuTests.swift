import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

@MainActor
final class ContextMenuTests: XCTestCase {
    private func package(_ name: String) -> FileItem {
        FileItem(
            name: name, displayName: name, kind: .package, isSymlink: false, isHidden: false,
            size: nil, modified: Date(timeIntervalSince1970: 1_700_000_000), fileID: 7)
    }

    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
    }

    func testMenuForFile() {
        XCTAssertEqual(titles(ContextMenu.menu(for: [file("a.txt")])), ["Öffnen", "-", "Vorschau", "Pfad kopieren"])
    }

    func testMenuForPackage() {
        XCTAssertEqual(
            titles(ContextMenu.menu(for: [package("Thing.app")])),
            ["Öffnen", "Paketinhalt zeigen", "-", "Vorschau", "Pfad kopieren"])
    }

    func testMenuForFolder() {
        XCTAssertEqual(
            titles(ContextMenu.menu(for: [folder("dir")])),
            ["Öffnen", "In neuem Fenster öffnen", "-", "Vorschau", "Pfad kopieren"])
    }

    func testMenuForSeveralItemsHasNoSingleItemEntries() {
        let menu = ContextMenu.menu(for: [folder("dir"), package("Thing.app"), file("a.txt")])
        XCTAssertEqual(titles(menu), ["Öffnen", "-", "Vorschau", "Pfad kopieren"])
    }

    func testMenuForEmptySpaceOnlyCopiesThePath() {
        XCTAssertEqual(titles(ContextMenu.menu(for: [])), ["Pfad kopieren"])
    }

    func testShowInFolderOnlyWithTheActionAndExactlyOneItem() {
        var shown: [String] = []
        var actions = ContextMenu.Actions()
        XCTAssertFalse(titles(ContextMenu.menu(for: [file("a.txt")], actions: actions)).contains("Im Ordner zeigen"), "not in a folder")
        actions.showInFolder = { _, items in shown = items.map(\.name) }
        let one = ContextMenu.menu(for: [file("a.txt")], actions: actions)
        XCTAssertEqual(titles(one), ["Öffnen", "Im Ordner zeigen", "-", "Vorschau", "Pfad kopieren"])
        one.fire(at: 1)
        XCTAssertEqual(shown, ["a.txt"])
        XCTAssertEqual(
            titles(ContextMenu.menu(for: [file("a.txt"), folder("dir")], actions: actions)),
            ["Öffnen", "-", "Vorschau", "Pfad kopieren"], "two hits chosen")
        XCTAssertEqual(titles(ContextMenu.menu(for: [], actions: actions)), ["Pfad kopieren"])
    }

    func testNewFolderIsOffWhereTheWindowSaysSo() {
        var actions = ContextMenu.Actions()
        actions.newFolder = { _, _ in }
        func enabled(_ menu: NSMenu) -> Bool? { menu.items.first { $0.title == "Neuer Ordner" }?.isEnabled }
        XCTAssertEqual(enabled(ContextMenu.menu(for: [], actions: actions)), true)
        actions.canNewFolder = { false }
        XCTAssertEqual(enabled(ContextMenu.menu(for: [], actions: actions)), false)
        XCTAssertEqual(enabled(ContextMenu.menu(for: [file("a.txt")], actions: actions)), false)
    }

    func testCopyPath() {
        let base = URL(fileURLWithPath: "/tmp/demo", isDirectory: true)
        XCTAssertEqual(
            ContextMenu.pathText(for: [file("one.txt"), folder("dir")], in: base), "/tmp/demo/one.txt\n/tmp/demo/dir")
        XCTAssertEqual(ContextMenu.pathText(for: [], in: base), "/tmp/demo")
        XCTAssertEqual(ContextMenu.pathText(for: [file("x")], in: URL(fileURLWithPath: "/")), "/x")
        XCTAssertEqual(ContextMenu.pathText(for: [], in: URL(fileURLWithPath: "/")), "/")
    }

    func testActionsActOnTheItemsTheMenuWasBuiltFor() {
        var log: [String] = []
        var actions = ContextMenu.Actions()
        actions.open = { folder, items in log.append("open \(folder.path) \(items.map(\.name))") }
        actions.openInNewWindow = { _, items in log.append("new \(items.map(\.name))") }
        actions.showPackage = { _, items in log.append("package \(items.map(\.name))") }
        actions.preview = { _, items in log.append("preview \(items.map(\.name))") }
        actions.copyPath = { folder, items in log.append("copy \(folder.path) \(items.map(\.name))") }
        let base = URL(fileURLWithPath: "/tmp/demo", isDirectory: true)
        let dir = ContextMenu.menu(for: [folder("dir")], in: base, actions: actions)
        let thing = ContextMenu.menu(for: [package("Thing.app")], in: base, actions: actions)
        for index in [0, 1, 3, 4].filter({ $0 < dir.numberOfItems }) { dir.fire(at: index) }
        thing.fire(at: 1)
        XCTAssertEqual(
            log,
            ["open /tmp/demo [\"dir\"]", "new [\"dir\"]", "preview [\"dir\"]", "copy /tmp/demo [\"dir\"]", "package [\"Thing.app\"]"])
    }

    func testRightClickOutsideTheSelectionSelectsThatRow() {
        let h = Harness([file("a.txt"), file("b.txt"), file("c.txt")])
        h.open(waitingFor: 3)
        h.list.table.selectRowIndexes([0], byExtendingSelection: false)
        let menu = h.list.contextMenu(forRow: 2)
        XCTAssertEqual(h.selectedNames, ["c.txt"])
        XCTAssertEqual(titles(menu), ["Öffnen", "-", "Vorschau", "Pfad kopieren"])
    }

    func testRightClickInsideTheSelectionKeepsIt() {
        let h = Harness([file("a.txt"), file("b.txt"), file("c.txt")])
        h.open(waitingFor: 3)
        h.list.table.selectRowIndexes([0, 1], byExtendingSelection: false)
        var copied: [String] = []
        h.list.contextActions.copyPath = { _, items in copied = items.map(\.name) }
        let menu = h.list.contextMenu(forRow: 1)
        XCTAssertEqual(h.selectedNames, ["a.txt", "b.txt"])
        menu.fire(at: menu.numberOfItems - 1)
        XCTAssertEqual(copied, ["a.txt", "b.txt"])
    }

    func testRightClickOnEmptySpaceCopiesTheShownFolder() {
        let h = Harness([file("a.txt")])
        h.open(waitingFor: 1)
        h.list.table.selectRowIndexes([0], byExtendingSelection: false)
        var copied: [FileItem]?
        h.list.contextActions.copyPath = { _, items in copied = items }
        let menu = h.list.contextMenu(forRow: -1)
        XCTAssertEqual(titles(menu), ["Pfad kopieren"])
        menu.fire(at: 0)
        XCTAssertEqual(copied?.isEmpty, true)
    }

    func testMenuActsOnItsItemsEvenIfTheListChangesWhileOpen() {
        let h = Harness([file("a.txt"), file("b.txt")])
        h.open(waitingFor: 2)
        var acted: [String] = []
        h.list.contextActions.open = { _, items in acted = items.map(\.name) }
        let menu = h.list.contextMenu(forRow: 0)
        h.list.table.selectRowIndexes([1], byExtendingSelection: false)
        menu.fire(at: 0)
        XCTAssertEqual(acted, ["a.txt"])
    }
}
