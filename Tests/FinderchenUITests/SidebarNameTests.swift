import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// A long name in the sidebar ends before the eject symbol or the spinner. The cell is drawn into a bitmap from a
/// window that is never shown, and the pixels are read.
@MainActor
final class SidebarNameTests: XCTestCase {
    private let longName = "Sehr langer Name eines Laufwerks mit vielen Wörtern darin"

    /// The columns (in points, from the left edge of the cell) that hold any ink, drawn without the eject
    /// control and the spinner, so that only symbol and name are left.
    private func inkColumns(of cell: SidebarCellView) throws -> ClosedRange<Int>? {
        cell.layoutSubtreeIfNeeded()
        for view in cell.ejectControlsForTests { view.isHidden = true }
        let rep = try XCTUnwrap(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
        cell.cacheDisplay(in: cell.bounds, to: rep)
        var first: Int?
        var last: Int?
        let scale = Double(rep.pixelsWide) / Double(cell.bounds.width)
        for x in 0..<rep.pixelsWide {
            let hasInk = (0..<rep.pixelsHigh).contains { y in (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 }
            if hasInk {
                first = first ?? Int(Double(x) / scale)
                last = Int(Double(x) / scale)
            }
        }
        guard let first, let last else { return nil }
        return first...last
    }

    private func cell(width: CGFloat, busy: Bool, highlighted: Bool) -> (SidebarCellView, NSRect) {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        cell.appearance = NSAppearance(named: .aqua)
        cell.configure(title: longName, symbol: "externaldrive", dimmed: false)
        cell.setEject(.init(label: "Auswerfen", volumeName: "X", isBusy: busy, token: 1, action: {}))
        if highlighted { cell.backgroundStyle = .emphasized }
        cell.layoutSubtreeIfNeeded()
        return (cell, cell.ejectControlForTests.frame)
    }

    func testNameEndsBeforeTheSymbolAtEveryWidth() throws {
        for width in [100, 120, 140, 200, 300] as [CGFloat] {
            for busy in [false, true] {
                for highlighted in [false, true] {
                    let (cell, symbol) = cell(width: width, busy: busy, highlighted: highlighted)
                    let ink = try XCTUnwrap(inkColumns(of: cell))
                    XCTAssertLessThan(
                        CGFloat(ink.upperBound), symbol.minX,
                        "width \(width), busy \(busy), highlighted \(highlighted): ink up to \(ink.upperBound), symbol from \(symbol.minX)")
                }
            }
        }
    }

    func testNameInTheRealSidebarAtItsSmallestWidth() throws {
        let scratch = try Scratch()
        let volume = Volume(
            url: try scratch.folder("vol"), name: longName, isEjectable: true, isNetwork: false, freeBytes: 1_000,
            deviceID: "disk9", identity: "uuid:long")
        let fixture = try SidebarFixture(favorites: [], volumes: [volume], existing: scratch)
        let width = BrowserWindowController.sidebarWidths.lowerBound
        fixture.window.setContentSize(NSSize(width: width, height: 400))
        fixture.controller.view.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        fixture.controller.view.layoutSubtreeIfNeeded()
        let row = fixture.row(longName)
        XCTAssertGreaterThanOrEqual(row, 0)
        let cell = try XCTUnwrap(fixture.controller.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView)
        // The row as it is, highlighted, and with the spinner in place of the symbol: the same cell of the real table.
        for (busy, highlighted) in [(false, false), (false, true), (true, false), (true, true)] {
            cell.setEject(.init(label: "Auswerfen", volumeName: "X", isBusy: busy, token: 1, action: {}))
            cell.backgroundStyle = highlighted ? .emphasized : .normal
            cell.layoutSubtreeIfNeeded()
            let symbol = cell.ejectControlForTests.frame
            let ink = try XCTUnwrap(inkColumns(of: cell))
            XCTAssertLessThan(CGFloat(ink.upperBound), symbol.minX, "busy \(busy), highlighted \(highlighted)")
            XCTAssertLessThanOrEqual(symbol.maxX, cell.bounds.width)
            for view in cell.ejectControlsForTests { view.isHidden = false }
        }
    }
}
