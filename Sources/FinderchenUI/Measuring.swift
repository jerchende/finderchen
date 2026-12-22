import AppKit
import FinderchenKit
import UniformTypeIdentifiers

/// A single line on standard error that marks a moment of the start, for `scripts/measure.sh`.
/// It only exists when the environment variable FINDERCHEN_MEASURE_START is set: without it the
/// marks and the observer below are never created and cost nothing. No file, no network.
public enum StartMark {
    static let enabled = getenv("FINDERCHEN_MEASURE_START") != nil

    /// Writes `finderchen-measure <label> <nanoseconds>` with the monotonic clock of this Mac, the
    /// same clock the measuring tool reads when it starts the process.
    public static func write(_ label: String) {
        guard enabled else { return }
        fputs("finderchen-measure \(label) \(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))\n", stderr)
    }

    /// Marks "first-window-drawn" once the first window is on screen with its rows shown and
    /// laid out. The check runs after the display cycle of each pass through the run loop, so it
    /// sees what that pass has drawn. Not measured: the time until the display shows the frame.
    @MainActor
    static func watchFirstWindow(of manager: WindowManager) {
        guard enabled else { return }
        var observer: CFRunLoopObserver?
        observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 3_000_000
        ) { _, _ in
            MainActor.assumeIsolated {
                guard let controller = manager.controllers.first, controller.isDrawn else { return }
                if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                write("first-window-drawn")
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}

extension BrowserWindowController {
    /// The window is on screen and the list shows all rows of the folder, laid out and displayed.
    var isDrawn: Bool {
        guard let window, window.isVisible, !window.viewsNeedDisplay else { return false }
        return model.state == .loaded && model.folder.isSamePlace(as: model.requestedFolder)
            && list.table.numberOfRows == model.rows.count && list.table.numberOfRows == list.items.count
    }
}

/// Answers nothing: the archives of the measurement meet no conflict and no failure; if one comes anyway the job ends.
private struct NoQuestions: TransferDecider {
    func resolve(_ conflict: Conflict) -> (choice: ConflictChoice, forAll: Bool)? { nil }
    func handle(_ failure: FileFailure) -> FailureChoice { .cancel }
    func confirmPermanentDeletion(of urls: [URL]) -> Bool { false }
}

/// The measurements never trash anything.
private struct NoTrash: Trasher {
    func trash(_ url: URL) throws -> URL { throw FileFailure(url: url, reason: .noTrash) }
}

/// The measurements ask for no applications and change no default.
private struct NoApps: AppRegistry {
    func apps(for type: UTType) -> [AppInfo] { [] }
    func defaultApp(for type: UTType) -> AppInfo? { nil }
    func info(of app: URL) -> AppInfo { AppInfo(url: app, bundleID: nil, name: "", version: nil) }
    func setDefault(_ app: URL, for type: UTType) async throws { throw CocoaError(.featureUnsupported) }
}

/// Knows no standard file manager and changes none.
private struct NoViewer: FileManagerRegistry {
    func fileViewer() -> FileViewerEntry { .absent }
    func setFileViewer(_ bundleID: String?) -> Bool { false }
}

/// One real browser window (real list, model and services) for the measuring tool.
/// Everything the window reads and writes lives in `supportDirectory`.
///
/// "Drawn" means: the rows are laid out and displayed, and the transaction is committed to the
/// render server (`CATransaction.flush()`). Not measured: the time the GPU and the display take
/// after that, which no code in the process can see.
///
/// Conditions of the numbers:
/// - Opens are measured with a warm file system cache: the folders were just created and are read
///   several times. A folder not read since the Mac started takes longer.
/// - Type and folder icons are cached; the real icons of folders and packages may arrive later
///   (a placeholder is drawn first), so they are not in the time.
/// - A filter time starts when the text arrives in the app (the call of the list), not at the key
///   press: the system's event delivery before that is not included. The same holds for the text of a search.
/// - A search time includes the pause of `FolderModel.searchDelay` after the text; "drawn" for a hit means that the
///   list holds the row of the hit and the window has displayed it.
@_spi(Measure)
@MainActor
public final class MeasuredBrowser {
    private let controller: BrowserWindowController
    /// A pasteboard of its own, released on close: the measurement never touches the user's.
    private let pasteboard = NSPasteboard.withUniqueName()
    public var window: NSWindow { controller.window! }

    /// Own settings only: no favorites, no drives, the hint about Full Disk Access dismissed.
    /// `folderReader`: how folders are read for the window and its searches; a test puts in one that holds.
    public init(supportDirectory: URL, folder: URL, folderReader: FolderModel.Reader? = nil) {
        var services = Services.make(
            supportDirectory: supportDirectory, trasher: NoTrash(), finder: nil, apps: NoApps(), viewer: NoViewer(),
            pasteboard: pasteboard)
        services.home = supportDirectory
        services.favorites.value = Favorites(folders: [])
        services.view.value.accessHintDismissed = true
        services.volumes = { [] }
        if let folderReader { services.folderReader = folderReader }
        controller = BrowserWindowController(folder: folder, select: [], services: services)
        // The app's window manager reads a folder again at once when a job reports it (`WindowManager.reload`). The
        // measured window has no manager; without this the rename waits for the folder watcher and its calm time,
        // which depends on how long ago the last read was and is not the path the app takes.
        services.operations.onFoldersChanged = { [weak controller] folders in
            MainActor.assumeIsolated {
                guard let controller else { return }
                for folder in folders where folder.isSamePlace(as: controller.model.requestedFolder) {
                    controller.model.reload()
                }
            }
        }
    }

    /// Puts the window on the main screen. It has to be on screen to be drawn, and it floats so
    /// that a click into another app does not cover it.
    public func show() {
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        window.setFrame(
            NSRect(x: area.minX + 40, y: area.maxY - BrowserWindowController.defaultSize.height - 40,
                   width: BrowserWindowController.defaultSize.width, height: BrowserWindowController.defaultSize.height),
            display: false)
        window.level = .floating
        window.orderFrontRegardless()
    }

    public func close() {
        window.close()
        pasteboard.releaseGlobally()
    }

    public var isVisibleOnScreen: Bool { window.occlusionState.contains(.visible) }
    public var rowCount: Int { controller.list.items.count }
    /// How far the list is scrolled, in points; a test that does not move it measures nothing.
    public var scrollOffset: Double { controller.list.scrollY }

    private func isShown(_ folder: URL) -> Bool {
        controller.model.state == .loaded && controller.model.folder.isSamePlace(as: folder)
            && controller.model.requestedFolder.isSamePlace(as: folder)
    }

    /// Runs the run loop until `condition` holds; false on timeout.
    private func spin(timeout: TimeInterval = 30, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.current.run(mode: .default, before: deadline)
        }
        return true
    }

    /// Lays out and displays what changed and commits it to the render server; returns the time
    /// since `start`. `CATransaction.flush()` returns once the commit is sent. Waiting for a
    /// completion block instead would wait for the next tick of the display and add up to one
    /// frame of waiting that is not work of the app (it added 7 ms to an idle list).
    private func drawn(since start: UInt64) -> Double {
        window.displayIfNeeded()
        CATransaction.flush()
        return Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6
    }

    /// Opens a folder; milliseconds from the request until its rows are drawn, nil on timeout.
    public func open(_ folder: URL) -> Double? {
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        controller.go(to: folder)
        guard spin(until: { isShown(folder) }) else { return nil }
        return drawn(since: start)
    }

    /// The name shown in a row of the list, or nil when there is none.
    public func rowName(at index: Int) -> String? {
        let items = controller.list.items
        return items.indices.contains(index) ? items[index].name : nil
    }

    /// Renames a file the way the user does: the field opens over its row (not timed), the new name is typed (not
    /// timed), and from Return the time runs until the list shows the new name at the row of the old one and has
    /// drawn it. The center, the watcher and the read in the background are part of it, as far as the list waits for
    /// them. Nil on timeout, when there is no such row, or when the rename did not happen.
    public func rename(_ old: String, to new: String, timeout: TimeInterval = 30) -> Double? {
        guard let row = controller.list.items.firstIndex(where: { $0.name == old }) else { return nil }
        controller.list.showSelection([old])
        controller.renameSelection(nil)
        guard let session = controller.renameSession, session.item.name == old else { return nil }
        session.field.stringValue = new
        window.displayIfNeeded()
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        session.commit(then: .stay)
        // The row index stays the same for a name next to the old one; a search of all rows per turn of the run
        // loop would be part of the time.
        let shown = spin(timeout: timeout) {
            controller.renameSession == nil && controller.list.items.indices.contains(row)
                && controller.list.items[row].name == new
        }
        guard shown else { return nil }
        return drawn(since: start)
    }

    /// Settles anything still going on (icons, watchers) before the next measurement.
    /// Handles events too: macOS reports through them whether the window is visible.
    public func settle(_ seconds: TimeInterval = 0.05) {
        let app = NSApplication.shared
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let event = app.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) { app.sendEvent(event) }
        }
    }

    /// One typed character; milliseconds until the filtered rows are drawn.
    public func type(_ text: String) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        controller.list.table.onText?(text)
        return drawn(since: start)
    }

    /// Escape, as the user presses it: clears the filter.
    public func clearFilter() {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)
        else { return }
        _ = controller.list.table.onKey?(.escape, event)
        _ = drawn(since: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
    }

    public func scrollToTop() {
        controller.list.scrollY = 0
        _ = drawn(since: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
    }

    /// One page down (the visible height less one row, like Page Down); milliseconds until the
    /// new rows are drawn. The list scrolls itself, the way a restored scroll position does.
    public func pageDown() -> Double {
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let list = controller.list
        list.scrollY += Double(list.table.visibleRect.height - ListMetrics.rowHeight)
        return drawn(since: start)
    }

    // MARK: - Search

    /// The state of the search is that of the text last put in: its hits are shown, and the list holds them.
    private var listShowsHits: Bool {
        guard let state = controller.model.searchState, state.showsHitsOfText else { return false }
        return !controller.model.rows.isEmpty && controller.list.items.count == controller.model.rows.count
    }

    private var searchHasEnded: Bool {
        switch controller.model.searchState?.phase {
        case .finished?, .capped?, .failed?: true
        default: false
        }
    }

    /// Whether the scan of the typed text is still reading folders.
    public var isSearchRunning: Bool { controller.model.searchState?.phase == .searching }
    /// The text the search was last given.
    public var searchText: String? { controller.model.searchState?.text }
    /// Runs the loop until the search of `text` is finished and the list shows its `count` hits; false on timeout.
    public func waitForHits(of text: String, count: Int, timeout: TimeInterval = 30) -> Bool {
        spin(timeout: timeout) {
            guard let state = controller.model.searchState else { return false }
            return state.text == text && state.phase == .finished && state.showsHitsOfText && state.hits == count
                && controller.list.items.count == count
        }
    }
    /// The hits the search shows.
    public var hitCount: Int { controller.model.searchState?.hits ?? 0 }

    /// ⌘F and the text, as the user does it: the field opens (not timed) and `text` is put in; the time runs from there
    /// until the list shows and has drawn the first hit, including the pause before the scan starts. The scan goes on.
    /// Nil on timeout or when the search ends without a hit.
    private func enter(_ text: String, timeout: TimeInterval) -> (start: UInt64, first: Double)? {
        controller.find(nil)
        window.displayIfNeeded()
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        controller.pathBar.searchField.replace(with: text)
        guard spin(timeout: timeout, until: { listShowsHits || searchHasEnded }), listShowsHits else { return nil }
        return (start, drawn(since: start))
    }

    /// Milliseconds from the text until the first hit is drawn; the scan goes on (see `isSearchRunning`).
    public func beginSearch(_ text: String, timeout: TimeInterval = 30) -> Double? {
        enter(text, timeout: timeout)?.first
    }

    /// A search to its end: milliseconds from the text until the first hit is drawn, and until the search is finished
    /// and the list shows all hits, drawn. Both include the pause before the scan starts. Nil on timeout, without a hit,
    /// or when the search ends at its hit limit or fails.
    public func search(_ text: String, timeout: TimeInterval = 30) -> (first: Double, finished: Double)? {
        guard let entered = enter(text, timeout: timeout) else { return nil }
        let allShown = {
            self.controller.model.searchState?.phase == .finished
                && self.controller.list.items.count == self.controller.model.rows.count
        }
        guard spin(timeout: timeout, until: allShown) else { return nil }
        return (entered.first, drawn(since: entered.start))
    }

    /// One character typed into the open search field, as the field reports it; milliseconds from there until what
    /// the window shows of it is drawn. Called while a scan runs, it is a key press during a search.
    public func typeInSearch(_ character: String) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        controller.pathBar.searchField.append(character)
        return drawn(since: start)
    }

    /// Esc in the field: the search ends and the folder shows again. Waits until it does.
    public func endSearch(timeout: TimeInterval = 30) -> Bool {
        controller.endSearchByUser()
        return spin(timeout: timeout, until: { controller.model.searchState == nil && controller.model.state == .loaded })
    }

    /// CPU time of this process, user and system, over `seconds` of doing nothing: the run loop only waits, and it
    /// does not handle events. Whatever the window keeps running (the watcher of the hits, timers) is in it, and
    /// nothing else of the tool.
    public func idleCPU(seconds: TimeInterval) -> Double? {
        guard let before = Self.processCPUSeconds() else { return nil }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.current.run(mode: .default, before: end) }
        guard let after = Self.processCPUSeconds() else { return nil }
        return after - before
    }

    private static func processCPUSeconds() -> Double? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(info.pti_total_user + info.pti_total_system) * Double(base.numer) / Double(base.denom) / 1e9
    }

    // MARK: - Packing and unpacking

    /// Waits for what the job of the center answers; the job runs in the real queue.
    private func finished(_ start: @escaping @MainActor (OperationCenter) async -> OperationOutcome, timeout: TimeInterval)
        -> (outcome: OperationOutcome, milliseconds: Double)?
    {
        let center = controller.services.operations
        var outcome: OperationOutcome?
        let begin = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var end = begin
        Task { @MainActor in
            outcome = await start(center)
            end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        }
        guard spin(timeout: timeout, until: { outcome != nil }), let outcome else {
            // The job must not run on while the next rows are measured: cancel it and wait for its end, bounded.
            var ended = false
            Task { @MainActor in
                await center.cancelAll()
                ended = true
            }
            _ = spin(timeout: 15, until: { ended })
            return nil
        }
        return (outcome, Double(end - begin) / 1e6)
    }

    /// Packs `item` the way the menu does (`OperationCenter.pack`: the one queue, the real job) and returns the
    /// archive; milliseconds from the call until the center reports the end. Nil unless an archive was made.
    public func pack(_ item: URL, timeout: TimeInterval = 120) -> (archive: URL, milliseconds: Double)? {
        guard let done = finished({ await $0.pack([item], severalName: Strings.archiveName, decider: NoQuestions()) }, timeout: timeout),
            done.outcome.failure == nil, !done.outcome.isCancelled, done.outcome.placed.count == 1
        else { return nil }
        return (done.outcome.placed[0], done.milliseconds)
    }

    /// Unpacks `archive` beside itself (`OperationCenter.unpack`) and returns what was made; milliseconds as for `pack`.
    public func unpack(_ archive: URL, timeout: TimeInterval = 120) -> (result: URL, milliseconds: Double)? {
        guard let done = finished({ await $0.unpack([archive], decider: NoQuestions()) }, timeout: timeout),
            done.outcome.failure == nil, !done.outcome.isCancelled, done.outcome.placed.count == 1
        else { return nil }
        return (done.outcome.placed[0], done.milliseconds)
    }
}
