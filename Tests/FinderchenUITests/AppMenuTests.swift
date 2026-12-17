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
        ]
        for (title, key, modifiers) in expected {
            let item = items.first { $0.title == title }
            XCTAssertNotNil(item, "missing menu item \(title)")
            XCTAssertEqual(item?.keyEquivalent, key, title)
            XCTAssertEqual(item?.keyEquivalentModifierMask, modifiers, title)
        }
    }
}
