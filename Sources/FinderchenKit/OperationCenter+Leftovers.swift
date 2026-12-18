import Darwin
import Foundation

/// Partial copies left by a crash: found by name when a folder opens, removed in the background. Folders of a
/// reception are made visible instead: what arrived in them may exist nowhere else.
enum Leftovers {
    /// Whether a process lives; one of another user counts as alive.
    static let isAlive: @Sendable (Int32) -> Bool = { pid in kill(pid, 0) == 0 || errno == EPERM }

    /// Removes the leftovers directly in `folder`, each bound to the identity read right before. A receiving folder
    /// becomes `receivedName` when it holds something; without a name it is left alone.
    static func clean(_ folder: URL, partials: PartialNames, isAlive: (Int32) -> Bool, receivedName: String?) {
        guard let names = OwnTree.names(in: folder.path) else { return }
        for name in names where partials.isLeftover(name, isAlive: isAlive) {
            let path = folder.path + "/" + name
            guard let identity = Identity(path: path) else { continue }
            if PartialNames.isReceiving(name) {
                if let receivedName { ReceivedLeftover.reveal(path, identity: identity, in: folder, as: receivedName) }
            } else {
                FileChecks.removeOwn(path, identity: identity)
            }
        }
    }
}

extension OperationCenter {
    /// Removes partial copies of crashed runs of this installation directly in `folder`, once per folder and
    /// start. Returns at once: the work runs on a cleaning queue of the volume's own, so it neither delays loading
    /// the folder nor waits for a paused job or an open question.
    /// Names of running jobs, of a living second instance and of other installations stay. Receiving folders of
    /// ended runs become a visible `receivedFolderName` (an empty one goes).
    public func cleanLeftovers(in folder: URL) {
        guard cleanedFolders.insert(folder.standardizedFileURL.path).inserted else { return }
        let partials = environment.partials
        let isAlive = isAlive
        let hooks = hooks
        let receivedName = receivedFolderName
        cleaner(for: folder.volumeKey).async {
            hooks.beforeCleaning?(folder)
            Leftovers.clean(folder, partials: partials, isAlive: isAlive, receivedName: receivedName)
            hooks.afterCleaning?(folder)
        }
    }
}
