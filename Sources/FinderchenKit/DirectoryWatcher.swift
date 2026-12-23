import CoreServices
import Foundation
import os

/// Something that watches a folder and can be told to stop. Lets tests replace the real watcher.
protocol FolderWatching: AnyObject {
    func stop()
}

/// Paths the system can watch. It refuses a longer one, and closes file descriptor 0 when it does, whatever is open
/// under that number by then: it must never be given such a path.
enum WatchablePath {
    /// The system measures the path with its characters decomposed ("ä" as "a" and the dots).
    static func isAccepted(_ path: String) -> Bool {
        max(path.utf8.count, path.decomposedStringWithCanonicalMapping.utf8.count) < Int(PATH_MAX)
    }
}

/// Reports changes directly inside one folder (FSEvents, 0.2 s coalescing).
/// Events of subfolders are ignored. Root changes and dropped events are reported; a request to
/// rescan subfolders only counts when it concerns the folder itself or one of its ancestors.
/// `init` resolves the real path and starts the stream: call it off the main thread.
/// `stop()` returns at once (it never waits); callbacks after it are ignored.
public final class DirectoryWatcher: FolderWatching {
    private final class Context {
        let folderPaths: [String]
        let onChange: @Sendable () -> Void
        let lock = NSLock()
        var stopped = false
        /// Only touched by the creating thread before the start and then by the watcher queue.
        var stream: FSEventStreamRef?

        init(folderPaths: [String], onChange: @escaping @Sendable () -> Void) {
            self.folderPaths = folderPaths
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

    private static let log = Logger(subsystem: "net.erchen.finderchen", category: "DirectoryWatcher")

    private static let droppedFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped)

    /// Whether one event means "something changed directly in the folder". Pure, so tests can
    /// call it. `folderPaths` are the folder as given and as resolved.
    static func isRelevant(eventPath: String, flags: FSEventStreamEventFlags, folderPaths: [String]) -> Bool {
        if flags & droppedFlags != 0 { return true }
        let event = trimmed(eventPath).lowercased()
        let folders = folderPaths.map { trimmed($0).lowercased() }
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
            return folders.contains { $0 == event || event == "/" || $0.hasPrefix(event + "/") }
        }
        return folders.contains(event)
    }

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func resolve(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        return realpath(path, &buffer) == nil ? path : String(cString: buffer)
    }

    private let context: Context
    private let queue = DispatchQueue(label: "net.erchen.finderchen.directory-watcher")

    public init(folder: URL, onChange: @escaping @Sendable () -> Void) {
        let real = Self.resolve(folder.path)
        context = Context(folderPaths: real == folder.path ? [real] : [folder.path, real], onChange: onChange)

        guard WatchablePath.isAccepted(folder.path) else {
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
            for index in 0..<min(count, paths.count)
            where DirectoryWatcher.isRelevant(
                eventPath: paths[index], flags: eventFlags[index], folderPaths: context.folderPaths) {
                context.onChange()
                return
            }
        }
        guard let created = FSEventStreamCreate(
            nil, callback, &streamContext, [folder.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
        else {
            Self.log.error("could not create the folder watcher")
            return
        }
        context.stream = created
        FSEventStreamSetDispatchQueue(created, queue)
        if !FSEventStreamStart(created) {
            Self.log.error("could not start the folder watcher")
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
