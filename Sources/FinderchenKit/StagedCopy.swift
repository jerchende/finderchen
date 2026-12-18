import Darwin
import Foundation

/// A copy made complete under a partial name in the folder it is meant for, before it takes its final name.
/// Shared by transfers and undo, so both copy, clean up and finish a copy the same way.
struct StagedCopy {
    /// Where the copy lies under its partial name.
    let item: ItemPath
    /// The partial name, registered as in use until the copy has its final name or is gone.
    let name: String
    let result: CopyResult
    /// The copy's root right after copying.
    let identity: Identity

    enum Staging {
        case staged(StagedCopy)
        /// The item itself was skipped; these are the skipped parts.
        case skipped([URL])
    }

    /// Copies the item at `source`, which must still be `expected` (the copier is bound to it), under a fresh
    /// partial name into `folder`. When the copier throws, nothing of the copy is left. A failure of the partial
    /// itself names `shown`, the item the user copies; the `mkdir` of the partial is tried again by `retry`.
    static func make(
        _ source: String, shown: URL, expected: Identity, into folder: ItemPath, partials: PartialNames,
        copier: TreeCopier, retry: OwnStepRetry
    ) throws -> Staging {
        let name = partials.make()
        let partial = folder.child(name)
        var copier = copier
        copier.expectedRoot = expected
        copier.retry = retry
        copier.shownRoot = shown
        let result: CopyResult
        do {
            result = try copier.copy(URL(fileURLWithPath: source), to: partial.url)
        } catch var failure as FileFailure {
            partials.release(name)  // the copier leaves nothing behind when it throws
            if failure.url.path == partial.path { failure.url = shown }
            throw failure
        } catch {
            partials.release(name)
            throw error
        }
        guard !result.entries.isEmpty, let identity = Identity(path: partial.path) else {
            // The name stays registered while anything lies under it.
            if FileChecks.info(partial.path) == nil { partials.release(name) }
            return .skipped(result.skipped)
        }
        return .staged(StagedCopy(item: partial, name: name, result: result, identity: identity))
    }

    /// Removes the copy while it is still the one made here; the name is released once nothing lies there.
    func discard(_ partials: PartialNames) {
        if FileChecks.removeOwn(item.path, identity: identity) { partials.release(name) }
    }

    /// After the copy took its final name at `final`: the partial name is free again and the root gets the
    /// lock flags that would have blocked the rename.
    func finish(at final: String, _ partials: PartialNames) {
        partials.release(name)
        if result.rootFlags != 0, let info = FileChecks.info(final) {
            lchflags(final, info.st_flags | result.rootFlags)
        }
    }
}
