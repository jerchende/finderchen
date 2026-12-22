import Darwin
import Foundation

/// Checks a whole undo entry before anything changes, as it will run: backwards, against the places as the
/// steps before leave them. A place an earlier step frees counts as free, a folder an earlier step creates
/// as present. Looks only, never changes anything.
struct UndoCheck {
    let environment: OperationEnvironment
    let control: OperationControl
    private let companions: Companions

    private enum Place {
        case free
        /// An earlier step puts an item there; its identity when known.
        case planned(Identity?, isFolder: Bool)
        case disk(stat)
    }

    /// By `Transfer.pathKey`: a case- or form-insensitive volume finds the same item under both names.
    private var planned: [String: (identity: Identity?, isFolder: Bool)] = [:]
    private var freed: Set<String> = []

    init(environment: OperationEnvironment, control: OperationControl) {
        self.environment = environment
        self.control = control
        companions = environment.companions()
    }

    /// Throws the first step's failure, or `Cancelled`. Answers the bytes the copies back will take, for progress.
    mutating func check(_ steps: [UndoStep]) throws -> Int64 {
        var bytes: Int64 = 0
        for step in steps.reversed() {
            try control.checkpoint()
            switch step {
            case .moveBack(let now, let original, let originalPath, let stamp, let folder):
                bytes += try checkMoveBack(
                    now: now, original: original, originalPath: originalPath, stamp: stamp, folder: folder)
            case .trashCreated(let url, let stamp):
                try checkTrash(url, stamp: stamp)
            case .recreateFolder(let url, let path):
                try checkRecreate(url, path: path)
            }
        }
        return bytes
    }

    /// The item at `now` must be the same item (`FileStamp.isSameItem`), size and date aside; its old place
    /// free or the same item under another spelling of the name; the folder of the old place present.
    private mutating func checkMoveBack(
        now: URL, original: URL, originalPath: String, stamp: FileStamp, folder: FolderIdentity?
    ) throws -> Int64 {
        let expected: Identity
        let isFolder: Bool
        switch place(now.path, follow: false) {
        case .free:
            throw FileFailure(url: now, reason: .gone)
        case .planned(let identity, let folder):
            guard identity == Identity(device: stamp.device, inode: stamp.inode) else {
                throw FileFailure(url: now, reason: .changed)
            }
            expected = Identity(device: stamp.device, inode: stamp.inode)
            isFolder = folder
        case .disk(let info):
            guard stamp.isSameItem(info) else { throw FileFailure(url: now, reason: .changed) }
            expected = Identity(info)
            if FileChecks.isLocked(info) { throw FileFailure(url: now, reason: .locked) }
            try FileChecks.requireWritable(Self.folder(of: now.path), naming: now)
            isFolder = FileChecks.isFolder(info)
        }
        let folderPath = Self.folder(of: originalPath)
        let folderURL = original.deletingLastPathComponent()
        let folderOnDisk = try requireFolder(folderPath, naming: folderURL)
        // A folder on disk must be the one the item came from; one that undo creates again is its own.
        if folderOnDisk, case .disk = place(folderPath, follow: true) {
            try Self.requireOrigin(folder, now: environment.folderIdentity(folderPath), naming: folderURL, item: now)
        }
        switch place(originalPath, follow: false) {
        case .free:
            try requireNoCompanion(of: originalPath)
        case .planned(let identity, _):
            guard identity == expected else { throw FileFailure(url: original, reason: .taken) }
        case .disk(let info):
            guard Identity(info) == expected else { throw FileFailure(url: original, reason: .taken) }
        }
        // Whether it goes back by rename is decided when it runs; a folder created by undo is not there yet.
        let isRename = folderOnDisk && environment.isSameVolume(now, folderURL)
        let bytes = folderOnDisk && !isRename ? FileChecks.regularBytes(now.path) : 0
        free(now.path)
        fill(originalPath, identity: isRename ? expected : nil, isFolder: isFolder)
        return bytes
    }

    /// The created item must be unchanged: same tree stamp, nothing added, removed or edited.
    private mutating func checkTrash(_ url: URL, stamp: TreeStamp) throws {
        switch place(url.path, follow: false) {
        case .free:
            throw FileFailure(url: url, reason: .gone)
        case .planned:
            throw FileFailure(url: url, reason: .changed)
        case .disk(let info):
            guard (try? TreeStamp.read(url)) == stamp else { throw FileFailure(url: url, reason: .changed) }
            if FileChecks.isLocked(info) { throw FileFailure(url: url, reason: .locked) }
            try FileChecks.requireWritable(Self.folder(of: url.path), naming: url)
        }
        free(url.path)
    }

    private mutating func checkRecreate(_ url: URL, path: String) throws {
        guard case .free = place(path, follow: false) else { throw FileFailure(url: url, reason: .taken) }
        try requireNoCompanion(of: path)
        try requireFolder(Self.folder(of: path), naming: url.deletingLastPathComponent())
        fill(path, identity: nil, isFolder: true)
    }

    /// A folder that new items can go into, now or after the steps before. Answers whether it is on disk.
    @discardableResult
    private func requireFolder(_ path: String, naming url: URL) throws -> Bool {
        switch place(path, follow: true) {
        case .free:
            throw FileFailure(url: url, reason: .gone)
        case .planned(_, let isFolder):
            guard isFolder else { throw FileFailure(url: url, reason: .changed) }
            return false
        case .disk(let info):
            guard FileChecks.isFolder(info) else { throw FileFailure(url: url, reason: .changed) }
            try FileChecks.requireWritable(path, naming: url)
            return true
        }
    }

    /// A "._" file of the user's that belongs to a free name makes it taken, unless a step before moves it away.
    private func requireNoCompanion(of path: String) throws {
        guard let foreign = companions.foreign(of: path), case .disk = place(foreign, follow: false) else { return }
        throw FileFailure(url: URL(fileURLWithPath: foreign, isDirectory: false), reason: .taken)
    }

    // MARK: - Places

    /// What lies at `path` after the steps checked so far. Below a place that a step freed or created anew,
    /// nothing of what lies there now is left.
    private func place(_ path: String, follow: Bool) -> Place {
        let key = Transfer.pathKey(path)
        if let item = planned[key] { return .planned(item.identity, isFolder: item.isFolder) }
        if freed.contains(key) { return .free }
        var ancestor = key
        while let slash = ancestor.lastIndex(of: "/"), slash > ancestor.startIndex {
            ancestor = String(ancestor[..<slash])
            if planned[ancestor] != nil || freed.contains(ancestor) { return .free }
        }
        var info = stat()
        let found = follow ? stat(path, &info) == 0 : lstat(path, &info) == 0
        return found ? .disk(info) : .free
    }

    private mutating func free(_ path: String) {
        let key = Transfer.pathKey(path)
        planned[key] = nil
        freed.insert(key)
    }

    private mutating func fill(_ path: String, identity: Identity?, isFolder: Bool) {
        let key = Transfer.pathKey(path)
        freed.remove(key)
        planned[key] = (identity, isFolder)
    }

    /// Ruling R47: a step bound to a folder goes back only when the folder there now is shown to be that folder.
    /// Another identity, or one that cannot be read, refuses it. A step bound to none goes by path (R44).
    /// `item` is where the step's item lies, and stays.
    static func requireOrigin(_ folder: FolderIdentity?, now: FolderIdentity?, naming url: URL, item: URL) throws {
        guard let folder, now != folder else { return }
        throw FileFailure(url: url, reason: .originChanged(itemAt: item))
    }

    /// The folder part of a path, with its bytes as they are.
    static func folder(of path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "." }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }
}
