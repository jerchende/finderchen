import AppKit
import FinderchenKit

/// One folder to show for another app, and what to mark in it.
struct RevealTarget: Equatable {
    var folder: URL
    /// As they are stored on disk, in the order they were named.
    var names: [String]
    /// Not found on disk; `folder` is the nearest one above them that is there.
    var missing: [String]

    /// Reads the file system: only called off the main thread. A file, package or application is marked in its folder,
    /// a folder is opened, a link to a folder opens the one it leads to and any other link is marked itself. One entry
    /// for each folder, in the order they were first named.
    static func targets(for urls: [URL]) -> [RevealTarget] {
        var targets: [RevealTarget] = []
        for url in urls {
            let one = target(for: ((url as NSURL).filePathURL ?? url).standardizedFileURL)
            if let index = targets.firstIndex(where: { $0.folder.isSamePlace(as: one.folder) }) {
                targets[index].names += one.names.filter { !targets[index].names.contains($0) }
                targets[index].missing += one.missing.filter { !targets[index].missing.contains($0) }
            } else {
                targets.append(one)
            }
        }
        return targets
    }

    private static func target(for url: URL) -> RevealTarget {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            // Only these say that it is not there. Anything else (no permission) shows when its folder is read.
            guard isAbsence(errno) else {
                return RevealTarget(folder: url.deletingLastPathComponent(), names: [url.lastPathComponent], missing: [])
            }
            return RevealTarget(folder: nearestFolder(above: url), names: [], missing: [url.lastPathComponent])
        }
        let place = info.st_mode & S_IFMT == S_IFLNK ? url.resolvingSymlinksInPath() : url
        if url.path == "/" || Services.isPlainFolder(place) { return RevealTarget(folder: place, names: [], missing: []) }
        let name = DirectoryReader.storedName(of: url) ?? url.lastPathComponent
        return RevealTarget(folder: url.deletingLastPathComponent(), names: [name], missing: [])
    }

    private static func isAbsence(_ code: Int32) -> Bool { code == ENOENT || code == ENOTDIR }

    /// The first folder above that is there; one that cannot be looked at counts, reading it says why.
    private static func nearestFolder(above url: URL) -> URL {
        var current = url
        while current.path != "/" {
            current = current.deletingLastPathComponent()
            var info = stat()
            if stat(current.path, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFDIR { return current }
            } else if !isAbsence(errno) {
                return current
            }
        }
        return current
    }
}

/// "Im Finder zeigen" of other apps: the files come as an ordinary open event.
extension WindowManager {
    /// The start of the app: with files that another app asked to show only their windows open, else the one in the
    /// start folder.
    func start(revealing urls: [URL]) {
        guard urls.contains(where: \.isFileURL) else { return restore() }
        startsWithReveal = true
        reveal(urls)
    }

    /// Shows files for another app and brings finderchen to the front. Events are dealt with one after the other, so
    /// that a later one finds the window an earlier one opened.
    func reveal(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        activate()
        waitingReveals.append(files)
        lookUpNextReveal()
    }

    /// Events are waiting or looked up.
    var isRevealing: Bool { isLookingUp || !waitingReveals.isEmpty }

    private func lookUpNextReveal() {
        guard !isLookingUp, !waitingReveals.isEmpty else { return }
        isLookingUp = true
        let urls = waitingReveals.removeFirst()
        let targets = services.revealTargets
        services.revealLookups.request(
            "reveal:" + urls.map(\.absoluteString).joined(separator: "\n"), timeout: services.checkTimeout, work: { targets(urls) }
        ) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.isQuitting else { return }
                    self.isLookingUp = false
                    self.revealed(urls, outcome)
                    self.lookUpNextReveal()
                }
            }
        }
    }

    private func revealed(_ urls: [URL], _ outcome: Lookups<[RevealTarget]>.Outcome) {
        var refusal: String?
        switch outcome {
        case let .value(targets):
            let allowed = allowed(targets)
            refusal = allowed.refusal
            show(allowed.targets)
        case .timedOut:
            refusal = Strings.revealTimedOut(urls)
        }
        if startsWithReveal, controllers.isEmpty { restore() }
        startsWithReveal = false
        say(refusal)
    }

    /// Nothing opens on a volume while it is being ejected: the targets that may open now, and the text for the others.
    private func allowed(_ targets: [RevealTarget]) -> (targets: [RevealTarget], refusal: String?) {
        (
            targets.filter { sidebar.ejectionRefusal(for: $0.folder) == nil },
            targets.lazy.compactMap { self.sidebar.ejectionRefusal(for: $0.folder) }.first
        )
    }

    private func say(_ refusal: String?) {
        guard let refusal else { return }
        if let front = frontController { bringBack(front) }
        showOnAnyWindow(refusal, stays: false)
    }

    /// More than `openLimit` folders ask first, on the window in front; without any window on that of the first folder.
    private func show(_ targets: [RevealTarget]) {
        guard targets.count > BrowserWindowController.openLimit else { return targets.forEach { show($0) } }
        var rest = targets
        let asking: BrowserWindowController
        if let front = frontController {
            bringBack(front)
            asking = front
        } else {
            asking = show(rest.removeFirst())
        }
        confirmReveal(asking, targets.count) { [weak self] in
            guard let self else { return }
            // The question may have waited long.
            let allowed = self.allowed(rest)
            allowed.targets.forEach { self.show($0) }
            self.say(allowed.refusal)
        }
    }

    /// The window that shows or opens the folder already and does not search comes to the front, else a new one opens.
    @discardableResult
    private func show(_ target: RevealTarget) -> BrowserWindowController {
        let window: BrowserWindowController
        if let open = frontController(where: {
            $0.model.searchState == nil && $0.model.requestedFolder.isSamePlace(as: target.folder)
        }) {
            bringBack(open)
            window = open
        } else if startsWithReveal, controllers.isEmpty {
            window = openFirst { newWindow(at: target.folder, sidebarWidth: $0) }
        } else {
            window = newWindow(at: target.folder)
        }
        window.show(target.names, missing: target.missing)
        return window
    }
}
