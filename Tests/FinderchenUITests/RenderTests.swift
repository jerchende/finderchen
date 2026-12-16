import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Renders the list offscreen into PNG files for a visual check. Skipped unless
/// FINDERCHEN_SHOTS_DIR names an existing folder; the files never belong into the repository.
@MainActor
final class RenderTests: XCTestCase {
    private var directory: URL? {
        ProcessInfo.processInfo.environment["FINDERCHEN_SHOTS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func render(_ h: Harness, dark: Bool, to name: String) throws {
        let directory = try XCTUnwrap(directory)
        h.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = h.list.view
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 640)
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        h.list.table.enumerateAvailableRowViews { rowView, _ in rowView.isEmphasized = true }
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2000, pixelsHigh: 1280, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: 1000, height: 640)
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        h.window.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill() }
        NSRect(x: 0, y: 0, width: 1000, height: 640).fill()
        view.displayIgnoringOpacity(view.bounds, in: context)
        NSGraphicsContext.restoreGraphicsState()
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent("task7c-\(name)-\(dark ? "dark" : "light").png"))
    }

    private func sample() -> [FileItem] {
        let now = Date().timeIntervalSince1970
        func entry(_ name: String, _ ago: TimeInterval, _ size: Int64?, kind: FileItem.Kind = .file, hidden: Bool = false, link: Bool = false) -> FileItem {
            FileItem(
                name: name, displayName: name, kind: kind, isSymlink: link, isHidden: hidden, size: size,
                modified: Date(timeIntervalSince1970: now - ago), fileID: UInt64(abs(name.hashValue % 1_000_000)))
        }
        return [
            entry("Ordner Vier", 3600 * 30, nil, kind: .folder),
            entry("Ordner Fünf", 86400 * 4, nil, kind: .folder),
            entry("Verknüpfung Muster", 86400 * 9, nil, kind: .folder, link: true),
            entry("Beispiel A.pdf", 3600 * 2, 182_000),
            entry("Beispiel B.pdf", 3600 * 26, 176_400),
            entry("Muster-Text.txt", 86400 * 3, 3_100),
            entry("Alias Muster.md", 86400 * 5, 812, link: true),
            entry("Alias Auswahl.txt", 86400 * 6, 640, link: true),
            entry("Testbild 03.jpg", 86400 * 12, 5_200_000),
            entry("Archiv-Muster 2.zip", 86400 * 40, 18_400_000),
            entry("Muster-Notiz.md", 86400 * 60, 812),
            entry("Muster-Tabelle.csv", 86400 * 80, 96_000),
            entry(".versteckt.conf", 86400 * 90, 120, hidden: true),
            entry("Muster-Film.mp4", 86400 * 120, 880_000_000),
            entry("Muster mit einem sehr langen Dateinamen der abgeschnitten werden muss.docx", 86400 * 150, 64_000),
        ]
    }

    func testRenderShots() throws {
        try XCTSkipIf(directory == nil, "FINDERCHEN_SHOTS_DIR not set")
        // Folders need to exist for their real icons to load.
        let temp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let folders = ["Ordner Vier", "Ordner Fünf", "Verknüpfung Muster"].map { temp.appendingPathComponent($0, isDirectory: true) }
        for url in folders { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { for url in folders { try? FileManager.default.removeItem(at: url) } }
        for dark in [false, true] {
            let list = Harness(sample())
            list.model.showHidden = true
            list.open(waitingFor: 15)
            list.list.freeBytes = 128_000_000_000
            let selected = IndexSet(list.model.rows.indices.filter { [".versteckt.conf", "Alias Auswahl.txt"].contains(list.model.rows[$0].name) })
            list.list.table.selectRowIndexes(selected, byExtendingSelection: false)
            try render(list, dark: dark, to: "list")

            let filtered = Harness(sample())
            filtered.model.showHidden = true
            filtered.open(waitingFor: 15)
            filtered.list.freeBytes = 128_000_000_000
            filtered.type("beisp")
            try render(filtered, dark: dark, to: "filter")

            let empty = Harness([])
            empty.open()
            empty.list.freeBytes = 128_000_000_000
            try render(empty, dark: dark, to: "empty")
        }
    }
}

/// Renders complete windows offscreen (invented folders) for the visual check of the window.
@MainActor
final class WindowRenderTests: XCTestCase {
    private var directory: URL? {
        ProcessInfo.processInfo.environment["FINDERCHEN_SHOTS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func invent(_ root: URL) throws -> URL {
        let manager = FileManager.default
        let downloads = root.appendingPathComponent("Benutzer/ich/Downloads", isDirectory: true)
        try? manager.removeItem(at: root)
        for name in ["Ordner Eins", "Ordner Zwei", "Ordner Drei"] {
            try manager.createDirectory(at: downloads.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
        }
        let now = Date()
        let files: [(String, Int, TimeInterval)] = [
            ("Beispiel A.pdf", 182_000, 3600 * 2), ("Beispiel C.pdf", 240_000, 3600 * 3),
            ("Testbild 02.png", 910_000, 3600 * 4), ("Testbild 01.jpg", 5_200_000, 3600 * 6),
            ("Beispiel D.pdf", 96_000, 3600 * 7), ("Muster-Nachricht.eml", 44_000, 3600 * 8),
            ("Archiv-Muster.zip", 18_400_000, 3600 * 9), ("Beispiel E.pdf", 130_000, 3600 * 30),
            ("Muster-Daten.xml", 12_000, 86400 * 3), ("Muster-Modell.3mf", 3_300_000, 86400 * 5),
            ("Muster-Film.mp4", 88_000_000, 86400 * 9),
        ]
        for (name, size, ago) in files {
            let url = downloads.appendingPathComponent(name)
            manager.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
            try manager.setAttributes([.modificationDate: now.addingTimeInterval(-ago)], ofItemAtPath: url.path)
        }
        return downloads
    }

    private func render(_ controller: BrowserWindowController, size: NSSize, dark: Bool, name: String) throws {
        let directory = try XCTUnwrap(directory)
        let window = try XCTUnwrap(controller.window)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(size)
        let view = try XCTUnwrap(window.contentView?.superview)
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        controller.list.table.enumerateAvailableRowViews { rowView, _ in rowView.isEmphasized = true }
        let bounds = view.bounds
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = bounds.size
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        window.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill() }
        bounds.fill()
        view.displayIgnoringOpacity(bounds, in: context)
        NSGraphicsContext.restoreGraphicsState()
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent("task8b-\(name)-\(dark ? "dark" : "light").png"))
    }

    func testRenderWindows() throws {
        try XCTSkipIf(directory == nil, "FINDERCHEN_SHOTS_DIR not set")
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("finderchen-render-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = try invent(root)
        let scratch = try Scratch()
        for dark in [false, true] {
            let wide = BrowserWindowController(folder: downloads, select: ["Archiv-Muster.zip"], services: try testServices(scratch))
            wide.waitForRows(of: downloads)
            waitUntil { wide.window?.title == "Downloads" && wide.list.statusBar.freeSpaceText != nil }
            try render(wide, size: NSSize(width: 1180, height: 700), dark: dark, name: "wide")
            try render(wide, size: NSSize(width: 560, height: 400), dark: dark, name: "narrow")

            let entry = BrowserWindowController(folder: downloads, select: [], services: try testServices(scratch))
            entry.waitForRows(of: downloads)
            entry.enterPath(nil)
            entry.pathBar.text = "~/gibt/es/nicht"
            entry.pathBar.submit()
            waitUntil { entry.pathBar.errorText != nil }
            try render(entry, size: NSSize(width: 1180, height: 700), dark: dark, name: "pathfield")
        }
    }
}
