import AppKit
import FinderchenKit

/// "Öffnen mit" of the context menu, which reads "Immer öffnen mit" while Shift is down. Its submenu of the
/// applications fills itself once they are looked up.
@MainActor
enum OpenWithMenu {
    enum Choice: Equatable {
        case app(AppInfo, always: Bool)
        /// "Anderes Programm…": the user still has to choose one.
        case other(always: Bool)
    }

    /// Adds nothing without the actions, or when the items are nothing to open with another application.
    static func add(to menu: NSMenu, for items: [FileItem], in folder: URL, actions: ContextMenu.Actions) {
        guard let openWith = actions.openWith, let loadApps = actions.loadApps, let types = AppChoices.types(of: items)
        else { return }
        let item = OpenWithItem(canSetDefault: AppChoices.canSetDefault(for: items))
        menu.addItem(item)
        menu.delegate = item

        let mode = item.mode
        let loadIcons = actions.loadIcons
        // The item is held weakly: a delivery that comes after the menu is gone has nothing to fill.
        loadApps(types) { [weak item] choices in
            guard let item else { return }
            fill(item.apps, with: choices) { app in
                openWith(folder, items, app.map { .app($0, always: mode.always) } ?? .other(always: mode.always))
            }
            item.showMode()
            let apps = ([choices.standard].compactMap { $0 } + choices.others).map(\.app.url)
            guard !apps.isEmpty else { return }
            loadIcons?(apps) { [weak item] icons in
                if let item { show(icons, of: apps, in: item.apps) }
            }
        }
    }

    /// `pick`: gets the application, or `nil` for "Anderes Programm…".
    private static func fill(_ menu: NSMenu, with choices: AppChoices, pick: @escaping (AppInfo?) -> Void) {
        menu.removeAllItems()
        func add(_ title: String, _ app: AppInfo?) {
            let item = ActionItem(title) { pick(app) }
            item.representedObject = app?.url
            menu.addItem(item)
        }
        if let standard = choices.standard {
            add(Strings.standardApp(standard.title), standard.app)
            menu.addItem(.separator())
        }
        for other in choices.others { add(other.title, other.app) }
        if !choices.others.isEmpty { menu.addItem(.separator()) }
        add(Strings.otherApp, nil)
    }

    private static func show(_ icons: [NSImage], of apps: [URL], in menu: NSMenu) {
        for (app, icon) in zip(apps, icons) {
            menu.items.first { $0.representedObject as? URL == app }?.image = icon
        }
    }
}

/// One item for both meanings. A second item as alternate has a submenu of its own, so the open submenu would close
/// and open again with every press of Shift.
@MainActor
final class OpenWithItem: NSMenuItem, NSMenuDelegate {
    /// What the item says now, and so what a choice does.
    final class Mode {
        fileprivate(set) var always = false
    }

    /// The keys that are down, whatever the events of the open menu are doing.
    static var modifiers: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }

    let mode = Mode()
    let apps = NSMenu(title: Strings.openWith)
    private let canSetDefault: Bool
    private var timer: Timer?

    init(canSetDefault: Bool) {
        self.canSetDefault = canSetDefault
        super.init(title: Strings.openWith, action: nil, keyEquivalent: "")
        apps.autoenablesItems = false
        let loading = NSMenuItem(title: Strings.loadingApps, action: nil, keyEquivalent: "")
        loading.isEnabled = false
        apps.addItem(loading)
        submenu = apps
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    /// Follows the Shift key.
    @objc func followKeys() {
        let always = Self.modifiers().contains(.shift)
        guard always != mode.always else { return }
        mode.always = always
        showMode()
    }

    /// Files whose default cannot be set leave nothing to choose while Shift is down.
    func showMode() {
        title = mode.always ? Strings.alwaysOpenWith : Strings.openWith
        for case let app as ActionItem in apps.items { app.isEnabled = canSetDefault || !mode.always }
    }

    // MARK: - While the context menu is open

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Wide enough for the longer title, so that the submenu stays where it is.
        title = Strings.alwaysOpenWith
        menu.minimumWidth = max(menu.minimumWidth, menu.size.width)
        showMode()
        followKeys()
    }

    func menuWillOpen(_ menu: NSMenu) {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.03, target: self, selector: #selector(followKeys), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// The mode stays: the action of a choice may run after this.
    func menuDidClose(_ menu: NSMenu) {
        timer?.invalidate()
        timer = nil
    }
}
