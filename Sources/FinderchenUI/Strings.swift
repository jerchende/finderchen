import Foundation

/// All user-visible texts (German).
enum Strings {
    static let appName = "finderchen"
    static let windowTitle = "finderchen"

    // App menu
    static let about = "Über finderchen"
    static let hide = "finderchen ausblenden"
    static let hideOthers = "Andere ausblenden"
    static let showAll = "Alle einblenden"
    static let quit = "finderchen beenden"

    // File menu
    static let fileMenu = "Ablage"
    static let newWindow = "Neues Fenster"
    static let open = "Öffnen"
    static let copyPath = "Pfad kopieren"
    static let eject = "Auswerfen"
    static let closeWindow = "Fenster schließen"

    // Edit menu
    static let editMenu = "Bearbeiten"
    static let cut = "Ausschneiden"
    static let copy = "Kopieren"
    static let paste = "Einsetzen"
    static let selectAll = "Alles auswählen"

    // View / Go menus
    static let viewMenu = "Darstellung"
    static let showHiddenFiles = "Versteckte Dateien zeigen"
    static let reload = "Neu laden"
    static let goMenu = "Gehe zu"
    static let back = "Zurück"
    static let forward = "Vor"
    static let enclosingFolder = "Übergeordneter Ordner"
    static let enterPath = "Pfad eingeben"

    // Window menu
    static let windowMenu = "Fenster"
    static let minimize = "Im Dock ablegen"
    static let zoom = "Zoomen"

    // Path bar and windows
    static let pathBar = "Pfadleiste"
    static let pathField = "Pfad"
    static let pathNotFound = "Ordner nicht gefunden"
    static let collapsedSegments = "…"
    static let collapsedSegmentsHelp = "Weitere Ordner im Pfad"
    static let editPathHelp = "Klick auf die freie Fläche oder ⌘L: Pfad eintippen"
    static let backHelp = "Zurück (⌘[)"
    static let forwardHelp = "Vor (⌘])"
    static let ok = "OK"
    static func openFailed(_ name: String) -> String { "„\(name)“ konnte nicht geöffnet werden." }

    // File list: columns
    static let columnName = "Name"
    static let columnModified = "Geändert"
    static let columnSize = "Größe"
    static let columnKind = "Art"

    // File list: dates and sizes
    static let today = "Heute"
    static let yesterday = "Gestern"
    static let noValue = "–"
    static let byteUnit = "Byte"
    static let sizeUnits = ["KB", "MB", "GB", "TB"]

    // File list: texts in the middle of the list
    static let loading = "Wird geladen …"
    static let noAccess = "Kein Zugriff auf diesen Ordner"
    static let notFound = "Dieser Ordner existiert nicht mehr."
    static let notAFolder = "Das ist kein Ordner."
    static let cannotRead = "Dieser Ordner konnte nicht gelesen werden."
    static let emptyFolder = "Dieser Ordner ist leer."
    static let noMatch = "Kein Treffer. Esc zeigt wieder alles."

    // File list: status bar
    static let clearFilter = "Filter löschen"
    static let clearGlyph = "✕"
    static func filterChip(_ filter: String) -> String { "Filter: \(filter)" }
    static func itemCount(_ count: Int) -> String { count == 1 ? "1 Objekt" : "\(count) Objekte" }
    static func filterCount(shown: Int, total: Int) -> String { "\(shown) von \(total)" }
    static func selectedCount(selected: Int, total: Int) -> String { "\(selected) von \(total) ausgewählt" }
    static func freeSpace(_ size: String) -> String { "\(size) frei" }

    // File list: VoiceOver
    static let accessibilityList = "Dateiliste"
    static func accessibilityRow(name: String, modified: String, size: String, kind: String) -> String {
        "\(name), \(kind), \(size), geändert \(modified)"
    }
}
