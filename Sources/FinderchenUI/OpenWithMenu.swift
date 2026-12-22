import AppKit
import FinderchenKit

/// "Öffnen mit" of the context menu and, in its place while Shift is down, "Immer öffnen mit". Both have a submenu
/// of the applications, which fills itself once they are looked up.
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
        func entry(_ title: String, modifiers: NSEvent.ModifierFlags) -> (item: NSMenuItem, submenu: NSMenu) {
            let submenu = NSMenu(title: title)
            submenu.autoenablesItems = false
            let loading = NSMenuItem(title: Strings.loadingApps, action: nil, keyEquivalent: "")
            loading.isEnabled = false
            submenu.addItem(loading)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.keyEquivalentModifierMask = modifiers
            item.submenu = submenu
            menu.addItem(item)
            return (item, submenu)
        }
        let once = entry(Strings.openWith, modifiers: [])
        let always = entry(Strings.alwaysOpenWith, modifiers: .shift)
        always.item.isAlternate = true
        always.item.isEnabled = AppChoices.canSetDefault(for: items)

        let loadIcons = actions.loadIcons
        func pick(_ choice: Choice) { openWith(folder, items, choice) }
        // The submenus are held weakly: a delivery that comes after the menu is gone has nothing to fill.
        loadApps(types) { [weak first = once.submenu, weak second = always.submenu] choices in
            guard first != nil || second != nil else { return }
            if let first { fill(first, with: choices, always: false, pick: pick) }
            if let second { fill(second, with: choices, always: true, pick: pick) }
            let apps = ([choices.standard].compactMap { $0 } + choices.others).map(\.app.url)
            guard !apps.isEmpty else { return }
            loadIcons?(apps) { [weak first, weak second] icons in
                for submenu in [first, second].compactMap({ $0 }) { show(icons, of: apps, in: submenu) }
            }
        }
    }

    private static func fill(_ menu: NSMenu, with choices: AppChoices, always: Bool, pick: @escaping (Choice) -> Void) {
        menu.removeAllItems()
        func add(_ title: String, _ choice: Choice) -> NSMenuItem {
            let item = ActionItem(title) { pick(choice) }
            menu.addItem(item)
            return item
        }
        func add(_ entry: AppChoices.Entry, title: String) {
            add(title, .app(entry.app, always: always)).representedObject = entry.app.url
        }
        if let standard = choices.standard {
            add(standard, title: Strings.standardApp(standard.title))
            menu.addItem(.separator())
        }
        for other in choices.others { add(other, title: other.title) }
        if !choices.others.isEmpty { menu.addItem(.separator()) }
        _ = add(Strings.otherApp, .other(always: always))
    }

    private static func show(_ icons: [NSImage], of apps: [URL], in menu: NSMenu) {
        for (app, icon) in zip(apps, icons) {
            menu.items.first { $0.representedObject as? URL == app }?.image = icon
        }
    }
}
