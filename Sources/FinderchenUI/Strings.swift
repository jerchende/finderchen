import FinderchenKit
import Foundation

/// All user-visible texts (German).
enum Strings {
    static let appName = "finderchen"

    // App menu
    static let about = "Über finderchen"
    static func built(at time: String) -> String { "Gebaut am \(time) Uhr" }
    static let hide = "finderchen ausblenden"
    static let hideOthers = "Andere ausblenden"
    static let showAll = "Alle einblenden"
    static let quit = "finderchen beenden"
    static let diskAccessMenu = "Festplattenvollzugriff …"

    // File menu
    static let fileMenu = "Ablage"
    static let newWindow = "Neues Fenster"
    static let open = "Öffnen"
    static let copyPath = "Pfad kopieren"
    static let preview = "Vorschau"
    static let eject = "Auswerfen"
    /// The menu item while a volume can be ejected: the name in German quotation marks.
    static func ejectNamed(_ name: String) -> String { "\u{201E}\(name)\u{201C} auswerfen" }
    static let closeWindow = "Fenster schließen"
    static let rename = "Umbenennen"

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

    // Context menu and opening
    static let showPackageContents = "Paketinhalt zeigen"
    static let cancel = "Abbrechen"
    static func confirmOpen(_ count: Int) -> String { "Wirklich \(count) Objekte öffnen?" }

    // Full Disk Access
    static let accessHintTitle = "finderchen braucht Festplattenvollzugriff"
    static let accessHintText =
        "Sonst fragt macOS für viele Ordner einzeln nach, und manche bleiben leer. Schalte finderchen in den Systemeinstellungen unter „Datenschutz & Sicherheit“ ein und starte es danach neu."
    static let openSystemSettings = "Systemeinstellungen öffnen"
    static let later = "Später"
    static let accessGranted = "finderchen hat Festplattenvollzugriff."

    // Sidebar
    static let favorites = "Favoriten"
    static let devices = "Geräte"
    static let favoriteMissing = "Ordner nicht gefunden"
    static let openInNewWindow = "In neuem Fenster öffnen"
    static let removeFromFavorites = "Aus Favoriten entfernen"
    static let sidebarList = "Seitenleiste"
    static func ejectVolume(_ name: String) -> String { "\(name) auswerfen" }

    // Sidebar: eject messages
    /// "A", "A und B", "A, B und C".
    static func joined(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " und " + last
    }

    static func ejected(_ names: [String], isNetwork: Bool, isDiskImage: Bool = false) -> String {
        if isNetwork { return "\(joined(names)) getrennt." }
        if isDiskImage { return "\(joined(names)) ausgeworfen." }
        return "\(joined(names)) ausgeworfen. Du kannst das Gerät jetzt abziehen."
    }

    static func leavingVolume(_ name: String) -> String { "\(name) wird gerade ausgeworfen." }
    static func ejectingVolume(_ name: String) -> String { "\(name) wird ausgeworfen" }
    static let onlyFolders = "Nur Ordner können Favoriten sein."
    static let driveNotResponding = "Das Laufwerk antwortet nicht."

    /// Title and detail of the sheet shown when a volume could not be ejected.
    static func ejectFailure(_ error: EjectError) -> (title: String, detail: String?) {
        let name = error.volumeName
        switch error.reason {
        case .volumeChanged:
            return ("\(name) hat sich geändert und wurde nicht ausgeworfen. Bitte noch einmal versuchen.", nil)
        case .notEjectable:
            return ("\(name) lässt sich nicht auswerfen.", nil)
        case .systemRefused:
            if !error.blockers.isEmpty {
                let verb = error.blockers.count == 1 ? "benutzt" : "benutzen"
                return ("\(name) lässt sich nicht auswerfen: \(joined(error.blockers)) \(verb) es noch.", nil)
            }
            let message = error.systemMessage.flatMap { $0.isEmpty ? nil : $0 }
            return ("\(name) lässt sich nicht auswerfen.", message)
        }
    }

    static func ejectBlockedByWindow(_ name: String) -> String {
        "\(name) lässt sich nicht auswerfen: \(appName) benutzt es noch."
    }
}

// MARK: - Renaming

extension Strings {
    /// VoiceOver label of the field over a row.
    static func renameField(_ name: String) -> String { "Neuer Name für „\(FileNames.shown(name))“" }

    private static func quoted(_ name: String) -> String { "\u{201E}\(FileNames.shown(name))\u{201C}" }

    /// After a rename the file is no longer in the list: hidden by the filter, or a dot name while hidden files
    /// are not shown.
    static func hiddenByFilter(_ name: String) -> String { "\(quoted(name)) ist vom Filter verdeckt." }
    static func hiddenAsDotName(_ name: String) -> String { "\(quoted(name)) ist jetzt versteckt. ⇧⌘. zeigt es." }

    /// What the user typed as a name cannot be one.
    static func message(for problem: NameProblem, typed: String) -> String {
        switch problem {
        case .empty: "Der Name darf nicht leer sein."
        case .colon: "Der Name darf keinen Doppelpunkt enthalten."
        case .reserved: "\(quoted(typed)) ist als Name nicht erlaubt."
        }
    }

    /// A file operation that did not happen: names the file and says why, without technical words. For a rename
    /// that fails because the name is taken, the file is the one in the way.
    static func message(for failure: FileFailure) -> String {
        let file = quoted(failure.url.lastPathComponent)
        switch failure.reason {
        case .taken: return "\(file) gibt es hier schon."
        case .gone: return "\(file) gibt es nicht mehr."
        case .noPermission: return "Dir fehlen die Rechte, um \(file) zu ändern."
        case .locked: return "\(file) ist gesperrt und lässt sich nicht ändern."
        case .readOnlyVolume: return "\(file) liegt auf einem Laufwerk, das nur gelesen werden kann."
        case .volumeFull: return "Auf dem Laufwerk ist nicht genug Platz für \(file)."
        case .tooLargeForVolume: return "\(file) ist zu groß für dieses Laufwerk."
        case .nameTooLong: return "Der Name \(file) ist zu lang."
        case .invalidName: return "Der Name \(file) ist hier nicht erlaubt."
        case .intoItself: return "\(file) lässt sich nicht in sich selbst ablegen."
        case .containsSource: return "\(file) enthält das, was dorthin soll, und lässt sich so nicht ersetzen."
        case .changed: return "\(file) hat sich inzwischen verändert. Es wurde nichts angefasst."
        case .noTrash: return "Auf diesem Laufwerk gibt es keinen Papierkorb für \(file)."
        case .unsupportedKind: return "\(file) ist von einer Art, die finderchen nicht bearbeiten kann."
        case let .other(code):
            return otherMessage(code: Int32(code), file: file)
        }
    }
}

extension Strings {
    /// Our own words for the system errors that really happen with files; the text of the system depends on its
    /// language and is never used.
    fileprivate static func otherMessage(code: Int32, file: String) -> String {
        switch code {
        case 0: return "Mit \(file) ist etwas schiefgegangen."
        case EIO: return "Beim Lesen oder Schreiben von \(file) ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein."
        case EBUSY: return "\(file) wird gerade benutzt und lässt sich jetzt nicht ändern."
        case ETIMEDOUT: return "Das Laufwerk von \(file) antwortet nicht rechtzeitig."
        case ENOTSUP, EOPNOTSUPP: return "Das Laufwerk von \(file) kann das nicht."
        case ENOTCONN, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, ESTALE:
            return "Die Verbindung zum Laufwerk von \(file) ist weg."
        case ENXIO, ENODEV: return "Das Laufwerk von \(file) ist nicht mehr da."
        case EMFILE, ENFILE: return "Es sind zu viele Dateien offen, um \(file) jetzt zu ändern."
        case ELOOP: return "\(file) führt im Kreis auf sich selbst zurück."
        case EINTR, EAGAIN: return "\(file) war kurz nicht zu erreichen. Versuch es noch einmal."
        case ENOTDIR, EISDIR: return "Bei \(file) passen Ordner und Datei nicht zusammen."
        default: return "Mit \(file) ist etwas schiefgegangen (Fehler \(code))."
        }
    }
}
