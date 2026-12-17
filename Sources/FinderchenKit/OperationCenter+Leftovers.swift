import Darwin
import Foundation

/// Partial copies left by a crash: found by name when a folder opens, removed in the background.
enum Leftovers {
    /// Whether a process lives; one of another user counts as alive.
    static let isAlive: @Sendable (Int32) -> Bool = { pid in kill(pid, 0) == 0 || errno == EPERM }

    /// Removes the leftovers directly in `folder`, each bound to the identity read right before.
    static func clean(_ folder: URL, partials: PartialNames, isAlive: (Int32) -> Bool) {
        guard let names = OwnTree.names(in: folder.path) else { return }
        for name in names where partials.isLeftover(name, isAlive: isAlive) {
            let path = folder.path + "/" + name
            guard let identity = Identity(path: path) else { continue }
            FileChecks.removeOwn(path, identity: identity)
        }
    }
}

extension OperationCenter {
    /// Removes partial copies of crashed runs of this installation directly in `folder`, once per folder and
    /// start. Returns at once: the work runs on a cleaning queue of the volume's own, so it neither delays loading
    /// the folder nor waits for a paused job or an open question.
    /// Names of running jobs, of a living second instance and of other installations stay.
    public func cleanLeftovers(in folder: URL) {
        guard cleanedFolders.insert(folder.standardizedFileURL.path).inserted else { return }
        let partials = environment.partials
        let isAlive = isAlive
        let hooks = hooks
        cleaner(for: folder.volumeKey).async {
            hooks.beforeCleaning?(folder)
            Leftovers.clean(folder, partials: partials, isAlive: isAlive)
            hooks.afterCleaning?(folder)
        }
    }
}
