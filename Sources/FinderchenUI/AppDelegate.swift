import AppKit
import FinderchenKit

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var services: Services?
    private var manager: WindowManager?
    private var accessHint: AccessHint?
    /// What other apps asked to show before the start was finished: that event comes first.
    private var revealed: [URL] = []

    /// The app target creates the delegate outside the main actor.
    public nonisolated override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build()
        let services = Services.make(
            trasher: SystemTrasher(), finder: SystemFinder(), apps: SystemApps(), viewer: SystemFileViewer(),
            pasteboard: .general)
        // Only here: a question while the app is not in front makes the Dock icon jump once.
        services.dialogs.isAppActive = { NSApp.isActive }
        services.dialogs.requestAttention = { _ = NSApp.requestUserAttention(.informationalRequest) }
        let manager = WindowManager(services: services)
        manager.activate = { NSApp.activate() }
        self.services = services
        (NSApp as? FinderchenApplication)?.intercept = { [weak manager] in manager?.quitter.interceptsTerminate() ?? false }
        begin(with: manager)
        StartMark.watchFirstWindow(of: manager)
        let hint = AccessHint(services: services) { [weak manager] in manager?.frontWindow }
        accessHint = hint
        // The check runs in the background. Its hint needs a window: when a reveal has not opened one by then, the
        // hint waits for the next start.
        hint.checkAtStart()
        NSApp.activate()
    }

    /// The first window, or the ones for what other apps asked to show meanwhile.
    func begin(with manager: WindowManager) {
        self.manager = manager
        manager.start(revealing: revealed)
        revealed = []
    }

    /// "Im Finder zeigen" of other apps, once finderchen takes the Finder's place, and a folder opened with
    /// finderchen: both come as this event, which does not tell them apart.
    public func application(_ application: NSApplication, open urls: [URL]) {
        if let manager { manager.reveal(urls) } else { revealed += urls }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// A click on the Dock icon: without any browser window a new one opens, with only minimized
    /// windows the one used last comes back.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // The manager deals with it when nothing is on screen; the system must then do nothing.
        guard let manager else { return true }
        return !manager.handleReopen()
    }

    /// Asks first while something runs; see `Quitter`.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        manager?.quitter.shouldTerminate() ?? .terminateNow
    }

    public func applicationWillTerminate(_ notification: Notification) {
        manager?.prepareForQuit()
    }

    /// ⌘N without a browser window in front: a window in the start folder.
    @objc func newBrowserWindow(_ sender: Any?) {
        manager?.newStartWindow()
    }

    /// "Über finderchen" in the app menu.
    @objc func showAbout(_ sender: Any?) {
        let built = BuildInfo.date(in: Bundle.main.infoDictionary)
        NSApp.orderFrontStandardAboutPanel(options: BuildInfo.aboutOptions(built: built))
    }

    /// "Einstellungen …" in the app menu.
    @objc func showSettings(_ sender: Any?) {
        manager?.showSettings()
    }

    /// "Festplattenvollzugriff …" in the app menu.
    @objc func showDiskAccessHint(_ sender: Any?) {
        accessHint?.showOnRequest()
    }
}
