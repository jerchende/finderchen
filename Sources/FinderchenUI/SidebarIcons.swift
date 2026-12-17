import AppKit
import FinderchenKit

/// The names of the symbols in the sidebar.
enum SidebarIcons {
    private static let places: [(String, String)] = {
        let manager = FileManager.default
        func path(_ directory: FileManager.SearchPathDirectory, _ domain: FileManager.SearchPathDomainMask = .userDomainMask) -> String? {
            manager.urls(for: directory, in: domain).first?.standardizedFileURL.path
        }
        let list: [(String?, String)] = [
            (path(.downloadsDirectory), "arrow.down.circle"),
            (path(.documentDirectory), "doc"),
            (path(.desktopDirectory), "menubar.dock.rectangle"),
            (path(.applicationDirectory, .localDomainMask), "square.grid.2x2"),
            (manager.homeDirectoryForCurrentUser.standardizedFileURL.path, "house"),
        ]
        return list.compactMap { path, symbol in path.map { ($0, symbol) } }
    }()

    static func symbol(forFavorite url: URL) -> String {
        let path = url.standardizedFileURL.path
        return places.first { $0.0 == path }?.1 ?? "folder"
    }

    static func symbol(for volume: Volume) -> String {
        if volume.isNetwork { return "network" }
        return volume.isEjectable ? "externaldrive" : "internaldrive"
    }
}
