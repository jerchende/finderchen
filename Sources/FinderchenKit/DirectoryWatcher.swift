import CoreServices
import Foundation

/// Something that watches a folder and can be told to stop. Lets tests replace the real watcher.
protocol FolderWatching: AnyObject {
    func stop()
}

/// Reports changes directly inside one folder (FSEvents, 0.2 s coalescing).
/// Events of subfolders are ignored. Root changes and dropped or coalesced events are reported.
/// `onChange` runs on a private queue. After `stop()` returns no callback is delivered;
/// never call `stop()` from inside `onChange`.
public final class DirectoryWatcher: FolderWatching {
    private final class Context {
        let folderPath: String
        let onChange: @Sendable () -> Void
        let lock = NSLock()
        var stopped = false
        /// Resolved lazily on the watcher queue, so creating a watcher touches no file.
        var realPath: String?

        init(folderPath: String, onChange: @escaping @Sendable () -> Void) {
            self.folderPath = folderPath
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

        func isDirectChange(at path: String) -> Bool {
            let event = Self.trimmed(path)
            if event.caseInsensitiveCompare(Self.trimmed(folderPath)) == .orderedSame { return true }
            if realPath == nil {
                realPath = Self.resolve(folderPath)
            }
            return event.caseInsensitiveCompare(Self.trimmed(realPath ?? folderPath)) == .orderedSame
        }

        private static func trimmed(_ path: String) -> String {
            path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }

        private static func resolve(_ path: String) -> String {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            return realpath(path, &buffer) == nil ? path : String(cString: buffer)
        }
    }

    private static let loudFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagEventIdsWrapped)

    private let context: Context
    private let queue = DispatchQueue(label: "net.erchen.finderchen.directory-watcher")
    private var stream: FSEventStreamRef?

    public init(folder: URL, onChange: @escaping @Sendable () -> Void) {
        context = Context(folderPath: folder.path, onChange: onChange)

        var streamContext = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(context).toOpaque(),
            retain: nil,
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
            var changed = false
            for index in 0..<count {
                if eventFlags[index] & DirectoryWatcher.loudFlags != 0
                    || (index < paths.count && context.isDirectChange(at: paths[index])) {
                    changed = true
                    break
                }
            }
            if changed { context.onChange() }
        }
        guard let created = FSEventStreamCreate(
            nil, callback, &streamContext, [folder.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
        else {
            Unmanaged.passUnretained(context).release()
            return
        }
        stream = created
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
    }

    deinit {
        stop()
    }

    /// Safe to call more than once. Waits for a callback that is running right now.
    public func stop() {
        guard context.markStopped() else { return }
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        queue.sync {}
    }
}
