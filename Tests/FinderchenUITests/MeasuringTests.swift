import AppKit
import XCTest
@_spi(Measure) @testable import FinderchenUI

@MainActor
final class MeasuringTests: XCTestCase {
    /// macOS tells a window through events that it became visible. Without handling them the
    /// measuring tool takes its own window for covered and never measures.
    func testSettleHandlesWaitingEvents() throws {
        let app = NSApplication.shared
        let scratch = try Scratch()
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: try scratch.folder("files"))
        defer { browser.close() }
        let event = try XCTUnwrap(NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, subtype: 0, data1: 0, data2: 0))
        app.postEvent(event, atStart: false)

        browser.settle(0.1)

        XCTAssertNil(app.nextEvent(matching: .applicationDefined, until: nil, inMode: .default, dequeue: true))
    }

    /// "Rename until redrawn" renames a real file through the field and the center, and ends when the list shows the
    /// new name at the row of the old one. The window is never shown.
    func testRenameIsMeasuredFromReturnToTheNewNameInPlace() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("files")
        for index in 0..<30 { try scratch.file("files/Beispiel \(String(format: "%05d", index)).txt") }
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: folder)
        defer { browser.close() }
        XCTAssertNotNil(browser.open(folder))
        let old = try XCTUnwrap(browser.rowName(at: 12))
        let new = "Beispiel 00012 neu.txt"

        let forward = try XCTUnwrap(browser.rename(old, to: new))

        XCTAssertGreaterThan(forward, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(old).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(new).path))
        XCTAssertEqual(browser.rowName(at: 12), new, "in place")
        XCTAssertEqual(browser.rowCount, 30)
        XCTAssertNotNil(browser.rename(new, to: old))
        XCTAssertEqual(browser.rowName(at: 12), old)
    }

    func testRenameThatCannotHappenGivesNoNumber() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("files")
        for name in ["a.txt", "b.txt"] { try scratch.file("files/\(name)") }
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: folder)
        defer { browser.close() }
        XCTAssertNotNil(browser.open(folder))
        XCTAssertNil(browser.rename("missing.txt", to: "c.txt", timeout: 2))
        XCTAssertNil(browser.rename("a.txt", to: "b.txt", timeout: 2), "never over an existing file")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.txt").path))
    }
}
