import Foundation
import UniformTypeIdentifiers

/// Makes an application the default for file types, one change after the other: the system may ask the user about each
/// type, and its question can stay open for as long as the user likes. One for the whole app.
public actor DefaultAppChange {
    public enum Result: Equatable, Sendable {
        case changed
        /// It was the default before; the system was not asked.
        case alreadySet
        /// The default is the one from before, if there was one: the user kept it, or the change failed.
        case unchanged(AppInfo?)
        /// Neither the chosen one nor the one from before: something else changed it meanwhile. With the default there
        /// is now, if any.
        case other(AppInfo?)
    }

    public struct TypeResult: Equatable, Sendable {
        public var type: UTType
        public var result: Result

        public init(type: UTType, result: Result) {
            self.type = type
            self.result = result
        }
    }

    public struct Outcome: Equatable, Sendable {
        /// One for each type, in the order asked for.
        public var results: [TypeResult]
        /// Files that may still open with an application of their own: that choice could not be removed or not be
        /// looked for, or there was no answer in time.
        public var keptOverrides: [URL]

        public init(results: [TypeResult], keptOverrides: [URL]) {
            self.results = results
            self.keptOverrides = keptOverrides
        }
    }

    private let registry: any AppRegistry
    private let removeOverride: @Sendable (URL) -> Bool
    private var isRunning = false
    /// The changes that wait for their turn, the oldest first.
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// How many changes wait for their turn, for tests.
    var waitingCount: Int { waiting.count }

    public init(
        registry: any AppRegistry, removeOverride: @escaping @Sendable (URL) -> Bool = DefaultAppChange.removeOverride
    ) {
        self.registry = registry
        self.removeOverride = removeOverride
    }

    /// Makes `app` the default for each of `types` and returns after the user has answered every question. A refused
    /// type does not stop the next one. `files` whose type opens with `app` then lose the application chosen for them
    /// alone, which would win over the default; also when the default was right already. That may meet a slow volume,
    /// so it holds no other change and gets no more than `timeLimit`. `answered` is called before it, after the
    /// system's last answer.
    public func run(
        _ app: AppInfo, types: [UTType], files: [(url: URL, type: UTType)], timeLimit: TimeInterval,
        answered: @Sendable () async -> Void = {}
    ) async -> Outcome {
        await takeTurn()
        var results: [TypeResult] = []
        for type in types { results.append(TypeResult(type: type, result: await change(type, to: app))) }
        endTurn()
        await answered()
        let settled = Set(results.filter { $0.result == .changed || $0.result == .alreadySet }.map(\.type))
        let affected = files.filter { settled.contains($0.type) }.map(\.url)
        return Outcome(results: results, keptOverrides: await removeOverrides(of: affected, timeLimit: timeLimit))
    }

    // MARK: - One at a time

    /// Runs `work`, which may let the system ask about a default application, when no other change is under way; the
    /// next one waits for its end. `work` must not start a change here: that would wait for itself.
    func alone<T: Sendable>(_ work: @Sendable () async -> T) async -> T {
        await takeTurn()
        let result = await work()
        endTurn()
        return result
    }

    /// An actor takes the next call while one waits for the system, so the order needs a queue of its own.
    private func takeTurn() async {
        guard isRunning else {
            isRunning = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the turn to the next change; `isRunning` stays true then, so that no other one comes between.
    private func endTurn() {
        if waiting.isEmpty { isRunning = false } else { waiting.removeFirst().resume() }
    }

    // MARK: - One type

    private func change(_ type: UTType, to app: AppInfo) async -> Result {
        let before = registry.defaultApp(for: type)
        if let before, Self.isSame(before, app) { return .alreadySet }
        // The error does not count: what is true is what the registry says afterwards.
        try? await registry.setDefault(app.url, for: type)
        let now = registry.defaultApp(for: type)
        if let now, Self.isSame(now, app) { return .changed }
        let isUnchanged = if let before, let now { Self.isSame(now, before) } else { before == nil && now == nil }
        return isUnchanged ? .unchanged(now) : .other(now)
    }

    /// The same place, or the same identifier and version: the system may report one application under two paths, and
    /// two versions of one are different choices.
    private static func isSame(_ one: AppInfo, _ other: AppInfo) -> Bool {
        if one.url.path == other.url.path { return true }
        return one.bundleID != nil && one.bundleID == other.bundleID && one.version == other.version
    }

    // MARK: - The choice stored at a file

    /// The files whose choice is not known to be gone; the first of the end of the work and the time limit answers.
    private final class Removal: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [URL] = []
        private var open: ArraySlice<URL>
        private var continuation: CheckedContinuation<[URL], Never>?

        init(_ files: [URL], _ continuation: CheckedContinuation<[URL], Never>) {
            open = files[...]
            self.continuation = continuation
        }

        /// The answer for the next file, in the order of the files.
        func answered(removed: Bool) {
            lock.lock()
            defer { lock.unlock() }
            let file = open.removeFirst()
            if !removed { kept.append(file) }
        }

        func end() {
            lock.lock()
            let waiting = continuation
            continuation = nil
            let result = kept + open
            lock.unlock()
            waiting?.resume(returning: result)
        }
    }

    /// Returns those that failed or did not answer in time; the work on them goes on. On a thread of its own: a slow
    /// volume must not hold one the actors share.
    private func removeOverrides(of files: [URL], timeLimit: TimeInterval) async -> [URL] {
        guard !files.isEmpty else { return [] }
        let remove = removeOverride
        return await withCheckedContinuation { continuation in
            let removal = Removal(files, continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                for file in files { removal.answered(removed: remove(file)) }
                removal.end()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeLimit) { removal.end() }
        }
    }

    private static let overrideAttribute = "com.apple.LaunchServices.OpenWith"

    /// Removes the application chosen for this file alone; of a link its own, never its target's. True when there is
    /// none afterwards. Reads and writes the file system: only called off the main thread.
    @Sendable public static func removeOverride(_ file: URL) -> Bool {
        let path = file.path
        // Looked for first: removing nothing from a write-protected file is an error as well.
        if getxattr(path, overrideAttribute, nil, 0, 0, XATTR_NOFOLLOW) < 0, isAbsence(errno) { return true }
        return removexattr(path, overrideAttribute, XATTR_NOFOLLOW) == 0 || isAbsence(errno)
    }

    /// Errors that mean there is no such attribute: none at the file, none on this kind of volume, or no file.
    private static func isAbsence(_ code: Int32) -> Bool {
        [ENOATTR, ENOTSUP, ENOENT, ENOTDIR].contains(code)
    }
}
