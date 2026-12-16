import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Renders a window with the sidebar offscreen for a visual check. Skipped unless
/// FINDERCHEN_SHOTS_DIR names an existing folder; the files never belong into the repository.
@MainActor
final class SidebarRenderTests: XCTestCase {
    func testRenderSidebar() throws {
        guard let path = ProcessInfo.processInfo.environment["FINDERCHEN_SHOTS_DIR"] else {
            throw XCTSkip("FINDERCHEN_SHOTS_DIR not set")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let entwuerfe = try scratch.folder("fav/Entwürfe")
        let muster = try scratch.folder("fav/Muster")
        let skizzen = try scratch.folder("fav/Skizzen")
        let altlast = scratch.url.appendingPathComponent("fav/Altlast", isDirectory: true)
        for name in ["Beispiel A.pdf", "Beispiel B.pdf", "Testbild 01.jpg", "Muster-Daten.xml"] { try scratch.file("fav/Entwürfe/\(name)", size: 4000) }
        try scratch.folder("fav/Entwürfe/Ordner Eins")
        services.favorites.value = Favorites(folders: [entwuerfe, muster, skizzen, altlast])
        let start = Volume(
            url: try scratch.folder("vol-start"), name: "Startvolume", isEjectable: false, isNetwork: false, freeBytes: 120_000_000_000,
            deviceID: "disk0", identity: "uuid:S")
        let backup = Volume(
            url: try scratch.folder("vol-sicherung"), name: "Sicherung 2TB", isEjectable: true, isNetwork: false, freeBytes: 900_000_000_000,
            deviceID: "disk9", identity: "uuid:B")
        services.volumes = { [start, backup] }
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: entwuerfe)
        window.waitForRows(of: entwuerfe)
        waitUntil { manager.sidebar.volumes.count == 2 && manager.sidebar.favorites.last?.exists == false }
        window.list.statusBar.messageDuration = 600
        window.list.statusBar.showMessage("Sicherung 2TB ausgeworfen. Du kannst das Gerät jetzt abziehen.")
        for dark in [false, true] {
            try render(window, dark: dark, name: "sidebar")
        }
        // Hover-less second state: a device highlighted, nothing highlighted.
        window.go(to: backup.url)
        window.waitForRows(of: backup.url)
        window.list.statusBar.clearMessage()
        try render(window, dark: true, name: "device")
        window.go(to: try scratch.folder("fav/Entwürfe/Ordner Eins"))
        try render(window, dark: false, name: "nohighlight")
        let narrow = manager.newWindow(at: entwuerfe)
        narrow.sidebarWidth = 140
        try render(narrow, dark: false, name: "narrow", size: NSSize(width: 560, height: 400))
        func render(_ controller: BrowserWindowController, dark: Bool, name: String, size: NSSize = NSSize(width: 1000, height: 560)) throws {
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
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: bounds))
            view.cacheDisplay(in: bounds, to: rep)
            // Offscreen, the sidebar material and everything on it stays blank: draw a stand-in
            // for the material and the list over it.
            let side = SidebarController(source: manager.sidebar)
            let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: bounds.height), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
            host.isReleasedWhenClosed = false
            host.appearance = window.appearance
            host.contentView = side.view
            // The source list highlight blends with the window material, which draws black offscreen.
            side.table.style = .inset
            side.table.selectionHighlightStyle = .regular
            side.show(current: controller.model.requestedFolder)
            for _ in 0..<3 {
                side.view.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            side.table.enumerateAvailableRowViews { rowView, _ in rowView.isEmphasized = false }
            let scroll = try XCTUnwrap(side.table.enclosingScrollView)
            let area = NSRect(x: 0, y: 0, width: controller.sidebarWidth, height: bounds.height)
            let listRep = try XCTUnwrap(scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds))
            scroll.cacheDisplay(in: scroll.bounds, to: listRep)
            side.view.layoutSubtreeIfNeeded()
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            window.effectiveAppearance.performAsCurrentDrawingAppearance {
                (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
                area.fill()
            }
            listRep.draw(in: area, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: directory.appendingPathComponent("task9-\(name)-\(dark ? "dark" : "light").png"))
        }
    }
}
