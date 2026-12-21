import AppKit
import FinderchenKit
import UniformTypeIdentifiers

/// Icons for the list. Type icons come from the file extension alone and are cached by it;
/// folders and packages may have their own icon, which needs a file access, so that one is
/// loaded and rendered on a background queue and delivered later. One provider serves all
/// windows with one worker: what the front window shows is loaded first, then what other windows
/// show, then what windows nobody sees ask for. A cached real icon is only refreshed after the
/// cache evicted it, so a folder whose icon changed shows the old one until then.
@MainActor
final class IconProvider {
    /// Who asks: one window's list. Requests without one share a lane of their own.
    typealias Requester = ObjectIdentifier
    private nonisolated static let anonymous = ObjectIdentifier(IconProvider.self)

    /// The waiting requests, one lane per requester, newest first; older ones of a lane are dropped once more than
    /// `limit` wait, so rows that scrolled by long ago never pile up work, and a window that scrolls fast cannot push
    /// the requests of another one out. The worker takes from the front lane first, then from the lanes of windows
    /// that are seen (the one served longest ago first), then from the rest. Work per request does not depend on
    /// the number of rows, only on the number of windows.
    private final class Backlog: @unchecked Sendable {
        private let lock = NSLock()
        private var lanes: [Requester: [String]] = [:]
        private var servedAt: [Requester: Int] = [:]
        private var unseen: Set<Requester> = []
        private var front: Requester?
        private var tick = 0
        private var draining = false

        /// Returns the dropped paths and whether the caller has to start the worker.
        func push(_ path: String, from requester: Requester, limit: Int) -> (dropped: [String], start: Bool) {
            lock.lock()
            defer { lock.unlock() }
            var stack = lanes[requester] ?? []
            stack.append(path)
            var dropped: [String] = []
            if stack.count > limit {
                dropped = Array(stack[0..<(stack.count - limit)])
                stack.removeFirst(stack.count - limit)
            }
            lanes[requester] = stack
            let start = !draining
            draining = true
            return (dropped, start)
        }

        func pop() -> String? {
            lock.lock()
            defer { lock.unlock() }
            var best: (requester: Requester, rank: Int, served: Int)?
            for (requester, stack) in lanes where !stack.isEmpty {
                let rank = requester == front ? 0 : (unseen.contains(requester) ? 2 : 1)
                let served = servedAt[requester] ?? 0
                if let current = best, (current.rank, current.served) <= (rank, served) { continue }
                best = (requester, rank, served)
            }
            guard let best, let path = lanes[best.requester]?.popLast() else {
                draining = false
                return nil
            }
            tick += 1
            servedAt[best.requester] = tick
            return path
        }

        func setFront(_ requester: Requester?) {
            lock.lock()
            front = requester
            lock.unlock()
        }

        func setSeen(_ requester: Requester, _ seen: Bool) {
            lock.lock()
            if seen { unseen.remove(requester) } else { unseen.insert(requester) }
            lock.unlock()
        }

        /// Takes a lane away; what waited in it is not loaded.
        func remove(_ requester: Requester) {
            lock.lock()
            lanes[requester] = nil
            servedAt[requester] = nil
            unseen.remove(requester)
            if front == requester { front = nil }
            lock.unlock()
        }
    }

    /// An `NSCache` may be used from any thread.
    private struct SharedCache: @unchecked Sendable {
        let cache: NSCache<NSString, NSImage>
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
    private var waiting: [String: [(requester: Requester, update: (NSImage) -> Void)]] = [:]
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
    ///
    /// `requester` is the list that asks; it decides in which order the requests of all windows are served.
    func icon(
        for item: FileItem, in folder: URL, appearance: NSAppearance, requester: Requester? = nil,
        update: @escaping (NSImage) -> Void
    ) -> NSImage {
        let dark = Self.isDark(appearance)
        let placeholder = typeIcon(for: item, dark: dark)
        guard item.kind != .file else { return placeholder }
        let path = (dark ? "D:" : "L:") + Self.path(of: item, in: folder)
        if let cached = realIcons.object(forKey: path as NSString) { return cached }
        let asker = requester ?? Self.anonymous
        let known = waiting[path]?.contains { $0.requester == asker } == true
        waiting[path, default: []].append((asker, update))
        // Another window asking for the same path is queued in its own lane as well; the worker skips what is
        // cached by the time it gets there.
        if known { return placeholder }
        let (dropped, start) = backlog.push(path, from: asker, limit: backlogLimit)
        for path in dropped { drop(path, of: asker) }
        if start { startWorker() }
        return placeholder
    }

    /// The window in front: its requests go first. Nil when none of ours is.
    func setFront(_ requester: Requester?) { backlog.setFront(requester) }

    /// Whether the window of `requester` is seen at all; what unseen windows ask for goes last.
    func setSeen(_ requester: Requester, _ seen: Bool) { backlog.setSeen(requester, seen) }

    /// A window is gone: nothing more is loaded for it and none of its callbacks is called.
    func forget(_ requester: Requester) {
        backlog.remove(requester)
        for path in Array(waiting.keys) { drop(path, of: requester) }
    }

    private func drop(_ path: String, of requester: Requester) {
        guard var callbacks = waiting[path] else { return }
        callbacks.removeAll { $0.requester == requester }
        waiting[path] = callbacks.isEmpty ? nil : callbacks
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
        let cache = SharedCache(cache: realIcons)
        queue.async { [weak self] in
            while let key = backlog.pop() {
                // Asked by several windows and already delivered to all of them.
                if cache.cache.object(forKey: key as NSString) != nil { continue }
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
        for callback in callbacks { callback.update(delivery.image) }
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

    /// By the row's key: a search hit lies below `folder`, not in it.
    private static func path(of item: FileItem, in folder: URL) -> String {
        let base = folder.path
        return base.hasSuffix("/") ? base + item.key : base + "/" + item.key
    }
}
