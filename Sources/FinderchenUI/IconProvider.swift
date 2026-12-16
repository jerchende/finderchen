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
    private lazy var folderIcon = Self.render(NSWorkspace.shared.icon(for: .folder))
    private lazy var fileIcon = Self.render(NSWorkspace.shared.icon(for: .data))
    private lazy var packageIcon = Self.render(NSWorkspace.shared.icon(for: .package))

    init(cacheLimit: Int = 1000, backlogLimit: Int = 64) {
        realIcons.countLimit = cacheLimit
        self.backlogLimit = backlogLimit
    }

    /// The icon to show at once. `update` is called on the main thread with the real icon of a
    /// folder or package if that differs from the returned one; the caller has to ignore it
    /// when its row shows something else by then.
    func icon(for item: FileItem, in folder: URL, update: @escaping (NSImage) -> Void) -> NSImage {
        let placeholder = typeIcon(for: item)
        guard item.kind != .file else { return placeholder }
        let path = Self.path(of: item, in: folder)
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

    private func typeIcon(for item: FileItem) -> NSImage {
        let ext = Self.fileExtension(of: item.name)
        switch item.kind {
        case .folder: return folderIcon
        case .package where ext.isEmpty: return packageIcon
        case .file where ext.isEmpty: return fileIcon
        default: break
        }
        if let cached = typeIcons[ext] { return cached }
        let image = UTType(filenameExtension: ext).map { Self.render(NSWorkspace.shared.icon(for: $0)) } ?? fileIcon
        typeIcons[ext] = image
        return image
    }

    private func startWorker() {
        let backlog = backlog
        queue.async { [weak self] in
            while let path = backlog.pop() {
                let delivery = Delivery(path: path, image: Self.render(NSWorkspace.shared.icon(forFile: path)))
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

    /// Draws `source` into a bitmap of 16 pt at 1x and 2x. System icons render lazily, when they
    /// are first drawn; the returned image holds only pixels, so drawing it on the main thread
    /// is cheap. Safe to call off the main thread.
    nonisolated static func render(_ source: NSImage) -> NSImage {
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

    private static func fileExtension(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...]).lowercased()
    }
}
