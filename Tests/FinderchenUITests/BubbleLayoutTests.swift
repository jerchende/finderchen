import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The rename bubble's real popover and content, laid out without showing it: the popover gets a content that
/// already has its size, the text is there and not cut, long reasons wrap, and the margins hold. With
/// FINDERCHEN_SHOTS_DIR set to an existing folder, it also draws the content into PNGs there. What these cannot
/// show is the popover's own frame and arrow: AppKit draws those only on screen.
@MainActor
final class BubbleLayoutTests: XCTestCase {
    private static let short = Strings.message(for: FileFailure(url: URL(fileURLWithPath: "/demo/Liste.txt"), reason: .taken))
    private static let long = Strings.message(
        for: FileFailure(
            url: URL(fileURLWithPath: "/demo/Ein sehr langer Dateiname für die Ablage der Belege aus dem ganzen Jahr.txt"),
            reason: .noPermission))

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    /// The popover as the bubble makes it, its content laid out at the size the popover was given.
    private func laidOut(_ text: String) throws -> (NSPopover, NSView, NSTextField) {
        let popover = PopoverBubble.makePopover(text)
        let view = try XCTUnwrap(popover.contentViewController?.view)
        view.layoutSubtreeIfNeeded()
        let label = try XCTUnwrap(descendants(of: view).compactMap { $0 as? NSTextField }.first { $0.stringValue == text })
        return (popover, view, label)
    }

    private func isCut(_ field: NSTextField) -> Bool {
        guard let cell = field.cell else { return true }
        let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.frame.width, height: 100_000)).height
        return field.frame.height + 0.5 < needed
    }

    func testTheContentHasItsSizeBeforeThePopoverShows() throws {
        for text in [Self.short, Self.long] {
            let (popover, view, label) = try laidOut(text)
            XCTAssertGreaterThan(view.frame.width, 40, "the content is not handed over empty")
            XCTAssertGreaterThan(view.frame.height, 20)
            XCTAssertEqual(popover.contentSize, view.frame.size, "the popover takes the content's own size")
            XCTAssertEqual(popover.contentViewController?.preferredContentSize, view.frame.size)
            XCTAssertGreaterThan(label.frame.width, 0, "the label is laid out")
            XCTAssertFalse(isCut(label), "„\(text)“ is not cut")
        }
    }

    func testTheMarginsHoldAndLongReasonsWrap() throws {
        let (_, shortView, shortLabel) = try laidOut(Self.short)
        let (_, longView, longLabel) = try laidOut(Self.long)
        for (view, label) in [(shortView, shortLabel), (longView, longLabel)] {
            // The text frame is 2 pt wider than its text on each side, so the text itself starts at the margin.
            let inner = view.bounds.insetBy(dx: PopoverBubble.margins.width - 2, dy: PopoverBubble.margins.height)
            XCTAssertTrue(inner.contains(label.frame), "\(label.frame) within \(inner)")
            XCTAssertEqual(label.frame.minX, PopoverBubble.margins.width - 2, accuracy: 0.5)
            XCTAssertEqual(view.bounds.maxY - label.frame.maxY, PopoverBubble.margins.height, accuracy: 0.5)
            XCTAssertLessThanOrEqual(view.frame.width, PopoverBubble.maxTextWidth + 2 * PopoverBubble.margins.width)
        }
        let line = shortLabel.frame.height
        XCTAssertLessThan(shortView.frame.width, PopoverBubble.maxTextWidth, "a short reason needs no wide bubble")
        XCTAssertGreaterThan(longLabel.frame.height, 1.5 * line, "a long reason wraps")
        XCTAssertGreaterThan(longView.frame.width, PopoverBubble.maxTextWidth - 40, "and uses the width before it wraps")
    }

    func testPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["FINDERCHEN_SHOTS_DIR"] else {
            throw XCTSkip("FINDERCHEN_SHOTS_DIR not set")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        for (name, text) in [("short", Self.short), ("long", Self.long)] {
            for dark in [false, true] {
                let popover = PopoverBubble.makePopover(text)
                let view = try XCTUnwrap(popover.contentViewController?.view)
                view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                view.layoutSubtreeIfNeeded()
                let size = view.bounds.size
                let rep = try XCTUnwrap(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = size
                let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                view.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill() }
                NSRect(origin: .zero, size: size).fill()
                view.displayIgnoringOpacity(view.bounds, in: context)
                NSGraphicsContext.restoreGraphicsState()
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent("bubble-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
