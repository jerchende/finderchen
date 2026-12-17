import AppKit

/// The hint that explains Full Disk Access: a sheet at the first window, shown at the start while
/// access is missing and the hint was not answered yet, and on request from the app menu.
@MainActor
final class AccessHint {
    static let settingsPage = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    /// Shows the alert as a sheet of the window; tests replace it by a recorder.
    var presentSheet: (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = { alert, window, completion in
        alert.beginSheetModal(for: window, completionHandler: completion)
    }

    private let services: Services
    private let window: () -> NSWindow?

    /// `window` is the window to put the sheet on, if there is one on screen.
    init(services: Services, window: @escaping () -> NSWindow?) {
        self.services = services
        self.window = window
    }

    // MARK: - Alerts

    static func hintAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = Strings.accessHintTitle
        alert.informativeText = Strings.accessHintText
        alert.addButton(withTitle: Strings.openSystemSettings)
        alert.addButton(withTitle: Strings.later)
        return alert
    }

    static func grantedAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = Strings.accessGranted
        alert.addButton(withTitle: Strings.ok)
        return alert
    }

    // MARK: - Start and menu

    /// Checks in the background after the first window is visible, so the start is not slower.
    func checkAtStart() {
        guard !services.view.value.accessHintDismissed else { return }
        check { [weak self] granted in self?.handleStart(granted: granted) }
    }

    /// The menu item: the hint again, or the news that nothing is missing.
    func showOnRequest() {
        check { [weak self] granted in self?.handleRequest(granted: granted) }
    }

    func handleStart(granted: Bool) {
        guard !granted, !services.view.value.accessHintDismissed else { return }
        showHint()
    }

    func handleRequest(granted: Bool) {
        if granted {
            guard let target = freeWindow() else { return }
            presentSheet(Self.grantedAlert(), target) { _ in }
        } else {
            showHint()
        }
    }

    private func check(_ done: @escaping (Bool) -> Void) {
        let probe = services.diskAccess
        DispatchQueue.global(qos: .utility).async {
            let granted = probe()
            DispatchQueue.main.async { MainActor.assumeIsolated { done(granted) } }
        }
    }

    /// Without a window that can take a sheet nothing is shown and nothing is counted as
    /// dismissed: the hint tries again at the next start.
    private func showHint() {
        guard let target = freeWindow() else { return }
        presentSheet(Self.hintAlert(), target) { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn { self.services.openURL(Self.settingsPage) }
            self.services.view.value.accessHintDismissed = true
        }
    }

    private func freeWindow() -> NSWindow? {
        guard let target = window(), target.attachedSheet == nil else { return nil }
        return target
    }
}
