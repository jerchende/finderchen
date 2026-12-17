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
}
