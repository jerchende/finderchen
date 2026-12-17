import AppKit
import XCTest
@testable import FinderchenUI

/// Renders the Full Disk Access hint offscreen for a visual check. Skipped unless
/// FINDERCHEN_SHOTS_DIR names an existing folder; the files never belong into the repository.
@MainActor
final class AccessHintRenderTests: XCTestCase {
    func testRenderHint() throws {
        guard let path = ProcessInfo.processInfo.environment["FINDERCHEN_SHOTS_DIR"] else {
            throw XCTSkip("FINDERCHEN_SHOTS_DIR not set")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        _ = NSApplication.shared
        for dark in [false, true] {
            let alert = AccessHint.hintAlert()
            alert.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            alert.layout()
            let window = alert.window
            let view = try XCTUnwrap(window.contentView?.superview)
            for _ in 0..<3 {
                view.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            let size = view.bounds.size
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            window.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill() }
            NSRect(origin: .zero, size: size).fill()
            view.displayIgnoringOpacity(view.bounds, in: context)
            NSGraphicsContext.restoreGraphicsState()
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: directory.appendingPathComponent("task10-access-hint-\(dark ? "dark" : "light").png"))
        }
    }
}
