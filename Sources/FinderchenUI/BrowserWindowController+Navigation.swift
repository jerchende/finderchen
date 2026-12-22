import AppKit
import FinderchenKit

extension BrowserWindowController {
    // MARK: - Navigation

    /// The only way to change folders. The history takes its step when the folder is shown.
    func go(to folder: URL, select: Set<String> = []) {
        let target = folder.standardizedFileURL
        guard !refusesBecauseEjecting(target) else { return }
        closePathField()
        if target.isSamePlace(as: model.folder), target.isSamePlace(as: model.requestedFolder), pending == nil {
            // Already there and nothing is going on: only the selection changes. A search ends, the folder is shown.
            endSearchByUser()
            model.filter = ""
            list.showSelection(select)
            return
        }
        begin(target, kind: .visit, select: select, scrollY: nil)
    }

    /// A folder was renamed or moved in finderchen: a window on it, or below it, or still opening it, goes to the
    /// new place and keeps its selection and position, instead of jumping to the folder above. The history entry
    /// of the place follows, the older ones are left as they are.
    func follow(from old: URL, to new: URL) {
        guard old.contains(model.requestedFolder) else { return }
        // A search ends first: the selection to keep is the folder's own, not that of the hits.
        endSearchForNavigation()
        let target = Self.relocated(model.requestedFolder, from: old, to: new)
        let settled = model.requestedFolder.isSamePlace(as: model.folder)
        // A visit that is still opening is one visit, whichever place it ends up at.
        let kind: Pending.Kind = pending.flatMap { $0.arrived ? nil : $0.kind } ?? .step
        begin(target, kind: kind, select: settled ? model.selection : [], scrollY: settled ? list.scrollY : nil, keepingField: true)
    }

    /// `url` below `old` (or `old` itself), taken to the same place below `new`.
    static func relocated(_ url: URL, from old: URL, to new: URL) -> URL {
        let base = old.standardizedFileURL.pathComponents
        let rest = url.standardizedFileURL.pathComponents.dropFirst(base.count)
        return rest.reduce(new.standardizedFileURL) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    func begin(
        _ folder: URL, kind: Pending.Kind, select: Set<String>, scrollY: Double?, keepingField: Bool = false, orElse fallback: URL? = nil
    ) {
        if kind != .step {
            // A new destination of the user replaces Back and Forward presses that wait.
            stepQueue.removeAll()
            stepGeneration += 1
            isStepping = false
        }
        closePathField()
        pendingReveal = nil
        // Every change of folder ends a search, and what the history keeps of the folder is the folder's own.
        endSearchForNavigation()
        // The old message goes before the commit, which may report: that stays. What a rename reported while the
        // focus left the field, just before this, stays through this one change of folder.
        if let kept = keptMessage, list.statusBar.messageText == kept {
            keptMessage = nil
        } else {
            keptMessage = nil
            list.statusBar.clearMessage()
        }
        answeredRenames = []
        folderChanges += 1
        // A change of folder commits what is typed; the rename runs to its end in the old folder. A window that
        // only follows its renamed folder keeps the field.
        changingFolder = true
        if !keepingField { renameSession?.commitAndDetach() }
        changingFolder = false
        var next = Pending(kind: kind, folder: folder, select: select, scrollY: scrollY, leaving: leavingEntry())
        next.awaitsFirstChange = kind == .initial && folder.isSamePlace(as: model.folder)
        pending = next
        model.open(folder, sort: services.sorts.value.order(for: folder), orElse: fallback)
        if kind != .initial, folder.isSamePlace(as: model.folder) {
            // The rows of this folder are on screen already: nothing will be reported.
            arrive()
            applyPending()
        }
        refreshPathBar()
        refreshNavigationControls()
        onStateChange?(self)
    }

    /// The state of the folder that is left, for the history.
    private func leavingEntry() -> NavigationHistory.Entry {
        if let pending, !pending.arrived, pending.kind == .step {
            return NavigationHistory.Entry(folder: pending.folder, selection: pending.select, scrollY: pending.scrollY ?? 0)
        }
        if model.folder.isSamePlace(as: history.current) {
            return NavigationHistory.Entry(folder: history.current, selection: model.selection, scrollY: list.scrollY)
        }
        return NavigationHistory.Entry(folder: history.current, selection: [], scrollY: 0)
    }

    func modelChanged(_ change: FolderModel.Change) {
        forgetShownRenames()
        preview.selectionChanged()
        renameSessionSees(change)
        // A search began or ended in the same folder: the folder did not change.
        let sameFolder = shownFolder.map { model.folder.isSamePlace(as: $0) } ?? false
        let searchBoundary = change == .replaced && (model.searchState != nil) != wasSearching && sameFolder
        searchModelChanged()
        let first = pending?.awaitsFirstChange == true
        if first { pending?.awaitsFirstChange = false }
        if (change == .replaced && !searchBoundary) || first {
            arrive()
            updateTitle()
            refreshFreeSpace()
            onStateChange?(self)
            cleaningWanted = true
        }
        applyPending()
        if change == .replaced {
            clipboardChanged()
            // Another folder in the list during a drag: its rows are new targets.
            drops.targetsChanged()
        }
        // Once the first rows of a folder are on screen, never while it is only being opened.
        if cleaningWanted, model.state == .loaded {
            cleaningWanted = false
            services.operations.cleanLeftovers(in: model.folder)
        }
        openNewFolderField()
        refreshPathBar()
        refreshNavigationControls()
    }

    /// The rows shown now belong to another folder: update the history.
    private func arrive() {
        let shown = model.folder
        if var current = pending, !current.arrived {
            switch current.kind {
            case .visit: history.visit(shown, leaving: current.leaving)
            case .initial, .step: history.replaceCurrent(with: shown)
            }
            current.arrived = true
            current.folder = shown
            pending = current
        } else {
            // The folder vanished and the model moved up by itself.
            history.replaceCurrent(with: shown)
        }
    }

    /// Selection and scroll position, once the rows are there. A filter typed meanwhile wins.
    private func applyPending() {
        guard let current = pending, current.arrived, model.state != .loading else { return }
        pending = nil
        guard model.state == .loaded, model.filter.isEmpty else { return }
        list.showSelection(current.select)
        if let scrollY = current.scrollY { list.scrollY = scrollY }
    }

    enum Direction { case back, forward }

    /// The back and forward buttons of the mouse and the swipe: exactly the menu commands, and only when the
    /// command could run, so that a press without history leaves an open field alone.
    func navigate(_ direction: Direction) {
        switch direction {
        case .back: if history.canGoBack { goBack(nil) }
        case .forward: if history.canGoForward { goForward(nil) }
        }
    }

    /// A swipe to the right goes back, as in Safari and the Finder.
    func swiped(deltaX: CGFloat) {
        if deltaX > 0 {
            navigate(.back)
        } else if deltaX < 0 {
            navigate(.forward)
        }
    }

    /// Presses are counted: each one goes one step, one after the other, every time from the
    /// history as it is then.
    func step(_ direction: Direction) {
        stepQueue.append(direction)
        if !isStepping { runNextStep() }
    }

    /// A visit that has not arrived yet counts as made when Back or Forward is pressed: Back then
    /// returns to the folder that is shown, with its selection and scroll position, and the
    /// folder that was loading is available through Forward.
    private func commitPendingVisit() {
        guard var current = pending, !current.arrived, current.kind == .visit else { return }
        history.visit(current.folder.standardizedFileURL, leaving: current.leaving)
        current.kind = .step
        pending = current
    }

    private func runNextStep() {
        guard let direction = stepQueue.first else {
            isStepping = false
            return
        }
        isStepping = true
        commitPendingVisit()
        let candidates = direction == .back ? history.backFolders : history.forwardFolders
        guard !candidates.isEmpty else {
            stepQueue.removeFirst()
            runNextStep()
            return
        }
        let generation = stepGeneration
        let version = historyVersion
        let current = history.current
        let exists = services.folderExists
        let timeout = services.checkTimeout
        let checks = services.folderChecks
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Entries known to be gone are dropped; entries that could not be checked in time are
            // passed but stay in the history. After a timeout the rest of that volume is skipped.
            var keeping: [Bool] = []
            var found = false
            var slowVolumes: Set<String> = []
            var slowFolders: [URL] = []
            for candidate in candidates {
                if candidate.isSamePlace(as: current) {
                    keeping.append(false)
                    continue
                }
                // Only the same /Volumes/X, or the folder that hung and what is below it, is skipped.
                let volume = candidate.mountedVolume
                if volume.map(slowVolumes.contains) == true || slowFolders.contains(where: { $0.contains(candidate) }) {
                    keeping.append(true)
                    continue
                }
                switch Self.check(candidate, exists, timeout, checks) {
                case .exists: found = true
                case .gone: keeping.append(false)
                case .timedOut:
                    if let volume { slowVolumes.insert(volume) } else { slowFolders.append(candidate) }
                    keeping.append(true)
                }
                if found { break }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, generation == self.stepGeneration else { return }
                    if version != self.historyVersion {
                        // The history changed while we looked: look again, never apply an old answer.
                        self.runNextStep()
                        return
                    }
                    self.stepQueue.removeFirst()
                    if found { self.takeStep(direction, keeping: keeping) }
                    self.runNextStep()
                }
            }
        }
    }

    private func takeStep(_ direction: Direction, keeping: [Bool]) {
        let ahead = direction == .back ? history.backFolders : history.forwardFolders
        // The entries before the target were dropped or skipped; the target is the next one.
        if ahead.indices.contains(keeping.count), refusesBecauseEjecting(ahead[keeping.count]) { return }
        let leaving = leavingEntry()
        let entry = direction == .back
            ? history.back(leaving: leaving, keeping: keeping)
            : history.forward(leaving: leaving, keeping: keeping)
        guard let entry else { return }
        begin(entry.folder, kind: .step, select: entry.selection, scrollY: entry.scrollY)
    }

    private enum Existence { case exists, gone, timedOut }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = Existence.timedOut
        var value: Existence {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    /// Joins a check another window may be running already; only this caller's own timeout makes
    /// the folder "slow".
    private nonisolated static func check(
        _ url: URL, _ exists: @escaping @Sendable (URL) -> Bool, _ timeout: TimeInterval, _ checks: Lookups<Bool>
    ) -> Existence {
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        checks.request("folder:" + url.standardizedFileURL.path, timeout: timeout, work: { exists(url) }) { outcome in
            if case let .value(found) = outcome { box.value = found ? .exists : .gone }
            done.signal()
        }
        done.wait()
        return box.value
    }

    // MARK: - Showing what another app names

    /// Files of `folder` to mark, some of which the rows may not hold yet.
    struct PendingReveal {
        var folder: URL
        var names: Set<String>
        var missing: [String]
        /// The read that was the newest when they were asked for (`FolderModel.newestRead`).
        var after: Int
        /// A read of its own was asked for.
        var isReading = false
    }

    /// Marks `names` in the folder this window shows or is opening, as soon as the rows hold them, and scrolls to
    /// them. What cannot be shown is said: `missing` were not found on disk, others may turn out to be hidden or
    /// gone. A field that is open commits first, and a file being renamed is marked under its new name. Without names
    /// the window stays as it is.
    func show(_ names: [String], missing: [String]) {
        guard !names.isEmpty else { return sayNotShown(missing: missing, hidden: []) }
        closePathField()
        closeSearchField()
        pendingNewFolder = nil
        // Here and not only in `afterRenames`, which lets a field that waits for the list go on to the next row: that
        // would take the selection again.
        renameSession?.commitAndDetach()
        let folder = model.requestedFolder
        let wanted = Set(names)
        let rows = list.items.filter { wanted.contains($0.key) }
        afterRenames(of: rows, in: folder) { [weak self] renamed in
            guard let self, !self.isClosed, self.model.requestedFolder.isSamePlace(as: folder) else { return }
            let current = wanted.subtracting(rows.map(\.name)).union(renamed.map(\.name))
            // An earlier one that still waits gives way, but what it did not find is still said.
            self.pendingReveal = PendingReveal(
                folder: folder, names: current, missing: (self.pendingReveal?.missing ?? []) + missing, after: self.model.newestRead)
            self.finishReveal()
        }
    }

    /// Once the folder is shown, and after every read of it. A name the rows lack may be newer than they are: that is
    /// decided by a read started after it was asked for.
    func finishReveal() {
        guard var reveal = pendingReveal, pending == nil, model.state != .loading,
            model.folder.isSamePlace(as: model.requestedFolder)
        else { return }
        // The user searches here by now: the hits stay.
        guard model.searchState == nil else { return giveUpReveal() }
        // Another folder: the one asked for vanished, and the model moved up by itself.
        let found = model.folder.isSamePlace(as: reveal.folder) ? model.found(reveal.names) : (listed: [], hidden: [])
        let absent = reveal.names.subtracting(found.listed).subtracting(found.hidden)
        if !absent.isEmpty, !model.hasRead(after: reveal.after) {
            guard !reveal.isReading else { return }
            reveal.isReading = true
            pendingReveal = reveal
            model.reload()
            return
        }
        pendingReveal = nil
        if !found.listed.isEmpty {
            if !model.filter.isEmpty, !found.listed.isSubset(of: list.items.map(\.name)) { list.clearFilter() }
            list.showSelection(found.listed)
            // The list scrolls only when the selection changes.
            if let row = list.table.selectedRowIndexes.first { list.table.scrollRowToVisible(row) }
        }
        // A folder that cannot be read says so itself; whether the files are there is not known then.
        var missing = reveal.missing
        if model.state == .loaded { missing += absent }
        sayNotShown(missing: missing, hidden: Array(found.hidden))
    }

    /// The user chose something else meanwhile.
    func giveUpReveal() {
        guard let reveal = pendingReveal else { return }
        pendingReveal = nil
        sayNotShown(missing: reveal.missing, hidden: [])
    }

    private func sayNotShown(missing: [String], hidden: [String]) {
        guard let text = Strings.notRevealed(missing: missing, hidden: hidden) else { return }
        list.statusBar.addMessage(text, staysUntilSeen: false)
    }

    // MARK: - Path text field

    func submitPath(_ text: String) {
        pathToken += 1
        let token = pathToken
        let relative = model.folder
        let home = services.home
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let target = PathInput.resolve(text, relativeTo: relative, home: home)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finishPath(target, token: token) }
            }
        }
    }

    private func finishPath(_ target: PathInput.Target, token: Int) {
        pathAnswersForTests += 1
        // A late answer after Esc finds a closed field and a newer token.
        guard token == pathToken, pathBar.isEditing else { return }
        switch target {
        case let .folder(url):
            go(to: url)
        case let .file(url):
            go(to: url.deletingLastPathComponent(), select: [url.lastPathComponent])
        case .notFound:
            pathBar.showError()
        }
    }

    private func closePathField() {
        pathToken += 1
        guard pathBar.isEditing else { return }
        pathBar.endEditing()
        window?.makeFirstResponder(list.table)
    }

    func pathEditingEnded() {
        pathToken += 1
        window?.makeFirstResponder(list.table)
    }
}
