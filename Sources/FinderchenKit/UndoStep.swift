import Foundation

/// One thing a finished operation did, with what is needed to take it back. An operation lists its steps in
/// the order things happened; undo runs them backwards. URLs decompose names, so a place that undo creates
/// again also carries its path with the name's stored bytes.
public enum UndoStep: Equatable, Sendable {
    /// The item now at `now` came from `original` (a move, or an old item that went to the Trash); undo puts it
    /// back at `originalPath`. `stamp` is the item at `now` right after the operation.
    case moveBack(now: URL, original: URL, originalPath: String, stamp: FileStamp)
    /// The item was created by the operation (a copy or a received file); undo puts it into the Trash.
    case trashCreated(URL, stamp: TreeStamp)
    /// An emptied folder was removed after its contents moved elsewhere; undo creates it again at `path` first.
    case recreateFolder(URL, path: String)
}
