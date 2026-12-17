import AppKit
import FinderchenKit
import UniformTypeIdentifiers

/// Icons for the list. Type icons come from the file extension alone and are cached by it;
/// folders and packages may have their own icon, which needs a file access, so that one is
/// loaded and rendered on a background queue and delivered later. One provider can serve all
/// windows. A cached real icon is only refreshed after the cache evicted it, so a folder whose
/// icon changed shows the old one until then.
@MainActor
final class IconProvider {
    /// Newest requests first; older ones are dropped once more than `limit` wait, so rows that
    /// scrolled by long ago never pile up work.
    private final class Backlog: @unchecked Sendable {
        private let lock = NSLock()
        private var stack: [String] = []
        private var draining = false

        /// Returns the dropped paths and whether the caller has to start the worker.
        func push(_ path: String, limit: Int) -> (dropped: [String], start: Bool) {
            lock.lock()
            defer { lock.unlock() }
            stack.append(path)
            var dropped: [String] = []
            if stack.count > limit {
                dropped = Array(stack[0..<(stack.count - limit)])
                stack.removeFirst(stack.count - limit)
            }
            let start = !draining
            draining = true
            return (dropped, start)
        }

        func pop() -> String? {
            lock.lock()
            defer { lock.unlock() }
            guard let path = stack.popLast() else {
                draining = false
                return nil
            }
            return path
        }
    }

    private struct Delivery: @unchecked Sendable {
        let path: String
        let image: NSImage
    }

    nonisolated static let size = NSSize(width: 16, height: 16)

    private let backlogLimit: Int
    private let backlog = Backlog()
    private let queue = DispatchQueue(label: "net.erchen.finderchen.icons", qos: .userInitiated)
    private let realIcons = NSCache<NSString, NSImage>()
    private var typeIcons: [String: NSImage] = [:]
    private var waiting: [String: [(NSImage) -> Void]] = [:]
    /// Loads the icon of one path, on the worker's queue. Tests hold the worker here.
    private let load: @Sendable (String) -> NSImage

    init(
        cacheLimit: Int = 1000, backlogLimit: Int = 64,
        load: @escaping @Sendable (String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) }
    ) {
        realIcons.countLimit = cacheLimit
        self.backlogLimit = backlogLimit
        self.load = load
    }

    /// The icon to show at once. `update` is called on the main thread with the real icon of a
    /// folder or package if that differs from the returned one; the caller has to ignore it
    /// when its row shows something else by then.
    ///
    /// Icons are rendered under the light or the dark appearance of `appearance`, and both
    /// variants are cached apart.
    func icon(for item: FileItem, in folder: URL, appearance: NSAppearance, update: @escaping (NSImage) -> Void) -> NSImage {
        let dark = Self.isDark(appearance)
        let placeholder = typeIcon(for: item, dark: dark)
        guard item.kind != .file else { return placeholder }
        let path = (dark ? "D:" : "L:") + Self.path(of: item, in: folder)
        if let cached = realIcons.object(forKey: path as NSString) { return cached }
        if waiting[path] != nil {
            waiting[path]?.append(update)
            return placeholder
        }
        waiting[path] = [update]
        let (dropped, start) = backlog.push(path, limit: backlogLimit)
        for path in dropped { waiting[path] = nil }
        if start { startWorker() }
        return placeholder
    }

    /// Number of requests that have not been answered yet.
    var pendingCount: Int { waiting.count }

    nonisolated static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private func typeIcon(for item: FileItem, dark: Bool) -> NSImage {
        let ext = fileExtension(of: item.name)
        let name: String
        switch item.kind {
        case .folder: name = "\0folder"
        case .package where ext.isEmpty: name = "\0package"
        case _ where ext.isEmpty: name = "\0file"
        default: name = ext
        }
        let key = (dark ? "D:" : "L:") + name
        if let cached = typeIcons[key] { return cached }
        let source: NSImage
        switch name {
        case "\0folder": source = NSWorkspace.shared.icon(for: .folder)
        case "\0package": source = NSWorkspace.shared.icon(for: .package)
        case "\0file": source = NSWorkspace.shared.icon(for: .data)
        default: source = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
        let image = Self.render(source, dark: dark)
        typeIcons[key] = image
        return image
    }

    private func startWorker() {
        let backlog = backlog
        let load = load
        queue.async { [weak self] in
            while let key = backlog.pop() {
                let dark = key.hasPrefix("D")
                let image = Self.render(load(String(key.dropFirst(2))), dark: dark)
                let delivery = Delivery(path: key, image: image)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.deliver(delivery) }
                }
            }
        }
    }

    private func deliver(_ delivery: Delivery) {
        realIcons.setObject(delivery.image, forKey: delivery.path as NSString)
        let callbacks = waiting.removeValue(forKey: delivery.path) ?? []
        for callback in callbacks { callback(delivery.image) }
    }

    /// Draws `source` under the light or dark appearance into a bitmap of 16 pt at 1x and 2x. System icons render lazily, when they
    /// are first drawn; the returned image holds only pixels, so drawing it on the main thread
    /// is cheap. Safe to call off the main thread.
    nonisolated static func render(_ source: NSImage, dark: Bool) -> NSImage {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        var result = NSImage(size: size)
        appearance?.performAsCurrentDrawingAppearance { result = drawBitmaps(source) }
        return result
    }

    private nonisolated static func drawBitmaps(_ source: NSImage) -> NSImage {
        let result = NSImage(size: size)
        for scale in 1...2 {
            let pixels = Int(size.width) * scale
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            else { continue }
            // The size has to be set before the context exists, or it draws in pixels.
            rep.size = size
            guard let context = NSGraphicsContext(bitmapImageRep: rep) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            source.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            result.addRepresentation(rep)
        }
        return result
    }

    private static func path(of item: FileItem, in folder: URL) -> String {
        let base = folder.path
        return base.hasSuffix("/") ? base + item.name : base + "/" + item.name
    }
}
