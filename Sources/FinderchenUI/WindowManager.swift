import AppKit
import FinderchenKit

/// Owns all browser windows: opens, restores and saves them.
@MainActor
final class WindowManager {
    private static let cascadeOffset: CGFloat = 24

    private(set) var controllers: [BrowserWindowController] = []
    private let services: Services
    /// Tests turn this off so that no window ever appears.
    private let showsWindows: Bool
    private var isRestoring = false
    private var isQuitting = false

    init(services: Services, showsWindows: Bool = true) {
        self.services = services
        self.showsWindows = showsWindows
    }

    // MARK: - Opening

    @discardableResult
    func newWindow(at folder: URL, select: Set<String> = [], frame: NSRect? = nil) -> BrowserWindowController {
        let controller = BrowserWindowController(folder: folder, select: select, services: services)
        controller.onStateChange = { [weak self] _ in self?.saveState() }
        controller.onOpenInNewWindow = { [weak self] url in self?.newWindow(at: url) }
        controller.onSortChange = { [weak self] source, folder in
            guard let self else { return }
            for other in controllers where other !== source { other.syncSort(of: folder) }
        }
        controller.onViewSettingsChange = { [weak self] in
            self?.controllers.forEach { $0.applyViewSettings() }
        }
        controller.onClose = { [weak self] closed in self?.closed(closed) }
        if let window = controller.window {
            window.setFrame(frame ?? nextFrame(size: window.frame.size), display: false)
        }
        controllers.append(controller)
        if showsWindows { controller.showWindow(nil) }
        saveState()
        return controller
    }

    /// Offset a little from the newest window, wrapping to the top left of the screen when it
    /// would leave the screen.
    private func nextFrame(size: NSSize) -> NSRect {
        let screens = Self.screenFrames()
        guard let last = controllers.last?.window?.frame else {
            let area = screens.first ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            return NSRect(
                x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        }
        let moved = NSRect(
            x: last.minX + Self.cascadeOffset, y: last.minY - Self.cascadeOffset, width: last.width, height: last.height)
        let area = screens.first { $0.intersects(last) } ?? screens.first ?? moved
        if area.contains(moved) { return moved }
        return NSRect(x: area.minX + 40, y: area.maxY - last.height - 40, width: last.width, height: last.height)
    }

    // MARK: - Restoring and saving

    /// Opens the windows of the last run; none saved means one window with the home folder.
    /// Folders that are gone open as the nearest one above that exists (the model does that).
    func restore() {
        let saved = services.windows.value
        isRestoring = true
        defer {
            isRestoring = false
            saveState()
        }
        guard !saved.isEmpty else {
            newWindow(at: services.home)
            return
        }
        for entry in saved {
            let controller = newWindow(at: entry.folder)
            if let window = controller.window {
                window.setFrame(from: entry.frame)
                window.setFrame(Self.fit(window.frame, onto: Self.screenFrames()), display: false)
            }
        }
    }

    func saveState() {
        guard !isRestoring, !isQuitting else { return }
        services.windows.value = controllers.compactMap { controller in
            guard let window = controller.window else { return nil }
            return SavedWindow(folder: controller.model.requestedFolder, frame: window.frameDescriptor)
        }
    }

    /// Writes the state and keeps it: windows that close from now on belong to quitting.
    func prepareForQuit() {
        saveState()
        isQuitting = true
        services.windows.flush()
    }

    private func closed(_ controller: BrowserWindowController) {
        controllers.removeAll { $0 === controller }
        saveState()
    }

    // MARK: - Volumes

    /// Sends every window that shows something on the volume to the home folder and returns once
    /// they have let go of it, so that the volume can be ejected.
    func leaveVolume(_ volume: URL) async {
        let affected = controllers
        for controller in affected { await controller.leave(volume, home: services.home) }
    }

    // MARK: - Screens

    private static func screenFrames() -> [NSRect] {
        NSScreen.screens.map(\.visibleFrame)
    }

    /// A frame that is not on any screen (a screen was unplugged) is moved onto the first one,
    /// and made smaller if it does not fit.
    static func fit(_ frame: NSRect, onto screens: [NSRect]) -> NSRect {
        guard let first = screens.first else { return frame }
        let minimum = NSSize(width: 100, height: 40)
        let reachable = screens.contains {
            let overlap = $0.intersection(frame)
            return overlap.width >= minimum.width && overlap.height >= minimum.height
        }
        if reachable { return frame }
        let width = min(frame.width, first.width)
        let height = min(frame.height, first.height)
        return NSRect(x: first.midX - width / 2, y: first.midY - height / 2, width: width, height: height)
    }
}
