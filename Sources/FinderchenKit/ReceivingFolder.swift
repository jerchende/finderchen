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

    /// What `keep` did.
    public enum Keeping: Equatable, Sendable {
        /// Nothing that is to be kept lies in our folder: it can go.
        case nothingLeft
        /// Our folder lies visibly in the target now, as `folder`, holding `names`. `removed` is what lay in it
        /// besides and went, so that it can be named.
        case kept(folder: URL, names: [String], removed: [String])
        /// It could not be given a name; it stays where it is, untouched by `remove`, for the clean-up at the next
        /// start. `names` are the files that were to be kept; when our folder could not be found, all of
        /// `candidates` that are not let go. `removed` as above.
        case failed(names: [String], removed: [String])
    }

    /// Runs right before each try of a name; tests take the name in that moment.
    var beforeRename: ((String) -> Void)?

    /// Keeps those of `candidates` that lie in our folder and that `letGo` does not pick: what else lies in our
    /// folder is removed (links as links, never followed), and our folder is renamed in the target to the first free
    /// one of `name`, "`name` 2", … with an exclusive rename, never over anything, and only while it is still the
    /// folder that was made. Files that have arrived are never lost this way: this runs whatever ended the hand-off,
    /// also while the volume is being ejected (a single rename, better than a lost file). Off the main thread.
    /// After it has kept them or failed, `remove` does nothing.
    public func keep(_ candidates: [String], letGo: (String) -> Bool = { _ in false }, as name: String) -> Keeping {
        lock.lock()
        defer { lock.unlock() }
        guard !removed else { return .nothingLeft }
        let wanted = Set(candidates.filter { !letGo($0) })
        guard let identity, Identity(path: url.path) == identity, let present = OwnTree.names(in: url.path) else {
            return fail(wanted.sorted(), removed: [])
        }
        let kept = present.filter(wanted.contains).sorted()
        guard !kept.isEmpty else { return .nothingLeft }
        var removedNames: [String] = []
        for other in present where !wanted.contains(other) {
            let path = url.path + "/" + other
            if let found = Identity(path: path) {
                OwnTree.remove(path, created: found, isOwn: true)
                removedNames.append(other)
            }
        }
        for number in 1...1000 {
            let candidate = number == 1 ? name : "\(name) \(number)"
            let destination = target.path + "/" + candidate
            beforeRename?(candidate)
            guard Identity(path: url.path) == identity else { return fail(kept, removed: removedNames) }
            do {
                try FileMover.move(path: url.path, to: destination)
            } catch let failure as FileFailure where failure.reason == .taken {
                continue
            } catch {
                return fail(kept, removed: removedNames)
            }
            // Something put in its place in the very moment went there: back to where it was.
            guard Identity(path: destination) == identity else {
                try? FileMover.move(path: destination, to: url.path)
                return fail(kept, removed: removedNames)
            }
            removed = true
            partials.release(self.name)
            return .kept(folder: URL(fileURLWithPath: destination, isDirectory: true), names: kept, removed: removedNames)
        }
        return fail(kept, removed: removedNames)
    }

    /// Our folder stays as it is; the partial name stays in use, so that only the next start cleans it. Under `lock`.
    private func fail(_ names: [String], removed removedNames: [String]) -> Keeping {
        removed = true
        return .failed(names: names, removed: removedNames)
    }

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
            OwnTree.remove(url.path, created: identity, isOwn: true)
        }
        partials.release(name)
        return left
    }
}

extension OperationCenter {
    /// The partial names of this installation, for folders of ours outside a job.
    public var partials: PartialNames { environment.partials }
}
