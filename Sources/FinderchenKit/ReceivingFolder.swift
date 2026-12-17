import Darwin
import Foundation

/// The folder of ours that promised files of another app are delivered into, directly inside the target, under a
/// partial name that is in use until `remove`: the list does not show it and the cleaning of leftovers leaves it
/// alone; after a crash the cleaning finds it at the next start. Only `create` runs on the main thread, because
/// AppKit takes the promise only inside the drop; everything else belongs on a background queue.
public final class ReceivingFolder: @unchecked Sendable {
    /// Our folder.
    public let url: URL
    /// The folder it lies in, where the files go.
    public let target: URL
    private let name: String
    private let partials: PartialNames
    private let lock = NSLock()
    private var identity: Identity?
    private var removed = false

    private init(url: URL, target: URL, name: String, partials: PartialNames) {
        self.url = url
        self.target = target
        self.name = name
        self.partials = partials
    }

    /// One `mkdir` with mode 0700, nothing else: it fails when the name exists, and no folder above is made.
    public static func create(in target: URL, partials: PartialNames) -> Result<ReceivingFolder, FileFailure> {
        let name = partials.make()
        let path = target.path + "/" + name
        guard mkdir(path, 0o700) == 0 else {
            let code = errno
            partials.release(name)
            return .failure(FileFailure(url: target, errno: code))
        }
        return .success(
            ReceivingFolder(
                url: URL(fileURLWithPath: path, isDirectory: true), target: target, name: name, partials: partials))
    }

    /// Notes what our folder is, so that only it is ever removed. Off the main thread, right after `create`.
    public func bind() {
        let found = Identity(path: url.path)
        lock.lock()
        if identity == nil { identity = found }
        lock.unlock()
    }

    /// Of the URLs another app reports as delivered, the items that really lie directly in our folder, as our folder
    /// names them, each once, in the order reported. A report counts only when its folder is exactly our folder
    /// (as a path, no link followed) and its name is one our folder holds; the path that is used comes from our
    /// folder, never from the name the app gives. Items are taken as they are: a link stays a link.
    public func delivered(_ reported: [URL]) -> [URL] {
        guard let names = OwnTree.names(in: url.path) else { return [] }
        var result: [URL] = []
        var taken: Set<String> = []
        for report in reported where report.isFileURL && Self.isSameFolder(report.deletingLastPathComponent().path, url.path) {
            let wanted = report.lastPathComponent
            guard !wanted.isEmpty, wanted != ".", wanted != "..",
                let name = names.first(where: { $0 == wanted }), taken.insert(name).inserted
            else { continue }
            result.append(url.appendingPathComponent(name, isDirectory: false))
        }
        return result
    }

    /// The same path, also when one side carries the `/private` that `/var` and `/tmp` stand for.
    static func isSameFolder(_ reported: String, _ ours: String) -> Bool {
        func trimmed(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        let reported = trimmed(reported)
        let ours = trimmed(ours)
        return reported == ours || reported == "/private" + ours || "/private" + reported == ours
    }

    /// The names in our folder now, or nil when it cannot be read. Off the main thread.
    public func names() -> [String]? { OwnTree.names(in: url.path) }

    /// Removes our folder with everything still in it, without following links, while it is still the folder that
    /// was made; nothing outside it is touched. Returns the names that were in it, so that they can be named. Off
    /// the main thread; once, later calls return nothing.
    @discardableResult
    public func remove() -> [String] {
        lock.lock()
        guard !removed else {
            lock.unlock()
            return []
        }
        removed = true
        let identity = identity
        lock.unlock()
        var left: [String] = []
        if let identity {
            left = names() ?? []
            OwnTree.remove(url.path, created: identity)
        }
        partials.release(name)
        return left
    }
}

extension OperationCenter {
    /// The partial names of this installation, for folders of ours outside a job.
    public var partials: PartialNames { environment.partials }
}
