import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The layout of the real dialog panels, at the size the app gives them, without a window on screen: icon at
/// the leading edge, text beside it, buttons on the right with the default one last, nothing outside the panel.
/// With FINDERCHEN_SHOTS_DIR set to an existing folder, it also draws each panel into a PNG there.
@MainActor
final class DialogLayoutTests: XCTestCase {
    private static let longName =
        "Ein sehr langer Dateiname für die Ablage der Belege aus dem ganzen Jahr mit allen Nachträgen und Korrekturen "
        + "aus den Monaten Januar bis Dezember sowie den Anhängen und der Übersicht für das Archiv im Keller.txt"

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func conflict(_ name: String, folders: Bool = false) -> DialogContent {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let kind: FileItem.Kind = folders ? .folder : .file
        let target = FileFacts(url: URL(fileURLWithPath: "/demo/" + name), kind: kind, size: 3, modified: now)
        let source = FileFacts(url: URL(fileURLWithPath: "/demo/" + name), kind: kind, size: 1_200, modified: now + 60)
        return .conflict(Conflict(source: source, target: target, pair: folders ? .folders : .files, hasMore: true), now: now)
    }

    /// What the button row needs at least: every button at its own width, with the gaps.
    private func rowNeed(_ panel: DialogPanel) -> CGFloat {
        panel.buttons.map(\.intrinsicContentSize.width).reduce(0, +) + CGFloat(panel.buttons.count - 1) * 8
    }

    private var samples: [(name: String, content: DialogContent)] {
        [
            ("conflict-short", conflict("Liste.txt")),
            ("conflict-long", conflict(Self.longName)),
            ("folders-short", conflict("Fotos", folders: true)),
            ("folders-long", conflict(String(Self.longName.dropLast(4)), folders: true)),
            ("failure", .failure(FileFailure(url: URL(fileURLWithPath: "/demo/Bericht.pdf"), reason: .noPermission), during: .trash)),
            ("deletion", .deletion(["a.txt", "Bilder", Self.longName].map { URL(fileURLWithPath: "/demo/" + $0) })),
            ("quit", Quitter.question(.copying)),
        ]
    }

    /// The panel as the app makes it, laid out at its own size.
    private func laidOut(_ content: DialogContent) throws -> (DialogPanel, NSView) {
        let panel = DialogPanel(content: content) { _ in }
        let view = try XCTUnwrap(panel.contentView)
        view.layoutSubtreeIfNeeded()
        return (panel, view)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    /// Whether the field shows less than its text: a wrapping one is too low for its lines at its width, a
    /// single line is narrower than the text.
    private func isCut(_ field: NSTextField) -> Bool {
        guard let cell = field.cell else { return false }
        if cell.wraps {
            let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.frame.width, height: 100_000)).height
            return field.frame.height + 0.5 < needed
        }
        return field.frame.width + 0.5 < field.fittingSize.width
    }

    func testTheIconLeadsAndTheTextStandsBesideIt() throws {
        for (name, content) in samples {
            let (_, view) = try laidOut(content)
            let all = descendants(of: view)
            let icon = try XCTUnwrap(all.compactMap { $0 as? NSImageView }.first { $0.frame.width == 48 }, name)
            let iconFrame = icon.convert(icon.bounds, to: view)
            XCTAssertEqual(iconFrame.minX, 20, accuracy: 1, "\(name): the icon at the leading edge")
            XCTAssertEqual(view.bounds.maxY - iconFrame.maxY, 20, accuracy: 1, "\(name): the icon at the top")
            let heading = try XCTUnwrap(all.compactMap { $0 as? NSTextField }.first { $0.stringValue == content.title }, name)
            let headingFrame = heading.convert(heading.bounds, to: view)
            XCTAssertGreaterThanOrEqual(headingFrame.minX, iconFrame.maxX, "\(name): the heading right of the icon")
            XCTAssertLessThanOrEqual(headingFrame.minX, iconFrame.maxX + 20, "\(name): the heading next to the icon")
            XCTAssertEqual(view.bounds.maxY - headingFrame.maxY, 20, accuracy: 3, "\(name): the heading at the top")
            XCTAssertFalse(isCut(heading), "\(name): the heading is not cut")
            for text in all.compactMap({ $0 as? NSTextField }) {
                let frame = text.convert(text.bounds, to: view)
                XCTAssertGreaterThanOrEqual(frame.minX, iconFrame.maxX, "\(name): „\(text.stringValue)“ right of the icon")
                if isCut(text) {
                    XCTAssertEqual(text.lineBreakMode, .byTruncatingMiddle, "\(name): „\(text.stringValue)“ is cut without „…“")
                }
            }
        }
    }

    func testNothingReachesOutOfThePanel() throws {
        for (name, content) in samples {
            let (panel, view) = try laidOut(content)
            let inner = view.bounds.insetBy(dx: 20, dy: 20 - 3)
            for child in descendants(of: view) where !(child.superview is NSButton || child.superview is NSTextField || child.superview is NSImageView) {
                guard child is NSTextField || child is NSButton || child is NSImageView else { continue }
                let frame = child.convert(child.bounds, to: view)
                XCTAssertTrue(inner.contains(frame), "\(name): \(type(of: child)) \(frame) beyond \(inner)")
            }
            XCTAssertEqual(panel.frame.size, view.frame.size, "\(name): no empty title strip")
            XCTAssertEqual(panel.titleVisibility, .hidden, name)
            XCTAssertGreaterThanOrEqual(view.frame.width, DialogPanel.minWidth, name)
            XCTAssertLessThanOrEqual(view.frame.width, max(DialogPanel.maxWidth, rowNeed(panel) + 40), name)
            for button in panel.buttons {
                XCTAssertGreaterThanOrEqual(
                    button.frame.width + 0.5, button.intrinsicContentSize.width, "\(name): „\(button.title)“ is not cut")
            }
        }
    }

    func testThePanelIsAsWideAsItsContentNeeds() throws {
        let (_, short) = try laidOut(conflict("Liste.txt"))
        let (_, long) = try laidOut(conflict(Self.longName))
        let (_, quit) = try laidOut(Quitter.question(.copying))
        XCTAssertLessThan(short.frame.width, DialogPanel.maxWidth, "a short name needs no wide panel")
        XCTAssertEqual(long.frame.width, DialogPanel.maxWidth, "a long name widens it to the maximum only")
        XCTAssertEqual(quit.frame.width, DialogPanel.minWidth, "a short question keeps the minimum")
        let names = descendants(of: long).compactMap { $0 as? NSTextField }.filter { $0.stringValue == Self.longName }
        XCTAssertEqual(names.count, 2, "both sides name the file")
        for field in names { XCTAssertEqual(field.lineBreakMode, .byTruncatingMiddle) }
    }

    func testTheButtonsStandRightWithTheDefaultLast() throws {
        for (name, content) in samples {
            let (panel, view) = try laidOut(content)
            let frames = panel.buttons.map { $0.convert($0.bounds, to: view) }
            let rightmost = try XCTUnwrap(frames.indices.max { frames[$0].maxX < frames[$1].maxX })
            XCTAssertEqual(frames[rightmost].maxX, view.bounds.maxX - 20, accuracy: 1, "\(name): right-aligned")
            let defaultIndex = try XCTUnwrap(content.buttons.firstIndex(where: \.isDefault), name)
            XCTAssertEqual(rightmost, defaultIndex, "\(name): the default button last")
            XCTAssertEqual(Set(frames.map(\.minY)).count, 1, "\(name): one row")
        }
    }

    func testPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["FINDERCHEN_SHOTS_DIR"] else {
            throw XCTSkip("FINDERCHEN_SHOTS_DIR not set")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        for (name, content) in samples {
            for dark in [false, true] {
                let panel = DialogPanel(content: content) { _ in }
                panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                // The frame view too, so that a title strip would show.
                let view = try XCTUnwrap(panel.contentView?.superview)
                view.layoutSubtreeIfNeeded()
                let size = view.bounds.size
                let rep = try XCTUnwrap(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = size
                let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                panel.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill() }
                NSRect(origin: .zero, size: size).fill()
                view.displayIgnoringOpacity(view.bounds, in: context)
                NSGraphicsContext.restoreGraphicsState()
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent("dialog-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
