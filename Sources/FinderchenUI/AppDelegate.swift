import AppKit
import FinderchenKit

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var services: Services?
    private var manager: WindowManager?
    private var accessHint: AccessHint?

    /// The app target creates the delegate outside the main actor.
    public nonisolated override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build()
        let services = Services.make(trasher: SystemTrasher(), pasteboard: .general)
        // Only here: a question while the app is not in front makes the Dock icon jump once.
        services.dialogs.isAppActive = { NSApp.isActive }
        services.dialogs.requestAttention = { _ = NSApp.requestUserAttention(.informationalRequest) }
        let manager = WindowManager(services: services)
        self.services = services
        self.manager = manager
        (NSApp as? FinderchenApplication)?.intercept = { [weak manager] in manager?.quitter.interceptsTerminate() ?? false }
        manager.restore()
        StartMark.watchFirstWindow(of: manager)
        let hint = AccessHint(services: services) { [weak manager] in manager?.frontWindow }
        accessHint = hint
        // After the first window is on screen; the check itself runs in the background.
        hint.checkAtStart()
        NSApp.activate()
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

    /// ⌘N without a browser window in front.
    @objc func newBrowserWindow(_ sender: Any?) {
        openHomeWindow()
    }

    /// "Über finderchen" in the app menu.
    @objc func showAbout(_ sender: Any?) {
        let built = BuildInfo.date(in: Bundle.main.infoDictionary)
        NSApp.orderFrontStandardAboutPanel(options: BuildInfo.aboutOptions(built: built))
    }

    /// "Festplattenvollzugriff …" in the app menu.
    @objc func showDiskAccessHint(_ sender: Any?) {
        accessHint?.showOnRequest()
    }

    private func openHomeWindow() {
        guard let services, let manager else { return }
        manager.newWindow(at: services.home)
    }
}
