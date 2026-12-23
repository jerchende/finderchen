import CoreServices
import Foundation
import os

/// What changed below the start folder of a search.
public enum TreeChange: Equatable, Sendable {
    /// The contents of these folders changed (`location`s, "" is the start folder), each named once.
    case folders([String])
    /// Events were lost or a folder must be read with everything below it: search again.
    case rescan
    /// The start folder itself was moved, renamed or deleted.
    case rootChanged
}

/// Reports changes anywhere below a folder (FSEvents, 0.2 s coalescing), as the locations of the folders whose contents
/// changed. Shaped like `DirectoryWatcher`: `init` resolves the real path and starts the stream, so call it off the
/// main thread; `stop()` returns at once (it never waits); callbacks after it are ignored.
public final class TreeWatcher: FolderWatching {
    private final class Context {
        /// The start folder as given and as resolved, as lower-cased parts.
        let rootParts: [[String]]
        let onChange: @Sendable (TreeChange) -> Void
        let lock = NSLock()
        var stopped = false
        /// Only touched by the creating thread before the start and then by the watcher queue.
        var stream: FSEventStreamRef?

        init(rootParts: [[String]], onChange: @escaping @Sendable (TreeChange) -> Void) {
            self.rootParts = rootParts
            self.onChange = onChange
        }

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }

        func markStopped() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if stopped { return false }
            stopped = true
            return true
        }

        func tearDown() {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    private static let log = Logger(subsystem: "net.erchen.finderchen", category: "TreeWatcher")

    private static let lostFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagMustScanSubDirs)

    /// The parts of a path, split at every "/" scalar, without empty ones.
    static func parts(of path: String) -> [String] {
        path.unicodeScalars.split(separator: "/").map { String($0) }
    }

    /// What one delivery of events means. Pure, so tests can call it. `rootParts` are the start folder as given and as
    /// resolved, lower-cased (`parts(of:)`); the start folder's own part of an event path compares without case, the
    /// rest is kept as the event names it.
    static func change(
        for events: [(path: String, flags: FSEventStreamEventFlags)], rootParts: [[String]]
    ) -> TreeChange? {
        var locations: [String] = []
        var seen = Set<String>()
        var rescan = false
        for event in events {
            if event.flags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0 { return .rootChanged }
            let path = parts(of: event.path)
            let lowered = path.map { $0.lowercased() }
            let below = rootParts.lazy.compactMap { root -> [String]? in
                lowered.starts(with: root) ? Array(path.dropFirst(root.count)) : nil
            }.first
            if event.flags & lostFlags != 0 {
                // A folder to scan again: it matters when it holds the start folder or lies below it.
                let above = rootParts.contains { $0.starts(with: lowered) }
                if event.flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) == 0
                    || above || below != nil {
                    rescan = true
                }
                continue
            }
            guard let below else { continue }
            let location = below.joined(separator: "/")
            if seen.insert(location).inserted { locations.append(location) }
        }
        if rescan { return .rescan }
        return locations.isEmpty ? nil : .folders(locations)
    }

    private static func resolve(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        return realpath(path, &buffer) == nil ? path : String(cString: buffer)
    }

    private let context: Context
    private let queue = DispatchQueue(label: "net.erchen.finderchen.tree-watcher")

    public init(root: URL, onChange: @escaping @Sendable (TreeChange) -> Void) {
        let real = Self.resolve(root.path)
        let paths = real == root.path ? [real] : [root.path, real]
        context = Context(rootParts: paths.map { Self.parts(of: $0).map { $0.lowercased() } }, onChange: onChange)

        guard WatchablePath.isAccepted(root.path) else {
            Self.log.error("the path is too long to be watched")
            return
        }

        // The stream takes its own reference and drops it, also when it cannot be created: nothing to balance here.
        var streamContext = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(context).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<Context>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                if let info { Unmanaged<Context>.fromOpaque(info).release() }
            },
            copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagUseCFTypes)
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let context = Unmanaged<Context>.fromOpaque(info).takeUnretainedValue()
            guard !context.isStopped else { return }
            let paths = unsafeBitCast(eventPaths, to: CFArray.self) as? [String] ?? []
            let events = (0..<min(count, paths.count)).map { (path: paths[$0], flags: eventFlags[$0]) }
            if let change = TreeWatcher.change(for: events, rootParts: context.rootParts) {
                context.onChange(change)
            }
        }
        guard let created = FSEventStreamCreate(
            nil, callback, &streamContext, [root.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
        else {
            Self.log.error("could not create the tree watcher")
            return
        }
        context.stream = created
        FSEventStreamSetDispatchQueue(created, queue)
        if !FSEventStreamStart(created) {
            Self.log.error("could not start the tree watcher")
            let context = context
            queue.async { context.tearDown() }
        }
    }

    deinit {
        stop()
    }

    /// Safe to call more than once; never waits.
    public func stop() {
        guard context.markStopped() else { return }
        let context = context
        queue.async { context.tearDown() }
    }
}
