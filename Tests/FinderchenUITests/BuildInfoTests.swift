import AppKit
import XCTest
@testable import FinderchenUI

final class BuildInfoTests: XCTestCase {
    func testReadsTheTimeWrittenByTheBuildScript() throws {
        let date = try XCTUnwrap(BuildInfo.date(in: ["FinderchenBuildDate": "2026-12-17T08:34:50Z"]))
        XCTAssertEqual(date.timeIntervalSince1970, 1_797_496_490)
    }

    /// Builds from within Xcode leave the value empty, `swift test` has no such key at all.
    func testWithoutATimeThereIsNone() {
        XCTAssertNil(BuildInfo.date(in: ["FinderchenBuildDate": ""]))
        XCTAssertNil(BuildInfo.date(in: ["FinderchenBuildDate": "gestern"]))
        XCTAssertNil(BuildInfo.date(in: [:]))
        XCTAssertNil(BuildInfo.date(in: nil))
    }

    func testAboutPanelShowsTheTimeInLocalTime() throws {
        var parts = DateComponents()
        (parts.year, parts.month, parts.day, parts.hour, parts.minute) = (2026, 3, 5, 9, 7)
        let date = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: parts))
        let credits = try XCTUnwrap(BuildInfo.aboutOptions(built: date)[.credits] as? NSAttributedString)
        XCTAssertEqual(credits.string, "Gebaut am 05.03.2026 um 09:07 Uhr")
        XCTAssertTrue(BuildInfo.aboutOptions(built: nil).isEmpty)
    }

    func testAboutMenuItemOpensOurPanel() throws {
        let item = try XCTUnwrap(MainMenu.build().items.first?.submenu?.items.first)
        XCTAssertEqual(item.title, "Über finderchen")
        XCTAssertEqual(item.action, #selector(AppDelegate.showAbout(_:)))
    }
}
