import AppKit
import FinderchenKit

extension BrowserWindowController {
    /// "Öffnen mit" in the context menu: what a choice does and where the menu's applications and icons come from.
    func addOpenWith(to actions: inout ContextMenu.Actions) {
        actions.openWith = { [weak self] folder, items, choice in self?.openWith(choice, items, in: folder) }
        // Neither lookup holds the window: an answer may take longer than the window lives.
        actions.loadApps = { [services] types, deliver in
            let registry = services.apps
            // The main queue also runs while a menu is open, so the answer reaches the menu that asked.
            DispatchQueue.global(qos: .userInitiated).async {
                let choices = AppChoices.load(types, from: registry)
                DispatchQueue.main.async { MainActor.assumeIsolated { deliver(choices) } }
            }
        }
        actions.loadIcons = { [services] apps, deliver in
            let icon = services.appIcon
            DispatchQueue.global(qos: .userInitiated).async {
                let icons = apps.map(icon)
                DispatchQueue.main.async { MainActor.assumeIsolated { deliver(icons) } }
            }
        }
    }

    /// A choice in "Öffnen mit" or "Immer öffnen mit" for items of `folder`. A field that is open commits first.
    private func openWith(_ choice: OpenWithMenu.Choice, _ items: [FileItem], in folder: URL) {
        afterRenames(of: items, in: folder) { [weak self] items in
            guard let self else { return }
            switch choice {
            case let .app(app, always):
                self.use(app.url, always: always, for: items, in: folder)
            case let .other(always):
                self.services.chooseApp(self.window) { [weak self] app in
                    if let app { self?.use(app, always: always, for: items, in: folder) }
                }
            }
        }
    }

    /// `always` does not change the default application yet: both entries open the files this one time.
    private func use(_ app: URL, always: Bool, for items: [FileItem], in folder: URL) {
        confirmingMany(items.count) { [weak self] in
            self?.services.openWith(items.map { $0.url(in: folder) }, app)
        }
    }
}
