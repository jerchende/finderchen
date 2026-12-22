import Foundation

/// Moves an item to the Trash. A protocol so tests never touch the user's Trash.
public protocol Trasher: Sendable {
    /// Returns where the item landed in the Trash.
    func trash(_ url: URL) throws -> URL
}

/// The real Trash. Under XCTest nothing is moved: reaching it counts in `reachedUnderTests`, which the test bundles
/// check after every test; tests give `trashItem` a recorder instead.
public struct SystemTrasher: Trasher {
    private static let reached = ReachCounter()
    /// How often the real Trash was asked for under XCTest, where nothing is moved.
    static var reachedUnderTests: Int { reached.value }

    /// `FileManager.trashItem`: the URL it gets, the place it reports.
    private let trashItem: @Sendable (URL) throws -> URL?
    /// The folder `trashItem` uses for an item, asked for only where the volume keeps attributes in files.
    private let trashFolder: @Sendable (URL) -> URL?
    private let keepsAttributesInFiles: @Sendable (String) -> Bool

    /// The Trash of the item's volume; `nil` when there is none yet.
    static let systemTrashFolder: @Sendable (URL) -> URL? = {
        try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: $0, create: false)
    }

    public init() {
        self.init(trashFolder: { SystemFinder.isUnderTests ? nil : Self.systemTrashFolder($0) }, trashItem: { url in
            guard !SystemFinder.isUnderTests else {
                Self.reached.increment()
                throw FileFailure(url: url, reason: .other(0))
            }
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            return result as URL?
        })
    }

    init(
        trashFolder: @escaping @Sendable (URL) -> URL? = { _ in nil },
        keepsAttributesInFiles: @escaping @Sendable (String) -> Bool = { OperationEnvironment.filesHoldAttributes(in: $0) },
        trashItem: @escaping @Sendable (URL) throws -> URL?
    ) {
        self.trashFolder = trashFolder
        self.keepsAttributesInFiles = keepsAttributesInFiles
        self.trashItem = trashItem
    }

    public func trash(_ url: URL) throws -> URL {
        if let place = try trashBesideCompanion(url) { return place }
        let place: URL?
        do {
            place = try trashItem(Self.argument(for: url))
        } catch let failure as FileFailure {
            throw FileFailure(url: url, reason: failure.reason)
        } catch let error as NSError {
            throw SystemTrasher.failure(for: error, url: url)
        }
        if let place { return place }
        // The system did not say where the item went. Returning `url` would make undo trash or restore the
        // wrong thing, so this is an error either way: `.other(0)` means "outcome unknown". A caller that needs
        // to know whether the item moved can look at `url`.
        throw FileFailure(url: url, reason: .other(0))
    }

    /// Where attributes are kept in files, a "._x" may lie in the Trash without its `x`. `trashItem` would give an `x`
    /// that comes after it that very name, and the system would destroy the "._x" (see `Companions`). Such an `x` goes
    /// there under the next free name instead, by our own rename, because `trashItem` takes no name. `nil` when there is
    /// no such file, or the Trash cannot be looked into.
    private func trashBesideCompanion(_ url: URL) throws -> URL? {
        guard keepsAttributesInFiles(UndoCheck.folder(of: url.path)), let folder = trashFolder(url),
            let info = FileChecks.info(url)
        else { return nil }
        let path = { (name: String) in folder.path + "/" + name }
        let exists = { (name: String) in FileChecks.info(path(name)) != nil }
        let name = url.lastPathComponent
        guard exists("._" + name), !exists(name) else { return nil }
        for _ in 0..<100 {
            let free = FileNames.numberedName(of: name, isFolder: FileChecks.isFolder(info)) { exists($0) || exists("._" + $0) }
            do {
                try FileMover.move(path: url.path, to: path(free))
                return folder.appendingPathComponent(free, isDirectory: false)
            } catch let failure as FileFailure where failure.reason == .taken {
                continue
            }
        }
        throw FileFailure(url: url, reason: .other(0))
    }

    /// What the Trash gets for `url`: never a trailing slash. With one, a path names what a link points to; without,
    /// it names the item itself, a link as the link, and nothing in its last part is resolved. Always, not only for
    /// links: no look at the disk, so nothing can change between a look and the move. Only the slash goes: the rest
    /// keeps its bytes (a URL's `lastPathComponent` would give the name decomposed).
    static func argument(for url: URL) -> URL {
        guard url.hasDirectoryPath, url.path != "/" else { return url }
        var text = url.absoluteString
        while text.hasSuffix("/"), !text.hasSuffix(":///") { text.removeLast() }
        return URL(string: text) ?? URL(fileURLWithPath: url.path, isDirectory: false)
    }

    /// Translates the errors of `trashItem`. Static and internal so tests can feed made-up errors.
    static func failure(for error: NSError, url: URL) -> FileFailure {
        if error.domain == NSCocoaErrorDomain, error.code == NSFeatureUnsupportedError {
            return FileFailure(url: url, reason: .noTrash)
        }
        let reason: FileFailure.Reason
        if let posix = error.userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain {
            let code = Int32(clamping: posix.code)
            if code == EPERM || code == EACCES, FileMover.isLockedOrInLockedFolder(url) {
                return FileFailure(url: url, reason: .locked)
            }
            return FileFailure(url: url, errno: code)
        }
        switch error.code {
        case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return FileFailure(url: url, reason: .gone)
        case NSFileWriteOutOfSpaceError: return FileFailure(url: url, reason: .volumeFull)
        case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: reason = .noPermission
        default: reason = .other(Int32(clamping: error.code))
        }
        if FileMover.isLockedOrInLockedFolder(url) { return FileFailure(url: url, reason: .locked) }
        return FileFailure(url: url, reason: reason)
    }
}
