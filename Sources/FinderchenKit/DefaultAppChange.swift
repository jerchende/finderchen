import Foundation
import UniformTypeIdentifiers

/// Makes an application the default for file types, one change after the other: the system may ask the user about each
/// type, and its question can stay open for as long as the user likes. One for the whole app.
public actor DefaultAppChange {
    public enum Result: Equatable, Sendable {
        case changed
        /// It was the default before; the system was not asked.
        case alreadySet
        /// Not the default afterwards: the user kept the old one, or it failed. With the default there is now, if any.
        case unchanged(AppInfo?)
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
        /// Files that may still open with an application of their own, because that choice could not be removed.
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

    /// Makes `app` the default for each of `types` and returns when the user has answered every question. A refused
    /// type does not stop the next one. `files` whose type opens with `app` then lose the application chosen for them
    /// alone, which would win over the default; also when the default was right already.
    public func run(_ app: AppInfo, types: [UTType], files: [URL]) async -> Outcome {
        await takeTurn()
        defer { endTurn() }
        var results: [TypeResult] = []
        for type in types { results.append(TypeResult(type: type, result: await change(type, to: app))) }
        let settled = Set(results.filter { $0.result == .changed || $0.result == .alreadySet }.map(\.type))
        let affected = files.filter { file in Self.type(of: file, among: types).map(settled.contains) ?? false }
        return Outcome(results: results, keptOverrides: await removeOverrides(of: affected))
    }

    // MARK: - One at a time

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
        if let now = registry.defaultApp(for: type), Self.isSame(now, app) { return .alreadySet }
        // The error does not count: what is true is what the registry says afterwards.
        try? await registry.setDefault(app.url, for: type)
        let now = registry.defaultApp(for: type)
        if let now, Self.isSame(now, app) { return .changed }
        return .unchanged(now)
    }

    /// By identifier; by path when one of them has none.
    private static func isSame(_ one: AppInfo, _ other: AppInfo) -> Bool {
        if let id = one.bundleID, let otherID = other.bundleID { return id == otherID }
        return one.url.path == other.url.path
    }

    // MARK: - The choice stored at a file

    /// Which of `types` a file counts as, by its extension. The address of a link to a package looks like that of a
    /// file, so a file that is none of `types` is looked for among the packages too.
    private static func type(of file: URL, among types: [UTType]) -> UTType? {
        let ext = fileExtension(of: file.lastPathComponent)
        let kinds = file.hasDirectoryPath ? [true] : [false, true]
        return kinds.map { AppChoices.type(forExtension: ext, isPackage: $0) }.first(where: types.contains)
    }

    /// Returns those that failed. On a thread of its own: a slow volume must not hold one the actors share.
    private func removeOverrides(of files: [URL]) async -> [URL] {
        guard !files.isEmpty else { return [] }
        let remove = removeOverride
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: files.filter { !remove($0) })
            }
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
