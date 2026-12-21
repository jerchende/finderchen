import AppKit
import XCTest
@testable import FinderchenUI

final class AppMenuTests: XCTestCase {
    private func allItems(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(allItems) ?? []) }
    }

    func testMenuHasShortcuts() {
        let items = allItems(MainMenu.build())
        let expected: [(String, String, NSEvent.ModifierFlags)] = [
            ("Neues Fenster", "n", .command),
            ("Übergeordneter Ordner", String(UnicodeScalar(NSUpArrowFunctionKey)!), .command),
            ("Öffnen", String(UnicodeScalar(NSDownArrowFunctionKey)!), .command),
            ("Zurück", "[", .command),
            ("Vor", "]", .command),
            ("Pfad eingeben", "l", .command),
            ("Neu laden", "r", .command),
            ("Versteckte Dateien zeigen", ".", [.command, .shift]),
            ("Pfad kopieren", "c", [.command, .option]),
            ("Auswerfen", "e", .command),
            ("Vorschau", "y", .command),
            ("Festplattenvollzugriff …", "", []),
            ("Suchen", "f", .command),
            ("Im Ordner zeigen", "", []),
        ]
        for (title, key, modifiers) in expected {
            let item = items.first { $0.title == title }
            XCTAssertNotNil(item, "missing menu item \(title)")
            XCTAssertEqual(item?.keyEquivalent, key, title)
            XCTAssertEqual(item?.keyEquivalentModifierMask, modifiers, title)
        }
    }

    func testSearchEntriesAreInTheFileMenu() throws {
        let main = MainMenu.build()
        let file = try XCTUnwrap(main.items.first { $0.title == "Ablage" }?.submenu)
        let titles = file.items.map(\.title)
        XCTAssertTrue(titles.contains("Suchen"))
        XCTAssertTrue(titles.contains("Im Ordner zeigen"))
        let find = try XCTUnwrap(file.items.first { $0.title == "Suchen" })
        XCTAssertEqual(find.action, #selector(BrowserActions.find(_:)))
        let show = try XCTUnwrap(file.items.first { $0.title == "Im Ordner zeigen" })
        XCTAssertEqual(show.action, #selector(BrowserActions.showInFolder(_:)))
    }

    func testNoTwoItemsShareAKeyEquivalent() {
        var seen: [String: String] = [:]
        for item in allItems(MainMenu.build()) where !item.keyEquivalent.isEmpty {
            let mask = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask).rawValue
            let id = "\(item.keyEquivalent.unicodeScalars.map(\.value))/\(mask)"
            if let other = seen[id] { XCTFail("\(item.title) and \(other) share a key equivalent") }
            seen[id] = item.title
        }
    }
}
