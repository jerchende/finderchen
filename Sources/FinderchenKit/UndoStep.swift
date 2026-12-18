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

/// A folder by identity, so that a folder renamed and replaced by another of the same name is told apart.
public struct FolderIdentity: Equatable, Sendable {
    let device: Int32
    let inode: UInt64

    init(_ info: stat) {
        device = info.st_dev
        inode = UInt64(info.st_ino)
    }

    /// The folder that holds `path` now, followed through a link as moving into it is.
    init?(folderOf path: String) {
        var info = stat()
        guard stat(UndoCheck.folder(of: path), &info) == 0 else { return nil }
        self.init(info)
    }
}
