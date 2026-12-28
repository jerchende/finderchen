import AppKit

/// Actions sent to the responder chain by the menu; windows implement the ones they support.
@objc protocol BrowserActions {
    func newBrowserWindow(_ sender: Any?)
    func openSelection(_ sender: Any?)
    func copyPath(_ sender: Any?)
    func renameSelection(_ sender: Any?)
    func togglePreview(_ sender: Any?)
    func showDiskAccessHint(_ sender: Any?)
    func ejectVolume(_ sender: Any?)
    func toggleHiddenFiles(_ sender: Any?)
    func reloadFolder(_ sender: Any?)
    func goBack(_ sender: Any?)
    func goForward(_ sender: Any?)
    func goToEnclosingFolder(_ sender: Any?)
    func enterPath(_ sender: Any?)
    func newFolder(_ sender: Any?)
    func moveToTrash(_ sender: Any?)
    func packSelection(_ sender: Any?)
    func unpackSelection(_ sender: Any?)
    func moveItemsHere(_ sender: Any?)
    func undoOperation(_ sender: Any?)
    func find(_ sender: Any?)
    func showInFolder(_ sender: Any?)
}

enum MainMenu {
    static func build() -> NSMenu {
        let main = NSMenu()
        addSubmenu(to: main, title: Strings.appName, menu: appMenu())
        addSubmenu(to: main, title: Strings.fileMenu, menu: fileMenu())
        addSubmenu(to: main, title: Strings.editMenu, menu: editMenu())
        addSubmenu(to: main, title: Strings.viewMenu, menu: viewMenu())
        addSubmenu(to: main, title: Strings.goMenu, menu: goMenu())
        let window = windowMenu()
        addSubmenu(to: main, title: Strings.windowMenu, menu: window)
        NSApp?.windowsMenu = window
        return main
    }

    private static func addSubmenu(to menu: NSMenu, title: String, menu submenu: NSMenu) {
        submenu.title = title
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }

    @discardableResult
    private static func add(
        _ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        menu.addItem(item)
        return item
    }

    private static func functionKey(_ key: Int) -> String {
        String(UnicodeScalar(key)!)
    }

    private static func appMenu() -> NSMenu {
        let menu = NSMenu()
        add(menu, Strings.about, #selector(AppDelegate.showAbout(_:)))
        menu.addItem(.separator())
        add(menu, Strings.settingsMenu, #selector(AppDelegate.showSettings(_:)), ",")
        add(menu, Strings.diskAccessMenu, #selector(BrowserActions.showDiskAccessHint(_:)))
        menu.addItem(.separator())
        add(menu, Strings.hide, #selector(NSApplication.hide(_:)), "h")
        add(menu, Strings.hideOthers, #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        add(menu, Strings.showAll, #selector(NSApplication.unhideAllApplications(_:)))
        menu.addItem(.separator())
        add(menu, Strings.quit, #selector(NSApplication.terminate(_:)), "q")
        return menu
    }

    private static func fileMenu() -> NSMenu {
        let menu = NSMenu()
        add(menu, Strings.newWindow, #selector(BrowserActions.newBrowserWindow(_:)), "n")
        add(menu, Strings.newFolder, #selector(BrowserActions.newFolder(_:)), "n", [.command, .shift])
        add(menu, Strings.open, #selector(BrowserActions.openSelection(_:)), functionKey(NSDownArrowFunctionKey))
        add(menu, Strings.preview, #selector(BrowserActions.togglePreview(_:)), "y")
        add(menu, Strings.rename, #selector(BrowserActions.renameSelection(_:)), "r", [.command, .shift])
        menu.addItem(.separator())
        add(menu, Strings.find, #selector(BrowserActions.find(_:)), "f")
        // No key of its own: ⌘↑ belongs to "Übergeordneter Ordner", which shows the folder of a chosen hit. A second
        // item with the key would take it even while disabled.
        add(menu, Strings.showInFolder, #selector(BrowserActions.showInFolder(_:)))
        menu.addItem(.separator())
        add(menu, Strings.copyPath, #selector(BrowserActions.copyPath(_:)), "c", [.command, .shift])
        // The Finder's key works too. Hidden, so the menu shows the command once.
        let findersKey = add(menu, Strings.copyPath, #selector(BrowserActions.copyPath(_:)), "c", [.command, .option])
        findersKey.isHidden = true
        findersKey.allowsKeyEquivalentWhenHidden = true
        // No keys: nothing that changes this many files should sit under a key by accident.
        add(menu, Strings.packAsZip, #selector(BrowserActions.packSelection(_:)))
        add(menu, Strings.unpack, #selector(BrowserActions.unpackSelection(_:)))
        add(menu, Strings.moveToTrash, #selector(BrowserActions.moveToTrash(_:)), "\u{8}")
        add(menu, Strings.eject, #selector(BrowserActions.ejectVolume(_:)), "e")
        menu.addItem(.separator())
        add(menu, Strings.closeWindow, #selector(NSWindow.performClose(_:)), "w")
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu()
        // `copy:`, `cut:` and `paste:` go down the responder chain: a text keeps them, also where it refuses them.
        // Not `undo:`: the window takes that before the controller sees it.
        add(menu, Strings.undo, #selector(BrowserActions.undoOperation(_:)), "z")
        menu.addItem(.separator())
        add(menu, Strings.cut, #selector(NSText.cut(_:)), "x")
        add(menu, Strings.copy, #selector(NSText.copy(_:)), "c")
        add(menu, Strings.paste, #selector(NSText.paste(_:)), "v")
        add(menu, Strings.moveHere, #selector(BrowserActions.moveItemsHere(_:)), "v", [.command, .option])
        add(menu, Strings.selectAll, #selector(NSText.selectAll(_:)), "a")
        return menu
    }

    private static func viewMenu() -> NSMenu {
        let menu = NSMenu()
        add(menu, Strings.showHiddenFiles, #selector(BrowserActions.toggleHiddenFiles(_:)), ".", [.command, .shift])
        add(menu, Strings.reload, #selector(BrowserActions.reloadFolder(_:)), "r")
        return menu
    }

    private static func goMenu() -> NSMenu {
        let menu = NSMenu()
        add(menu, Strings.back, #selector(BrowserActions.goBack(_:)), "[")
        add(menu, Strings.forward, #selector(BrowserActions.goForward(_:)), "]")
        add(menu, Strings.enclosingFolder, #selector(BrowserActions.goToEnclosingFolder(_:)), functionKey(NSUpArrowFunctionKey))
        menu.addItem(.separator())
        add(menu, Strings.enterPath, #selector(BrowserActions.enterPath(_:)), "l")
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu()
        add(menu, Strings.minimize, #selector(NSWindow.performMiniaturize(_:)), "m")
        add(menu, Strings.zoom, #selector(NSWindow.performZoom(_:)))
        return menu
    }
}
