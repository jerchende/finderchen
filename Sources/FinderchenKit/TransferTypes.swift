import Darwin
import Foundation

/// What to transfer where. `receive` moves files promised by another app out of a temporary folder.
public struct TransferRequest: Sendable {
    public enum Kind: Sendable {
        case copy, move, receive
    }

    public var kind: Kind
    public var sources: [URL]
    public var folder: URL

    public init(kind: Kind, sources: [URL], folder: URL) {
        self.kind = kind
        self.sources = sources
        self.folder = folder
    }
}

/// What the conflict dialog shows about one side.
public struct FileFacts: Equatable, Sendable {
    public var url: URL
    public var kind: FileItem.Kind
    /// Only set for regular files.
    public var size: Int64?
    public var modified: Date

    public init(url: URL, kind: FileItem.Kind, size: Int64?, modified: Date) {
        self.url = url
        self.kind = kind
        self.size = size
        self.modified = modified
    }
}

/// An item that would land on a name that is taken.
public struct Conflict: Sendable {
    /// Answers "for all" hold per pair, so replacing files never replaces whole folders unasked.
    public enum Pair: Hashable, Sendable {
        case files, folders, mixed
    }

    public var source: FileFacts
    public var target: FileFacts
    public var pair: Pair
    /// Whether more conflicts may follow, so "for all" makes sense.
    public var hasMore: Bool

    public init(source: FileFacts, target: FileFacts, pair: Pair, hasMore: Bool) {
        self.source = source
        self.target = target
        self.pair = pair
        self.hasMore = hasMore
    }
}

public enum ConflictChoice: Sendable {
    case keepBoth, replace, merge, skip
}

/// The user's side of a transfer. Called off the main thread and blocks until answered.
public protocol TransferDecider: Sendable {
    /// `nil` cancels the whole transfer.
    func resolve(_ conflict: Conflict) -> (choice: ConflictChoice, forAll: Bool)?
    func handle(_ failure: FileFailure) -> FailureChoice
    /// Asked when the volume has no Trash and an old item would be deleted for good.
    func confirmPermanentDeletion(of urls: [URL]) -> Bool
}

/// The items of a trash job that the Trash refused for missing rights and that were handed to the Finder, and what
/// became of each: read from the item afterwards, not taken from the reply.
public struct FinderHandOver: Equatable, Sendable {
    /// The Finder's answer; `nil` when it was not asked (the job was cancelled, or the app quits).
    public var reply: FinderReply?
    /// Gone from their place after the request: in the Trash, without a step for ⌘Z (putting them back would need
    /// the same rights).
    public var trashed: [URL] = []
    /// Still in their place.
    public var stayed: [URL] = []
    /// Something else lies at their place now: whether the Finder trashed the item itself is not known.
    public var replaced: [URL] = []
    /// Not handed over: no longer the item the user chose, or locked since.
    public var changed: [URL] = []

    public init(
        reply: FinderReply? = nil, trashed: [URL] = [], stayed: [URL] = [], replaced: [URL] = [], changed: [URL] = []
    ) {
        self.reply = reply
        self.trashed = trashed
        self.stayed = stayed
        self.replaced = replaced
        self.changed = changed
    }
}

/// The parts of the system an operation works with; tests swap the Trash and the volume questions.
public struct OperationEnvironment: Sendable {
    public var trasher: any Trasher
    public var partials: PartialNames
    /// Whether an item (first) and a folder (second) are on the same volume, so a move is a rename.
    public var isSameVolume: @Sendable (URL, URL) -> Bool
    /// Whether copying the item (first) into the folder (second) clones, so it can start at once.
    public var canClone: @Sendable (URL, URL) -> Bool
    /// The lasting identity of the folder at a path, which binds an undo step to it; tests replace it.
    public var folderIdentity: @Sendable (String) -> FolderIdentity?
    /// Whether the volume of the folder at a path keeps attributes in "._" files; tests replace it.
    public var keepsAttributesInFiles: @Sendable (String) -> Bool
    /// The wait before one of our own steps is tried again (R46); tests count and hold the tries here.
    public var retryWait: @Sendable (TimeInterval, OperationControl) throws -> Void
    /// Asked to put into the Trash what a trash job could not for missing rights. `nil`: such a refusal is a question
    /// like any other failure.
    public var finder: (any FinderTrasher)?
    /// Whether the Finder may be asked now: not once the app has decided to quit. Called off the main thread.
    public var mayAskFinder: @Sendable () -> Bool

    public init(
        trasher: any Trasher, partials: PartialNames,
        isSameVolume: @escaping @Sendable (URL, URL) -> Bool = { sameDevice($0, $1) },
        canClone: @escaping @Sendable (URL, URL) -> Bool = { clonable($0, $1) },
        folderIdentity: @escaping @Sendable (String) -> FolderIdentity? = { FolderIdentity.read(folder: $0) },
        keepsAttributesInFiles: @escaping @Sendable (String) -> Bool = { filesHoldAttributes(in: $0) },
        retryWait: @escaping @Sendable (TimeInterval, OperationControl) throws -> Void = { try $1.waitToRetry(after: $0) },
        finder: (any FinderTrasher)? = nil, mayAskFinder: @escaping @Sendable () -> Bool = { true }
    ) {
        self.finder = finder
        self.mayAskFinder = mayAskFinder
        self.trasher = trasher
        self.partials = partials
        self.isSameVolume = isSameVolume
        self.canClone = canClone
        self.folderIdentity = folderIdentity
        self.keepsAttributesInFiles = keepsAttributesInFiles
        self.retryWait = retryWait
    }

    /// Our own steps of a job with `control`, tried again by themselves.
    func ownStepRetry(_ control: OperationControl) -> OwnStepRetry {
        OwnStepRetry(control: control, wait: retryWait)
    }

    /// For one job: it remembers what each volume answered.
    func companions() -> Companions { Companions(keepsAttributesInFiles: keepsAttributesInFiles) }

    /// The folder that holds `path`, by `folderIdentity`.
    func identity(ofFolderOf path: String) -> FolderIdentity? {
        folderIdentity(UndoCheck.folder(of: path))
    }

    /// Whether the volume of `folder` puts attributes into "._" files instead of keeping them itself.
    public static func filesHoldAttributes(in folder: String) -> Bool { FileChecks.keepsAttributesInFiles(folder: folder) }

    /// Same device, and the folder's volume clones files.
    public static func clonable(_ item: URL, _ folder: URL) -> Bool {
        guard sameDevice(item, folder) else { return false }
        return (try? folder.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
    }

    /// Compares `st_dev` of the item itself (a link stays a link) and of the folder.
    public static func sameDevice(_ item: URL, _ folder: URL) -> Bool {
        var itemInfo = stat()
        var folderInfo = stat()
        guard lstat(item.path, &itemInfo) == 0, stat(folder.path, &folderInfo) == 0 else { return false }
        return itemInfo.st_dev == folderInfo.st_dev
    }
}

public struct TransferProgress: Equatable, Sendable {
    public var items: Int
    public var totalItems: Int
    /// Data of regular files, counted like `TreeCopier` counts it; a move within one volume counts none.
    public var bytes: Int64
    public var totalBytes: Int64

    public init(items: Int, totalItems: Int, bytes: Int64, totalBytes: Int64) {
        self.items = items
        self.totalItems = totalItems
        self.bytes = bytes
        self.totalBytes = totalBytes
    }
}

/// One item skipped by an answer to a question about a taken name.
public struct ConflictSkip: Equatable, Sendable {
    /// The source as the transfer was given it, or the item inside a merged folder.
    public var source: URL
    public var pair: Conflict.Pair
    /// Skipped by a "for all" answer given before, without a question of its own.
    public var byEarlierAnswer: Bool

    public init(source: URL, pair: Conflict.Pair, byEarlierAnswer: Bool) {
        self.source = source
        self.pair = pair
        self.byEarlierAnswer = byEarlierAnswer
    }
}

public struct OperationOutcome: Sendable {
    /// In the order things happened; undo runs them backwards.
    public var undo: [UndoStep] = []
    /// Top-level items as they lie in the target folder now.
    public var placed: [URL] = []
    /// The sources of the top-level items placed whole; a merged folder is never among them. A receiving window
    /// tells by them what left its folder.
    public var placedSources: [URL] = []
    /// Items that really left their place, also across volumes. Children of a merged folder appear one by one.
    public var moved: [(from: URL, to: URL)] = []
    /// Skipped after a conflict or a failure.
    public var skipped: [URL] = []
    /// Of `skipped`, the items skipped by an answer to a question about a taken name, in the order of the
    /// answers; never those skipped after a failure. A receiving window lets go only of these, and only when the
    /// user gave the answer.
    public var skippedByConflict: [ConflictSkip] = []
    /// Trash only: items that were gone already when their turn came; no question was asked about them.
    public var vanished: [URL] = []
    /// Trash only: what went into the Trash, also without a stamp for undo.
    public var trashed: [URL] = []
    /// Trash only: what was deleted for good on a volume without Trash, also before a cancel or a failure.
    public var deletedForGood: [URL] = []
    /// Trash only: the items the Trash refused for missing rights, which went to the Finder; `nil` when there were
    /// none.
    public var finder: FinderHandOver?
    /// Unpacking only: the archives that were not unpacked, and why; nothing of them was left on the disk.
    public var archiveRefusals: [ArchiveRefusal] = []
    /// Unpacking only, after a cancel or a failure: the archives of which nothing was unpacked and that are neither
    /// refused nor skipped, in the order asked for: the one the job ended at, and those whose turn did not come.
    public var notUnpacked: [URL] = []
    /// Packing only: how many of the chosen items lie in the archive. Less than were chosen when the Finder's notes
    /// (".DS_Store") or the attribute files beside a chosen item stayed out, or when items were skipped.
    public var packedCount = 0
    /// Packing and unpacking only: hidden files and folders of ours that could not be removed, where they lie now. They
    /// are half-made or empty, never anything of the user's. Also after a success: an unpacked item has then left
    /// its provisional folder, which stayed.
    public var leftovers: [URL] = []
    /// Originals of a move across volumes that stayed, completely or in part, because something in them
    /// changed, was skipped or could not be removed. The copy is complete in either case.
    public var keptOriginals: [URL] = []
    public var isCancelled = false
    /// The error that ended the transfer (answered with cancel); skipped errors are only in `skipped`.
    public var failure: FileFailure?
    /// Undo only: the entry failed again in the same way without taking anything back, so it was dropped from
    /// the history instead of blocking it.
    public var undoGivenUp = false
    /// Undo only: the action of the entry it ran, with the entry's count, for the message and the refusal; `nil`
    /// when it ran none (it answered `nil` or ended untouched behind another).
    public var undone: UndoEntry.Action?

    public init() {}
}
