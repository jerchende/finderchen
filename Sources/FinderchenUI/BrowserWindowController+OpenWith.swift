import AppKit
import FinderchenKit
import UniformTypeIdentifiers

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
        actions.loadIcons = { [weak self, services] apps, deliver in
            let icon = services.appIcon
            let dark = IconProvider.isDark(self?.window?.effectiveAppearance ?? NSApplication.shared.effectiveAppearance)
            DispatchQueue.global(qos: .userInitiated).async {
                // Drawn here: a system icon renders when first drawn, which would be while the menu is open.
                let icons = apps.map { IconProvider.render(icon($0), dark: dark) }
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

    private func use(_ app: URL, always: Bool, for items: [FileItem], in folder: URL) {
        confirmingMany(items.count) { [weak self] in
            guard let self else { return }
            // A rename finished just before may have taken the extension: then the files only open.
            if always, AppChoices.canSetDefault(for: items), let types = AppChoices.types(of: items) {
                self.openAlways(items, of: types, in: folder, with: app)
            } else {
                self.services.openWith(items.map { $0.url(in: folder) }, app)
            }
        }
    }

    /// Changes the default application first and opens the files after the answer, whatever it was: opened first, the
    /// application could cover the system's question. That question may stay open for as long as the user likes, so
    /// nothing here keeps the window: once it is gone, another one shows the end.
    private func openAlways(_ items: [FileItem], of types: [UTType], in folder: URL, with app: URL) {
        let hint = UUID()
        let files = items.map { $0.url(in: folder) }
        let typed = zip(files, items).compactMap { file, item in AppChoices.type(of: item).map { (url: file, type: $0) } }
        if !list.statusBar.holdsStayingMessage { list.statusBar.clearMessage() }
        Task { @MainActor [weak self, services, showElsewhere] in
            let registry = services.apps
            let info = await Task.detached { registry.info(of: app) }.value
            self?.startWaiting(hint, text: Strings.waitingForDefaultApp(info, for: items))
            let outcome = await services.defaultAppChange.run(
                info, types: types, files: typed, timeLimit: services.checkTimeout
            ) { @MainActor [weak self] in self?.endWaiting(hint) }
            // Before the message: without any window that is an alert, which returns only when it is closed.
            services.openWith(files, app)
            let text = Strings.defaultAppEnd(outcome, app: info, for: items)
            // Something is not as chosen: that waits to be seen, the application may cover the window now.
            let stays = !outcome.keptOverrides.isEmpty || outcome.results.contains {
                $0.result != .changed && $0.result != .alreadySet
            }
            if let self, !self.isClosed {
                self.list.statusBar.addMessage(text, staysUntilSeen: stays)
            } else {
                showElsewhere?(text, stays)
            }
        }
    }

    /// The status bar shows the oldest change of this window that still waits.
    private func startWaiting(_ id: UUID, text: String) {
        guard !isClosed else { return }
        defaultAppHints.append((id, text))
        list.statusBar.waitingText = defaultAppHints.first?.text
    }

    private func endWaiting(_ id: UUID) {
        defaultAppHints.removeAll { $0.id == id }
        list.statusBar.waitingText = defaultAppHints.first?.text
    }
}
