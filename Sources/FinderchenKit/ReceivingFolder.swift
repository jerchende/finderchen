import Darwin
import Foundation

/// The folder of ours that promised files of another app are delivered into, directly inside the target, under a
/// partial name of a reception that is in use until `finish`: the list does not show it and the cleaning of leftovers
/// leaves it alone; after a crash the cleaning of the next start makes it visible. Only `create` runs on the main
/// thread, because AppKit takes the promise only inside the drop; everything else belongs on a background queue.
/// What has arrived in it is never deleted for good by finderchen: a promised file may exist nowhere else.
public final class ReceivingFolder: @unchecked Sendable {
    /// Our folder.
    public let url: URL
    /// The folder it lies in, where the files go.
    public let target: URL
    private let name: String
    private let partials: PartialNames
    private let lock = NSLock()
    private var identity: Identity?
    private var finished = false
    /// Where `finish` made our folder visible, and what it held then: a late report of one of them is no loss.
    private var keptAs: (folder: URL, names: [String])?

    private init(url: URL, target: URL, name: String, partials: PartialNames) {
        self.url = url
        self.target = target
        self.name = name
        self.partials = partials
    }

    /// One `mkdir` with mode 0700, nothing else: it fails when the name exists, and no folder above is made.
    public static func create(in target: URL, partials: PartialNames) -> Result<ReceivingFolder, FileFailure> {
        let name = partials.make(receiving: true)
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

    /// Notes what our folder is, so that only it is ever renamed or removed. Off the main thread, right after `create`.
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

    /// What `finish` did with what was left in our folder. `trashed` are the names given up that went to the Trash;
    /// `notTrashed` those given up that stayed, because there is no Trash or it refused them.
    public enum Ending: Equatable, Sendable {
        /// Nothing was left; our folder is gone.
        case empty(trashed: [String])
        /// What is left lies visibly in the target now, as `folder`, holding `names` (`notTrashed` among them).
        case kept(folder: URL, names: [String], trashed: [String], notTrashed: [String])
        /// Our folder could not be given a name: `names` lie in it, hidden, in the target. The cleaning of the next
        /// start tries again to make it visible.
        case hidden(names: [String], trashed: [String], notTrashed: [String])
        /// Our folder is not where it was: moved away from outside, or another item stands at its place; what was in
        /// it went along.
        case moved
        /// Our folder is there but could not be read, or what stands at its place was never known as ours (it could
        /// not be looked at after `create`): it is left as it is, hidden, in the target. `trashed` went to the Trash
        /// before the folder could no longer be read; it is not in the folder any more.
        case unreadable(trashed: [String])
    }

    /// Where a file that another app reports after the end of the reception lies.
    public enum LateArrival: Sendable {
        /// In our folder, before `finish`: it is kept with the rest.
        case waiting
        /// In our folder after `finish` left it hidden.
        case hidden
        /// In our folder after `finish` made it visible as `folder`.
        case kept(folder: URL)
        /// Not in our folder: it did not arrive.
        case absent
    }

    /// Off the main thread, on the queue that runs `finish`.
    public func lateArrival(_ name: String) -> LateArrival {
        lock.lock()
        let done = finished
        let identity = identity
        let kept = keptAs
        lock.unlock()
        guard let identity else { return .absent }
        // Made visible: it is looked for there, in the same folder (by identity), not under the hidden name.
        if done, let kept, kept.names.contains(name) {
            let path = kept.folder.path
            return Identity(path: path) == identity && OwnTree.names(in: path)?.contains(name) == true ? .kept(folder: kept.folder) : .absent
        }
        guard Identity(path: url.path) == identity, OwnTree.names(in: url.path)?.contains(name) == true else { return .absent }
        return done ? .hidden : .waiting
    }

    /// Runs right before each try of a name; tests take the name in that moment.
    var beforeRename: ((String) -> Void)?
    /// A name that a "._" file of the user's belongs to is taken; tests replace it.
    var companions = Companions()

    /// Ends the reception: what lies in our folder and `giveUp` picks goes to the Trash through `trasher`, and stays
    /// when that fails; everything else stays. Our folder then goes when it is empty, or is renamed in the target to
    /// the first free one of `name`, "`name` 2", … with an exclusive rename, never over anything, and only while it is
    /// still the folder that was made. Nothing in it is ever deleted. Runs whatever ended the hand-off, also while the
    /// volume is being ejected (a single rename, better than a hidden file). Off the main thread; once, later calls
    /// find nothing left.
    public func finish(giveUp: (String) -> Bool, as name: String, trasher: any Trasher) -> Ending {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return .empty(trashed: []) }
        finished = true
        guard let identity else {
            // Never learned what our folder is: whatever stands there now is left alone.
            return Identity(path: url.path) == nil ? .moved : .unreadable(trashed: [])
        }
        guard Identity(path: url.path) == identity else { return .moved }
        guard let present = OwnTree.names(in: url.path) else { return .unreadable(trashed: []) }
        var trashed: [String] = []
        var notTrashed: [String] = []
        for item in present.sorted() where giveUp(item) {
            let path = url.appendingPathComponent(item)
            if (try? trasher.trash(path)) != nil {
                trashed.append(item)
            } else if FileChecks.info(path) != nil {
                notTrashed.append(item)
            }
            // Gone by itself (the other app took it back): neither in the Trash nor kept, so it is not named.
        }
        guard Identity(path: url.path) == identity else { return .moved }
        guard let left = OwnTree.names(in: url.path)?.sorted() else { return .unreadable(trashed: trashed) }
        // Only an empty folder goes: rmdir never takes what lies in it.
        if left.isEmpty, rmdir(url.path) == 0 {
            partials.release(self.name)
            return .empty(trashed: trashed)
        }
        let kept = OwnTree.names(in: url.path)?.sorted() ?? left
        let stayed = notTrashed.filter(kept.contains)
        for number in 1...1000 {
            let candidate = number == 1 ? name : "\(name) \(number)"
            let destination = target.path + "/" + candidate
            beforeRename?(candidate)
            guard Identity(path: url.path) == identity else { return .moved }
            do {
                try companions.requireNone(of: destination)
                try FileMover.move(path: url.path, to: destination)
            } catch let failure as FileFailure where failure.reason == .taken {
                continue
            } catch {
                return .hidden(names: kept, trashed: trashed, notTrashed: stayed)
            }
            // Something put in its place in the very moment went there: back to where it was.
            guard Identity(path: destination) == identity else {
                try? FileMover.move(path: destination, to: url.path)
                return .hidden(names: kept, trashed: trashed, notTrashed: stayed)
            }
            partials.release(self.name)
            let place = URL(fileURLWithPath: destination, isDirectory: true)
            keptAs = (place, kept)
            return .kept(folder: place, names: kept, trashed: trashed, notTrashed: stayed)
        }
        return .hidden(names: kept, trashed: trashed, notTrashed: stayed)
    }
}

/// What the cleaning of leftovers does with a receiving folder of a run that ended: made visible, never deleted.
enum ReceivedLeftover {
    /// An empty one goes; one with something in it gets the first free one of `name`, "`name` 2", … in `folder`,
    /// with an exclusive rename, while it is still the item `identity` names. Off the main thread.
    static func reveal(
        _ path: String, identity: Identity, in folder: URL, as name: String, companions: Companions = Companions()
    ) {
        guard Identity(path: path) == identity, let inside = OwnTree.names(in: path) else { return }
        if inside.isEmpty, rmdir(path) == 0 { return }
        for number in 1...1000 {
            let candidate = number == 1 ? name : "\(name) \(number)"
            guard Identity(path: path) == identity else { return }
            do {
                try companions.requireNone(of: folder.path + "/" + candidate)
                try FileMover.move(path: path, to: folder.path + "/" + candidate)
                return
            } catch let failure as FileFailure where failure.reason == .taken {
                continue
            } catch {
                return
            }
        }
    }
}

extension OperationCenter {
    /// The partial names of this installation, for folders of ours outside a job.
    public var partials: PartialNames { environment.partials }
    /// The Trash of the jobs, for what the user gives up of a reception.
    public var trasher: any Trasher { environment.trasher }
}
