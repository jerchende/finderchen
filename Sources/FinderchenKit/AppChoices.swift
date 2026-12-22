import Foundation
import UniformTypeIdentifiers

/// An application as the lists of "Öffnen mit" need it.
public struct AppInfo: Equatable, Sendable {
    public var url: URL
    public var bundleID: String?
    public var name: String
    public var version: String?

    public init(url: URL, bundleID: String?, name: String, version: String?) {
        self.url = url
        self.bundleID = bundleID
        self.name = name
        self.version = version
    }
}

/// Which applications open which type, and which one does so by default. A protocol so that no test reads or changes
/// the user's defaults. Whatever asks the system or reads a bundle (`apps`, `defaultApp`, `info`) is only called off
/// the main thread.
public protocol AppRegistry: Sendable {
    /// Every application that can open `type`, in the system's order.
    func apps(for type: UTType) -> [AppInfo]
    func defaultApp(for type: UTType) -> AppInfo?
    func info(of app: URL) -> AppInfo
    /// Makes `app` the default for `type`. The system may ask the user first; returns after the answer.
    func setDefault(_ app: URL, for type: UTType) async throws
}

/// The applications offered for a selection.
public struct AppChoices: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var app: AppInfo
        /// The name; when another entry has the same name, with the version, the folder or the path behind it.
        public var title: String

        public init(app: AppInfo, title: String) {
            self.app = app
            self.title = title
        }
    }

    /// The default application, only when all types of the selection have the same one.
    public var standard: Entry?
    /// The other applications that open all types, by title.
    public var others: [Entry]

    public init(standard: Entry?, others: [Entry]) {
        self.standard = standard
        self.others = others
    }

    /// The types of a selection, each once, in the order of the list; `nil` when there is nothing to open with
    /// another application: an empty selection, a folder or a package with the extension "app" in it. The type follows
    /// from the extension in the row, without a look at the file; without an extension it is `public.data`, also for
    /// a link without one that leads to an application.
    public static func types(of items: [FileItem]) -> [UTType]? {
        guard !items.isEmpty else { return nil }
        var types: [UTType] = []
        for item in items {
            guard let type = type(of: item) else { return nil }
            if !types.contains(type) { types.append(type) }
        }
        return types
    }

    /// The type of one item, as in `types(of:)`; `nil` for a folder and an application.
    public static func type(of item: FileItem) -> UTType? {
        let ext = fileExtension(of: item.name)
        if item.kind == .folder || item.kind == .package && ext == "app" { return nil }
        return type(forExtension: ext, isPackage: item.kind == .package)
    }

    static func type(forExtension ext: String, isPackage: Bool) -> UTType {
        ext.isEmpty ? .data : UTType(filenameExtension: ext, conformingTo: isPackage ? .package : .data) ?? .data
    }

    /// Whether the default application of the selection may be changed. Never for `public.data`: that would change
    /// it for every file of unknown type.
    public static func canSetDefault(for items: [FileItem]) -> Bool {
        guard let types = types(of: items) else { return false }
        return !types.contains(.data)
    }

    /// Asks the registry: only called off the main thread.
    public static func load(_ types: [UTType], from registry: any AppRegistry) -> AppChoices {
        var common: [AppInfo] = []
        var defaults: [AppInfo?] = []
        for (index, type) in types.enumerated() {
            let apps = registry.apps(for: type)
            if index == 0 {
                for app in apps where !common.contains(where: { $0.url.path == app.url.path }) { common.append(app) }
            } else {
                let paths = Set(apps.map(\.url.path))
                common.removeAll { !paths.contains($0.url.path) }
            }
            defaults.append(registry.defaultApp(for: type))
        }
        var standard: AppInfo?
        if let first = defaults.first ?? nil, defaults.allSatisfy({ $0?.url.path == first.url.path }) {
            standard = first
            common.removeAll { $0.url.path == first.url.path }
        }
        let shown = (standard.map { [$0] } ?? []) + common
        var entries = titled(shown)
        let first = standard == nil ? nil : entries.removeFirst()
        return AppChoices(
            standard: first,
            others: entries.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending })
    }

    /// The entries in the order of `apps`, no two with the same title: a shared name gets the version or else the
    /// folder's name behind it; where that is still the same, the folder's path, and within one folder the app's.
    private static func titled(_ apps: [AppInfo]) -> [Entry] {
        let short = apps.map { app in
            let namesakes = apps.filter { $0.name == app.name }
            guard namesakes.count > 1 else { return app.name }
            if let version = app.version, namesakes.filter({ $0.version == version }).count == 1 {
                return "\(app.name) (\(version))"
            }
            return "\(app.name) (\(app.url.deletingLastPathComponent().lastPathComponent))"
        }
        return apps.indices.map { index in
            let app = apps[index]
            let alike = apps.indices.filter { short[$0] == short[index] }
            guard alike.count > 1 else { return Entry(app: app, title: short[index]) }
            let folder = app.url.deletingLastPathComponent().path
            let sharesFolder = alike.filter { apps[$0].url.deletingLastPathComponent().path == folder }.count > 1
            let path = ((sharesFolder ? app.url.path : folder) as NSString).abbreviatingWithTildeInPath
            return Entry(app: app, title: "\(app.name) (\(path))")
        }
    }
}
