import Darwin
import Foundation

/// One thing a finished operation did, with what is needed to take it back. An operation lists its steps in
/// the order things happened; undo runs them backwards. URLs decompose names, so a place that undo creates
/// again also carries its path with the name's stored bytes.
public enum UndoStep: Equatable, Sendable {
    /// The item now at `now` came from `original` (a move, or an old item that went to the Trash); undo puts it
    /// back at `originalPath`. `stamp` is the item at `now` right after the operation; `folder` the folder it
    /// came from (ruling R42): undo puts nothing into another folder at that path.
    case moveBack(now: URL, original: URL, originalPath: String, stamp: FileStamp, folder: FolderIdentity?)
    /// The item was created by the operation (a copy or a received file); undo puts it into the Trash.
    case trashCreated(URL, stamp: TreeStamp)
    /// An emptied folder was removed after its contents moved elsewhere; undo creates it again at `path` first.
    case recreateFolder(URL, path: String)
}

/// A folder by identity, so that a folder renamed and replaced by another of the same name is told apart (ruling
/// R42). Ruling R44: the identity outlives a remount, which gives the volume a new `st_dev`: it is the volume's
/// UUID with the file id, read only where the volume has a UUID and ids that last. Elsewhere there is none, and
/// the step is not bound.
public struct FolderIdentity: Equatable, Sendable {
    let volume: String
    let fileID: UInt64

    init(volume: String, fileID: UInt64) {
        self.volume = volume
        self.fileID = fileID
    }

    /// The folder at `path` now, followed through a link as moving into it is; `nil` where the volume gives no
    /// lasting identity, or nothing is there.
    public static func read(folder path: String) -> FolderIdentity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeSupportsPersistentIDsKey]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
            values.volumeSupportsPersistentIDs == true, let uuid = values.volumeUUIDString
        else { return nil }
        return FolderIdentity(volume: uuid, fileID: UInt64(info.st_ino))
    }

    /// The folder that holds `path` now.
    init?(folderOf path: String) {
        guard let found = Self.read(folder: UndoCheck.folder(of: path)) else { return nil }
        self = found
    }
}
