import AppKit
import FinderchenKit

/// Owns all browser windows: opens, restores and saves them.
@MainActor
final class WindowManager {
    private static let cascadeOffset: CGFloat = 24

    private(set) var controllers: [BrowserWindowController] = []
    let services: Services
    /// The favorites and volumes all windows show.
    let sidebar: SidebarSource
    /// Tests turn this off so that no window ever appears.
    private let showsWindows: Bool
    /// Windows in the order they were in front, the newest last.
    private var recent: [BrowserWindowController] = []
    private var isRestoring = false
    private(set) var isQuitting = false
    /// What other apps asked to show and is not looked up yet, one entry for each event.
    var waitingReveals: [[URL]] = []
    /// The files of one event are being looked up.
    var isLookingUp = false
    /// The app was started by such an event, and no window has opened yet.
    var startsWithReveal = false
    /// What the status bars of all windows show of jobs and receptions, worked out once.
    let jobs: JobBoard
    /// Whether a window is seen at all; one that is not does no work for jobs. Tests replace it.
    var isShowingJobs: (BrowserWindowController) -> Bool = { controller in
        guard let window = controller.window else { return false }
        return window.occlusionState.contains(.visible) && !window.isMiniaturized
    }
    /// Answers whether the app may quit.
    private(set) lazy var quitter = Quitter(
        services: services,
        busy: { [weak self] in
            guard let self else { return Quitter.Busy(jobs: [], receptions: 0, renames: 0) }
            let open = controllers.filter { $0.renameSession != nil }.count
            return Quitter.Busy(
                jobs: services.operations.jobs, receptions: services.receptions.count,
                renames: max(open, unfinishedRenames.count))
        },
        commitRenames: { [weak self] in
            for controller in self?.controllers ?? [] where controller.renameSession?.phase == .editing {
                controller.renameSession?.commitAndDetach()
            }
        })
    /// Windows that missed changes while not seen.
    private var behind: Set<ObjectIdentifier> = []
    private var occlusionObserver: NSObjectProtocol?

    init(services: Services, showsWindows: Bool = true) {
        self.services = services
        self.showsWindows = showsWindows
        sidebar = SidebarSource(services: services)
        if !showsWindows { bringBack = { _ in } }
        let center = services.operations
        let dialogs = services.dialogs
        let receptions = services.receptions
        jobs = JobBoard(
            jobs: { [weak center] in center?.jobs ?? [] }, receptions: { receptions.waiting },
            kind: { [weak dialogs] in dialogs?.kind(of: $0) })
        sidebar.leaveVolume = { [weak self] volume, device in await self?.leaveVolume(volume, device: device) ?? true }
        sidebar.isUsingVolume = { [weak self] volume, device in
            self?.controllers.contains { $0.isOn(volume, device: device) } ?? false
        }
        // The dialogs follow the jobs, so that a cancelled job closes its dialog; they hand every change of the
        // center on through `dialogs.onJobsChanged`, which stays free for the display of running jobs.
        services.dialogs.follow(services.operations)
        services.dialogs.frontWindow = { [weak self] in self?.dialogWindow }
        services.dialogs.onJobsChanged = { [weak self] in
            self?.jobs.refresh()
            self?.quitter.changed()
        }
        services.receptions.onChange = { [weak self] in
            self?.jobs.refresh()
            self?.quitter.changed()
        }
        jobs.onChange = { [weak self] in self?.showJobs() }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
        ) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let controller = self.controllers.first(where: { $0.window === window }) else { return }
                self.services.icons.setSeen(ObjectIdentifier(controller.list), self.isShowingJobs(controller))
                self.windowBecameVisible(controller)
            }
        }
        services.operations.onFoldersChanged = { [weak self] folders in self?.reload(folders) }
        services.operations.onMoved = { [weak self] old, new in self?.moved(from: old, to: new) }
        services.clipboard.onChange = { [weak self] in self?.controllers.forEach { $0.clipboardChanged() } }
        watch(services.sorts, text: { Strings.sortsNotSaved(cause: $0) })
        watch(services.favorites, text: { Strings.favoritesNotSaved(cause: $0) })
        watch(services.windows, text: { Strings.windowsNotSaved(cause: $0) })
        watch(services.view, text: { Strings.viewNotSaved(cause: $0) })
    }

    // MARK: - Operations

    /// Every rename that is not final yet, also those whose window is gone.
    private var unfinishedRenames: [RenameSession] = []

    private func track(_ session: RenameSession) {
        unfinishedRenames.append(session)
        session.onFinal = { [weak self, weak session] in
            guard let session else { return }
            self?.unfinishedRenames.removeAll { $0 === session }
            self?.quitter.changed()
        }
    }

    /// Texts that no window could show, for tests; the app shows them in an alert.
    private(set) var lostMessages: [String] = []
    /// Shows a text that no window could show; `nil` is the alert of the app. Tests record with it.
    var presentAlert: ((String) -> Void)?

    /// The window in front, else the one used last, else any open one.
    var frontController: BrowserWindowController? { frontController { _ in true } }

    /// The same among the open windows that match.
    func frontController(where matches: (BrowserWindowController) -> Bool) -> BrowserWindowController? {
        let open = controllers.filter { !$0.isClosed && matches($0) }
        return open.first { $0.window?.isKeyWindow == true } ?? recent.last { open.contains($0) } ?? open.last
    }

    // MARK: - Settings

    /// Made when it is first asked for and kept from then on, also closed: a change of the standard file manager goes
    /// on without the window and shows when it opens again. Not one of `controllers`: the window manager
    /// neither counts it nor puts a dialog on it. What asks AppKit for the key window (`Opener`) does find it.
    private(set) var settingsWindow: SettingsWindow?

    /// What was last said for the closed settings about a switch that went wrong.
    private var unseenSwitchEnd: String?

    /// "Einstellungen …": the one settings window, in front.
    @discardableResult
    func showSettings() -> SettingsWindow {
        let settings = settingsWindow ?? SettingsWindow(
            services: services, switcher: services.fileManagerSwitch,
            onViewSettingsChange: { [weak self] in self?.viewSettingsChanged() })
        settings.onUnseenEnd = { [weak self] text in
            self?.unseenSwitchEnd = text
            self?.handOn(text, stays: true)
        }
        settingsWindow = settings
        settings.refresh()
        // The settings say it now, next to the state of now.
        notices.removeAll { $0.text == unseenSwitchEnd }
        if showsWindows { settings.showWindow(nil) }
        return settings
    }

    /// `services.view` changed, by the menu or in the settings: every window follows.
    func viewSettingsChanged() {
        controllers.forEach { $0.applyViewSettings() }
        settingsWindow?.viewSettingsChanged()
    }

    // MARK: - Settings that cannot be saved

    /// What the stores reported and no window has shown yet.
    private var notices: [(text: String, stays: Bool)] = []
    /// A notice is on a status bar now; the next one follows when it ends.
    private weak var noticeBar: StatusBar?
    private var isShowingNotice: Bool { noticeBar != nil }

    /// Notices still waiting, for tests.
    var pendingNotices: Int { notices.count }

    /// Each store says once that it cannot write: the status bar of the front window shows it, one text after the
    /// other, and a window that opens later shows what came while there was none.
    private func watch(_ store: JSONStore<some Codable>, text: @escaping @Sendable (Int32?) -> String) {
        store.onWriteFailure = { [weak self] code in
            MainActor.assumeIsolated { self?.addNotice(text(code), stays: false) }
        }
    }

    /// Queues a text for the status bar of the front window, or of the next window that opens.
    func addNotice(_ text: String, stays: Bool) {
        notices.append((text, stays))
        showNextNotice()
    }

    /// The text of the notice on `noticeBar`.
    private var shownNotice: String?

    private func showNextNotice() {
        guard !notices.isEmpty else { return }
        if let bar = noticeBar, bar.holdsStayingMessage, let shown = shownNotice, bar.messageText == shown,
            controllers.contains(where: { !$0.isClosed && $0.list.statusBar === bar }) {
            // A notice that waits for the user would hold the others back until the user acts in that window: they
            // join it instead, and the whole stays.
            let text = ([shown] + notices.map(\.text)).joined(separator: " ")
            notices.removeAll()
            shownNotice = text
            bar.showMessage(text, staysUntilSeen: true)
            return
        }
        guard !isShowingNotice, let target = frontController else { return }
        let bar = target.list.statusBar
        noticeBar = bar
        bar.onMessageEnd = { [weak self, weak bar] in
            bar?.onMessageEnd = nil
            self?.noticeBar = nil
            self?.shownNotice = nil
            self?.showNextNotice()
        }
        let notice = notices.removeFirst()
        shownNotice = notice.text
        bar.showMessage(notice.text, staysUntilSeen: notice.stays)
    }

    /// The staying message of a window that closes, or the end of a change of defaults without its window: on the
    /// window in front, with a staying message there joined, else it waits for the next window (no alert: nothing is
    /// lost by waiting). Not while quitting.
    private func handOn(_ text: String, stays: Bool) {
        guard !isQuitting else { return }
        guard let target = frontController else { return addNotice(text, stays: stays) }
        target.list.statusBar.addMessage(text, staysUntilSeen: stays)
    }

    /// A text for a window that is gone: the status bar of the window in front, else of the one used last. A message
    /// that waits to be seen there is joined, not replaced. Without any window it is an alert.
    func showOnAnyWindow(_ text: String, stays: Bool) {
        if let target = frontController {
            target.list.statusBar.addMessage(text, staysUntilSeen: stays)
            return
        }
        lostMessages.append(text)
        // No alert while the app quits: its question or its end would wait behind a modal loop. The next window
        // shows the text, if there is one.
        guard quitter.phase == .idle else { return notices.append((text, stays)) }
        ModalTurn.run { [weak self] in self?.alert(text, stays: stays) }
    }

    /// The end of `showOnAnyWindow`, a moment later: a window that opened meanwhile, or a quit that began, comes first.
    private func alert(_ text: String, stays: Bool) {
        guard frontController == nil, !isQuitting, quitter.phase == .idle else { return handOn(text, stays: stays) }
        if let presentAlert { return presentAlert(text) }
        guard showsWindows else { return }
        let alert = NSAlert()
        alert.messageText = text
        alert.addButton(withTitle: Strings.ok)
        alert.runModal()
    }

    /// Every window on one of the folders reads it again at once, not only when its watcher gets to it. A window that
    /// searches reads again the hits of those folders that lie in its start folder or below it (the model decides,
    /// by whole path components); a reload would start its whole search again.
    private func reload(_ folders: [URL]) {
        for controller in controllers {
            let model = controller.model
            if model.searchState != nil {
                model.searchFoldersChanged(folders)
            } else if folders.contains(where: { $0.isSamePlace(as: model.requestedFolder) }) {
                model.reload()
            }
        }
    }

    /// A folder was renamed or moved in finderchen: its remembered order, its favourite and the windows on it
    /// follow. A store is written only when something in it changed.
    private func moved(from old: URL, to new: URL) {
        // Commits on their way find their folder, whatever happened to their windows.
        for session in unfinishedRenames { session.folderMoved(from: old, to: new) }
        services.clipboard.moved(from: old, to: new)
        var sorts = services.sorts.value
        sorts.move(from: old, to: new)
        if sorts != services.sorts.value { services.sorts.value = sorts }
        var favorites = services.favorites.value
        favorites.move(from: old, to: new)
        if favorites != services.favorites.value {
            services.favorites.value = favorites
            sidebar.refresh()
        }
        for controller in controllers { controller.follow(from: old, to: new) }
    }

    // MARK: - Jobs

    /// Hands what the board shows to every window that is seen; the others catch up once they are.
    private func showJobs() {
        let items = jobs.items
        for controller in controllers where !controller.isClosed {
            if isShowingJobs(controller) {
                behind.remove(ObjectIdentifier(controller))
                controller.list.statusBar.jobView.update(items)
            } else {
                behind.insert(ObjectIdentifier(controller))
            }
        }
    }

    /// A window that comes into view shows the jobs as they are now.
    func windowBecameVisible(_ controller: BrowserWindowController) {
        guard behind.contains(ObjectIdentifier(controller)), isShowingJobs(controller) else { return }
        behind.remove(ObjectIdentifier(controller))
        controller.list.statusBar.jobView.update(jobs.items)
    }

    /// A click on a job or reception in a status bar.
    func perform(_ command: JobCommand, on key: JobItem.Key) {
        switch key {
        case let .job(id):
            let center = services.operations
            switch command {
            case .pause: center.pause(id)
            case .resume: center.resume(id)
            case .cancel:
                // ✕ is the user's choice: what the job leaves behind is given up.
                services.dialogs.userCancelled(job: id)
                center.cancel(id)
            case .showQuestion: services.dialogs.bringToFront(job: id)
            }
        case let .reception(id):
            guard command == .cancel, let entry = services.receptions.entries.first(where: { $0.id == id }) else { return }
            jobs.endingReceptions.insert(id)
            jobs.refresh()
            entry.finish()
        }
    }

    // MARK: - Opening

    @discardableResult
    func newWindow(
        at folder: URL, select: Set<String> = [], frame: NSRect? = nil, sidebarWidth: Double? = nil, orElse fallback: URL? = nil
    ) -> BrowserWindowController {
        let controller = BrowserWindowController(
            folder: folder, select: select, services: services, sidebar: sidebar, orElse: fallback)
        if let sidebarWidth { controller.sidebarWidth = sidebarWidth }
        controller.renameTracker = { [weak self] session in self?.track(session) }
        controller.onStateChange = { [weak self] _ in self?.saveState() }
        controller.onOpenInNewWindow = { [weak self] url in self?.newWindow(at: url) }
        controller.onSortChange = { [weak self] source, folder in
            guard let self else { return }
            for other in controllers where other !== source { other.syncSort(of: folder) }
        }
        controller.onViewSettingsChange = { [weak self] in self?.viewSettingsChanged() }
        controller.onClose = { [weak self] closed in self?.closed(closed) }
        controller.showElsewhere = { [weak self] text, stays in self?.showOnAnyWindow(text, stays: stays) }
        controller.handOnMessage = { [weak self] text, stays in self?.handOn(text, stays: stays) }
        controller.list.statusBar.jobView.perform = { [weak self] command, key in self?.perform(command, on: key) }
        controller.onBecomeKey = { [weak self] front in
            self?.recent.removeAll { $0 === front }
            self?.recent.append(front)
            self?.services.icons.setFront(ObjectIdentifier(front.list))
        }
        if let window = controller.window {
            window.setFrame(frame ?? nextFrame(size: window.frame.size), display: false)
        }
        controllers.append(controller)
        if showsWindows { controller.showWindow(nil) }
        if !jobs.items.isEmpty {
            if isShowingJobs(controller) {
                controller.list.statusBar.jobView.update(jobs.items)
            } else {
                behind.insert(ObjectIdentifier(controller))
            }
        }
        saveState()
        showNextNotice()
        return controller
    }

    /// Offset a little from the newest window, wrapping to the top left of the screen when it
    /// would leave the screen.
    private func nextFrame(size: NSSize) -> NSRect {
        let screens = Self.screenFrames()
        guard let last = controllers.last?.window?.frame else {
            let area = screens.first ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            return NSRect(
                x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        }
        let moved = NSRect(
            x: last.minX + Self.cascadeOffset, y: last.minY - Self.cascadeOffset, width: last.width, height: last.height)
        let area = screens.first { $0.intersects(last) } ?? screens.first ?? moved
        if area.contains(moved) { return moved }
        return NSRect(x: area.minX + 40, y: area.maxY - last.height - 40, width: last.width, height: last.height)
    }

    // MARK: - Restoring and saving

    /// The window at start: one, in the start folder (home when that is gone).
    func restore() {
        openFirst { newStartWindow(sidebarWidth: $0) }
    }

    /// The first window after the start: `open` makes it with the sidebar width it gets. It has the size, position
    /// and sidebar width of the window used last, fitted onto the screens of now.
    @discardableResult
    func openFirst(_ open: (_ sidebarWidth: Double?) -> BrowserWindowController) -> BrowserWindowController {
        let last = services.windows.value.last
        isRestoring = true
        defer {
            isRestoring = false
            saveState()
        }
        let controller = open(last?.sidebarWidth)
        if let last, !last.frame.isEmpty, let window = controller.window {
            window.setFrame(from: last.frame)
            window.setFrame(Self.fit(window.frame, onto: Self.screenFrames()), display: false)
        }
        return controller
    }

    /// A window in the start folder: at start, and for ⌘N or the Dock icon without a window.
    @discardableResult
    func newStartWindow(sidebarWidth: Double? = nil) -> BrowserWindowController {
        newWindow(at: services.startFolder, sidebarWidth: sidebarWidth, orElse: services.home)
    }

    /// Keeps the window used last (the one last in front, else the newest) for the next start. With no window
    /// left the saved one stays: it is still the one used last.
    func saveState() {
        guard !isRestoring, !isQuitting else { return }
        guard let controller = recent.last(where: { controllers.contains($0) }) ?? controllers.last,
            let window = controller.window
        else { return }
        services.windows.value = [
            SavedWindow(folder: controller.model.requestedFolder, frame: window.frameDescriptor, sidebarWidth: controller.sidebarWidth)
        ]
    }

    /// Writes the state and keeps it: windows that close from now on belong to quitting. Every question of a job
    /// that is still open gets its answer: cancel.
    func prepareForQuit() {
        services.dialogs.answerAll()
        saveState()
        isQuitting = true
        services.flushStores()
    }

    private func closed(_ controller: BrowserWindowController) {
        controllers.removeAll { $0 === controller }
        recent.removeAll { $0 === controller }
        behind.remove(ObjectIdentifier(controller))
        services.icons.forget(ObjectIdentifier(controller.list))
        // A notice on the bar of this window is over with it; the next one goes to another window.
        if noticeBar === controller.list.statusBar { noticeBar = nil }
        saveState()
        showNextNotice()
    }

    // MARK: - Volumes

    /// Sends every window that shows something on the volume to the home folder, all at the same
    /// time, and returns once they have let go of it. False when a window did not within the limit:
    /// the volume must not be ejected then.
    func leaveVolume(_ volume: URL, device: Int32? = nil, limit: TimeInterval = 5) async -> Bool {
        let affected = controllers
        let home = services.home
        return await withTaskGroup(of: Bool.self) { group in
            for controller in affected {
                group.addTask { @MainActor in await controller.leave(volume, device: device, home: home, limit: limit) }
            }
            var all = true
            for await released in group where !released { all = false }
            return all
        }
    }

    /// The window a sheet can go on: the key window if it is one of ours, else the first browser
    /// window on screen.
    var frontWindow: NSWindow? {
        let windows = controllers.compactMap(\.window).filter { $0.isVisible && !$0.isMiniaturized }
        return windows.first { $0.isKeyWindow } ?? windows.first
    }

    /// The window a dialog goes to when the window of its job is closed or minimized: the key window, else the
    /// one used last, else any open one.
    var dialogWindow: NSWindow? {
        let open = controllers.filter { !$0.isClosed && $0.window?.isMiniaturized == false }
        let front = open.first { $0.window?.isKeyWindow == true } ?? recent.last { open.contains($0) } ?? open.last
        return front?.window
    }

    // MARK: - Dock

    /// True when a window is on screen (minimized ones are not).
    var hasWindowOnScreen: Bool {
        controllers.contains { $0.window.map { $0.isVisible && !$0.isMiniaturized } ?? false }
    }

    /// Brings the app to the front. Only the app itself sets it, so that no test does.
    var activate: () -> Void = {}

    /// Asks on a window before many folders open for another app; tests replace it.
    var confirmReveal: (BrowserWindowController, _ count: Int, _ proceed: @escaping () -> Void) -> Void = { window, count, proceed in
        window.confirmingMany(count, proceed: proceed)
    }

    /// Brings a minimized window back and in front; tests replace it.
    var bringBack: (BrowserWindowController) -> Void = { controller in
        controller.window?.deminiaturize(nil)
        controller.showWindow(nil)
    }

    /// A click on the Dock icon. Without any browser window a new one opens in the start folder. With windows
    /// but none on screen (all minimized) the one used last comes back, and no new window opens.
    /// With a window on screen the system does its usual. While the window of a reveal is about to open, that one is
    /// enough. Returns true when this was dealt with here, so the system must not do more.
    @discardableResult
    func handleReopen() -> Bool {
        guard !hasWindowOnScreen else { return false }
        if isRevealing, controllers.isEmpty { return true }
        if let last = recent.last(where: { controllers.contains($0) }) ?? controllers.last {
            bringBack(last)
        } else {
            newStartWindow()
        }
        return true
    }

    // MARK: - Screens

    private static func screenFrames() -> [NSRect] {
        NSScreen.screens.map(\.visibleFrame)
    }

    /// A frame that is not on any screen (a screen was unplugged) is moved onto the first one,
    /// and made smaller if it does not fit.
    static func fit(_ frame: NSRect, onto screens: [NSRect]) -> NSRect {
        guard let first = screens.first else { return frame }
        let minimum = NSSize(width: 100, height: 40)
        let reachable = screens.contains {
            let overlap = $0.intersection(frame)
            return overlap.width >= minimum.width && overlap.height >= minimum.height
        }
        if reachable { return frame }
        let width = min(frame.width, first.width)
        let height = min(frame.height, first.height)
        return NSRect(x: first.midX - width / 2, y: first.midY - height / 2, width: width, height: height)
    }
}
