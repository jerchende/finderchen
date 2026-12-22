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
    static let settingsMenu = "Einstellungen …"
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
    static let find = "Suchen"

    // Edit menu
    static let editMenu = "Bearbeiten"
    static let cut = "Ausschneiden"
    static let copy = "Kopieren"
    static let paste = "Einfügen"
    static let moveHere = "Hierher verschieben"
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
    /// One error for several files: it does not say that none of them opened.
    static func openFailed(count: Int) -> String { "Beim Öffnen von \(count) Objekten ist ein Fehler aufgetreten." }

    // Open with
    static let openWith = "Öffnen mit"
    static let alwaysOpenWith = "Immer öffnen mit"
    static let loadingApps = "Lädt…"
    static func standardApp(_ name: String) -> String { "\(name) (Standard)" }
    static let otherApp = "Anderes Programm…"

    // Settings that cannot be saved: what is affected, no file name and no path. The cause is only said where we have
    // words of our own for it (as in `message(for:)`); a text of the system never is.
    private static func cause(_ code: Int32?) -> String {
        guard let code else { return "" }
        // The one table of errors: the same reasons as in `message(for:)`.
        switch FileFailure(url: URL(fileURLWithPath: "/"), errno: code).reason {
        case .noPermission: return " Dir fehlen die Rechte dafür."
        case .readOnlyVolume: return " Das Laufwerk kann nur gelesen werden."
        case .volumeFull: return " Auf dem Laufwerk ist nicht genug Platz."
        default: return ""
        }
    }

    static func favoritesNotSaved(cause code: Int32? = nil) -> String {
        "Favoriten können nicht gespeichert werden." + cause(code) + " Deine Änderungen gelten nur bis zum Beenden."
    }

    static func sortsNotSaved(cause code: Int32? = nil) -> String {
        "Die Sortierung der Ordner kann nicht gespeichert werden." + cause(code) + " Deine Änderungen gelten nur bis zum Beenden."
    }

    static func viewNotSaved(cause code: Int32? = nil) -> String {
        "Die Einstellungen können nicht gespeichert werden." + cause(code)
            + " Deine Änderungen gelten nur bis zum Beenden."
    }

    static func windowsNotSaved(cause code: Int32? = nil) -> String {
        "Die offenen Fenster können nicht gespeichert werden." + cause(code) + " Beim nächsten Start sind sie nicht wieder da."
    }

    // File list: columns
    static let columnName = "Name"
    static let columnModified = "Geändert"
    static let columnSize = "Größe"
    static let columnKind = "Art"
    static let columnLocation = "Ort"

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
    /// A hit also says where it is (`location`); a row of a folder does not.
    static func accessibilityRow(name: String, modified: String, size: String, kind: String, location: String? = nil) -> String {
        "\(name), \(kind), \(size), geändert \(modified)" + (location.map { ", in \($0)" } ?? "")
    }

    // Context menu and opening
    static let showPackageContents = "Paketinhalt zeigen"
    static let showInFolder = "Im Ordner zeigen"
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

    /// A job or a reception of finderchen uses the volume: it is not ejected.
    static func volumeInUse(_ name: String, by use: SidebarSource.VolumeUse) -> String {
        let purpose: String
        switch use {
        case .copying: purpose = "zum Kopieren"
        case .moving: purpose = "zum Verschieben"
        case .trashing: purpose = "für den Papierkorb"
        case .renaming: purpose = "zum Umbenennen"
        case .creatingFolder: purpose = "für einen neuen Ordner"
        case .receiving: purpose = "zum Empfangen"
        case .undoing: purpose = "zum Zurücknehmen"
        case .packing: purpose = "zum Packen"
        case .unpacking: purpose = "zum Entpacken"
        }
        return "\(entry(name)) wird noch \(purpose) benutzt."
    }
}

// MARK: - Renaming

extension Strings {
    /// VoiceOver label of the field over a row.
    static func renameField(_ name: String) -> String { "Neuer Name für „\(FileNames.shown(name))“" }

    private static func quoted(_ name: String) -> String { "\u{201E}\(FileNames.shown(name))\u{201C}" }

    /// Where an item lies, by its folder's name; the Trash by its own name, not ".Trash" or ".Trashes".
    private static func lyingPlace(of item: URL) -> String {
        let folders = item.deletingLastPathComponent().pathComponents
        if folders.contains(".Trash") || folders.contains(".Trashes") { return "im Papierkorb" }
        return "in \(quoted(item.deletingLastPathComponent().lastPathComponent))"
    }

    /// After a rename the file is no longer in the list: hidden by the filter, or a dot name while hidden files
    /// are not shown.
    static func hiddenByFilter(_ name: String) -> String { "\(quoted(name)) ist vom Filter verdeckt." }
    static func hiddenAsDotName(_ name: String) -> String { "\(quoted(name)) ist jetzt versteckt. ⇧⌘. zeigt es." }

    // Shown for another app
    /// Files another app asked to show: `missing` were not found where it said, `hidden` are there while hidden files
    /// are off. `nil` when all are shown.
    static func notRevealed(missing: [String], hidden: [String]) -> String? {
        var parts: [String] = []
        if missing.count == 1 {
            parts.append("\(quoted(missing[0])) wurde nicht gefunden.")
        } else if !missing.isEmpty {
            parts.append("\(objects(missing.count)) wurden nicht gefunden.")
        }
        if hidden.count == 1 {
            parts.append("\(quoted(hidden[0])) ist versteckt. ⇧⌘. zeigt es.")
        } else if !hidden.isEmpty {
            parts.append("\(objects(hidden.count)) sind versteckt. ⇧⌘. zeigt sie.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The look at the disk for them did not end within the time limit.
    static func revealTimedOut(_ urls: [URL]) -> String {
        urls.count == 1
            ? "\(quoted(urls[0].lastPathComponent)) kann nicht gezeigt werden: Das Laufwerk antwortet nicht rechtzeitig."
            : "\(objects(urls.count)) können nicht gezeigt werden: Ein Laufwerk antwortet nicht rechtzeitig."
    }

    // Search
    static let searchField = "Suchen"
    static let searchHelp = "Suchen (⌘F)"

    /// The window title while searching: the text and the folder it is searched in.
    static func searchTitle(text: String, folder: String) -> String { "Suche \(quoted(text)) in \(folder)" }

    /// The text in the middle of the list when the search ended without a hit.
    static let noHits = "Nichts gefunden. Esc beendet die Suche."

    /// The place of a hit below the start folder: its folders from the top, joined with " › ".
    static func hitLocation(_ folders: [String], startFolder: String) -> String {
        folders.isEmpty ? startFolder : folders.map(FileNames.shown).joined(separator: " › ")
    }

    private static func hitCount(_ count: Int) -> String { count == 1 ? "1 Treffer" : "\(grouped(count)) Treffer" }
    private static func foldersRead(_ count: Int) -> String { count == 1 ? "1 Ordner gelesen" : "\(grouped(count)) Ordner gelesen" }
    private static func unreadableFolders(_ count: Int) -> String {
        count == 1 ? "1 Ordner nicht lesbar" : "\(count) Ordner nicht lesbar"
    }

    /// 100000 as "100.000".
    static func grouped(_ number: Int) -> String {
        var digits = String(abs(number))
        var parts: [String] = []
        while digits.count > 3 {
            parts.insert(String(digits.suffix(3)), at: 0)
            digits = String(digits.dropLast(3))
        }
        parts.insert(digits, at: 0)
        return (number < 0 ? "-" : "") + parts.joined(separator: ".")
    }

    /// The status bar while searching, in place of the counts. Each text is true in the case that shows it: nothing
    /// says "keiner gefunden" before the first answer of the scan or while it still runs.
    static func searchStatus(_ state: SearchState, selected: Int) -> String {
        var text: String
        // A scan that has ended while its rows wait for their re-sort: the rows shown are still the text before's.
        var phase = state.phase
        if !state.showsHitsOfText, phase == .finished || phase == .capped { phase = .searching }
        switch phase {
        case .starting, .searching:
            var details: [String] = []
            // The rows of the text before are not hits of this one.
            if state.hits > 0, state.showsHitsOfText { details.append(hitCount(state.hits)) }
            if state.foldersRead > 0 { details.append(foldersRead(state.foldersRead)) }
            text = "Es wird gesucht …" + (details.isEmpty ? "" : " " + details.joined(separator: ", "))
        case .finished:
            if state.hits == 0 {
                text = "Keiner gefunden"
            } else if selected >= 1 {
                text = selectedCount(selected: selected, total: state.hits)
            } else {
                text = hitCount(state.hits)
            }
        case .capped:
            text = "Bei \(grouped(state.limit)) Treffern angehalten. Ein genauerer Suchtext zeigt weniger."
        case let .failed(error):
            return switch error {
            case .notFound: "Der Ordner, in dem gesucht wird, existiert nicht mehr."
            case .noPermission: "Kein Zugriff auf den Ordner, in dem gesucht wird."
            case .notAFolder: "Der Ordner, in dem gesucht wird, ist kein Ordner."
            case .other: "Der Ordner, in dem gesucht wird, konnte nicht gelesen werden."
            }
        }
        if state.unreadable > 0 { text += " (" + unreadableFolders(state.unreadable) + ")" }
        return text
    }

    /// After the user renamed a hit so that it no longer fits the search: it left the list.
    static func hitLeftSearch(_ name: String) -> String { "\(quoted(name)) passt nicht mehr zur Suche." }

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
        let text = reasonMessage(for: failure)
        guard let held = failure.heldAs else { return text }
        let name = quoted(held.lastPathComponent)
        if failure.reason == .changed {
            // Never "nothing was touched": the old item already waits under its numbered name.
            return failure.newIsPlaced
                ? "\(name) hat sich verändert, seit du dem Löschen zugestimmt hast. Es wurde darum nicht gelöscht und liegt neben dem neuen."
                : "Beim Ersetzen hat sich etwas verändert. Was am Ziel lag, liegt jetzt als \(name) daneben; das Neue ist noch nicht abgelegt."
        }
        // Before the new item stands, the reason names the item the user knows; where the old one lies follows.
        guard failure.newIsPlaced else {
            return "\(text) Was am Ziel lag, liegt jetzt als \(name) daneben; das Neue ist noch nicht abgelegt."
        }
        return "\(text) Das alte Objekt bleibt darum als \(name) neben dem neuen liegen."
    }

    /// `file` is the name as the caller wants it shown (cut and on one line); `reading`: the item is only read, so
    /// "ändern" would be untrue.
    private static func reasonMessage(for failure: FileFailure, file shown: String? = nil, reading: Bool = false) -> String {
        let file = shown ?? quoted(failure.url.lastPathComponent)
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
        case .targetChanged:
            return "\(file) ist nicht mehr der Ordner, der beim Start das Ziel war. Ab da wurde nichts mehr verändert."
        case let .originChanged(item):
            // True in every case of R47: the identity differs or cannot be read, so "erkennt nicht wieder", and the
            // usual causes as "meist".
            return "\(quoted(item.lastPathComponent)) bleibt \(lyingPlace(of: item)) liegen: In \(file) erkennt finderchen den Ordner nicht wieder, aus dem es kam. Meist wurde er ersetzt oder als Kopie von einem anderen Laufwerk zurückgeholt."
        case .unsupportedKind: return "\(file) ist von einer Art, die finderchen nicht bearbeiten kann."
        case let .ejecting(volume): return "\(quoted(volume)) wird gerade ausgeworfen."
        case let .other(code):
            return otherMessage(code: Int32(code), file: file, reading: reading)
        }
    }
}

extension Strings {
    /// Our own words for the system errors that really happen with files; the text of the system depends on its
    /// language and is never used.
    fileprivate static func otherMessage(code: Int32, file: String, reading: Bool = false) -> String {
        switch code {
        case 0: return "Mit \(file) ist etwas schiefgegangen."
        case EIO: return "Beim Lesen oder Schreiben von \(file) ist ein Fehler aufgetreten. Das Laufwerk könnte beschädigt sein."
        case EBUSY: return "\(file) wird gerade benutzt und lässt sich jetzt nicht \(reading ? "lesen" : "ändern")."
        case ETIMEDOUT: return "Das Laufwerk von \(file) antwortet nicht rechtzeitig."
        case ENOTSUP, EOPNOTSUPP: return "Das Laufwerk von \(file) kann das nicht."
        case ENOTCONN, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, ESTALE:
            return "Die Verbindung zum Laufwerk von \(file) ist weg."
        case ENXIO, ENODEV: return "Das Laufwerk von \(file) ist nicht mehr da."
        case EMFILE, ENFILE: return "Es sind zu viele Dateien offen, um \(file) jetzt zu \(reading ? "lesen" : "ändern")."
        case ELOOP: return "\(file) führt im Kreis auf sich selbst zurück."
        case EINTR, EAGAIN: return "\(file) war kurz nicht zu erreichen. Versuch es noch einmal."
        case ENOTDIR, EISDIR: return "Bei \(file) passen Ordner und Datei nicht zusammen."
        default: return "Mit \(file) ist etwas schiefgegangen (Fehler \(code))."
        }
    }
}

// MARK: - New folder, Trash, undo

extension Strings {
    static let newFolder = "Neuer Ordner"
    /// The name of a new folder; the next free one is "Neuer Ordner 2".
    static let newFolderName = "Neuer Ordner"
    static let moveToTrash = "In den Papierkorb"
    static let undo = "Rückgängig"

    /// "1 Objekt", "3 Objekte".
    private static func objects(_ count: Int) -> String { count == 1 ? "1 Objekt" : "\(count) Objekte" }
    /// "1 Objekt", "3 Objekten" (after "von").
    private static func objectsDative(_ count: Int) -> String { count == 1 ? "1 Objekt" : "\(count) Objekten" }

    /// "1 Archiv", "3 Archiven" (after "von").
    private static func archivesDative(_ count: Int) -> String { count == 1 ? "1 Archiv" : "\(count) Archiven" }

    /// The undo item of the Edit menu for the entry ⌘Z takes back next; "Rückgängig" without one.
    static func undoTitle(for action: UndoEntry.Action?) -> String {
        switch action {
        case nil: undo
        case .rename: "Umbenennen rückgängig"
        case let .move(count): "Verschieben von \(objectsDative(count)) rückgängig"
        case let .copy(count): "Kopieren von \(objectsDative(count)) rückgängig"
        case let .trash(count): "Papierkorb: \(objects(count)) zurückholen"
        case .newFolder: "Neuer Ordner rückgängig"
        case let .pack(count): "Packen von \(objectsDative(count)) rückgängig"
        case let .unpack(count): "Entpacken von \(archivesDative(count)) rückgängig"
        }
    }

    /// "„a“", "„a“ und „b“", "„a“, „b“, „c“ und 2 weitere": at most three names.
    static func someNames(_ urls: [URL]) -> String {
        let names = urls.prefix(3).map { quoted($0.lastPathComponent) }
        let rest = urls.count - names.count
        if rest > 0 { return names.joined(separator: ", ") + " und \(rest) " + (rest == 1 ? "weiteres" : "weitere") }
        return joined(names)
    }

    // MARK: After a job

    /// `undoable` false when not everything has a step for ⌘Z.
    static func trashed(_ urls: [URL], undoable: Bool = true) -> String {
        if urls.count == 1 {
            let done = "\(quoted(urls[0].lastPathComponent)) in den Papierkorb gelegt."
            return undoable ? done + " ⌘Z holt es zurück." : done
        }
        let done = "\(objects(urls.count)) in den Papierkorb gelegt."
        return undoable ? done + " ⌘Z holt sie zurück." : done
    }

    // MARK: Trash through the Finder

    /// What the Finder put into the Trash with the user's release. `alone`: nothing else of the job went there.
    static func trashedByFinder(_ urls: [URL], alone: Bool) -> String {
        let one = urls.count == 1
        guard alone else {
            return one
                ? "Dazu \(quoted(urls[0].lastPathComponent)) mit deiner Freigabe; das holt ⌘Z nicht zurück."
                : "Dazu \(objects(urls.count)) mit deiner Freigabe; die holt ⌘Z nicht zurück."
        }
        return one
            ? "\(quoted(urls[0].lastPathComponent)) in den Papierkorb gelegt. ⌘Z holt es nicht zurück, dafür fehlen dir die Rechte."
            : "\(objects(urls.count)) in den Papierkorb gelegt. ⌘Z holt sie nicht zurück, dafür fehlen dir die Rechte."
    }

    /// "„a“ wurde", "„a“ und „b“ wurden".
    private static func notDeleted(_ urls: [URL]) -> String {
        someNames(urls) + (urls.count == 1 ? " wurde nicht gelöscht" : " wurden nicht gelöscht")
    }

    /// The user cancelled the system's prompt for the release.
    static func releaseCancelled(_ urls: [URL]) -> String {
        "\(notDeleted(urls)), weil die Freigabe abgebrochen wurde."
    }

    /// finderchen may not control the Finder; the pane names as in the system settings of macOS 26 and 27.
    static func finderNotAllowed(_ urls: [URL]) -> String {
        "\(notDeleted(urls)): Dir fehlen die Rechte, und finderchen darf den Finder nicht darum bitten. "
            + "Erlauben kannst du es in den Systemeinstellungen unter „Datenschutz & Sicherheit“ → „Automation“ → „finderchen“ → „Finder“."
    }

    /// The Finder could not either; `reason` is the Finder's own text, when it gave one.
    /// `code`: the Finder's error number, said when it gave no text of its own (0: none).
    static func finderFailed(_ urls: [URL], code: Int = 0, reason: String?) -> String {
        let text = "\(notDeleted(urls)): Dir fehlen die Rechte, und auch der Finder konnte \(urls.count == 1 ? "es" : "sie") nicht in den Papierkorb legen"
            + (reason == nil && code != 0 ? " (Fehler \(code))." : ".")
        guard let reason else { return text }
        return text + " Der Finder sagt: \u{201E}\(reason)\u{201C}"
    }

    /// No answer within the time limit: its prompt may still be open, so what stays is "not yet".
    static func finderTimedOut(_ urls: [URL]) -> String {
        let minutes = Int(SystemFinder.timeLimit / 60)
        return someNames(urls) + (urls.count == 1 ? " wurde" : " wurden")
            + " bisher nicht gelöscht: Der Finder hat nicht innerhalb von \(minutes) Minuten geantwortet. "
            + "Vielleicht fragt er noch nach deiner Freigabe."
    }

    /// The Finder does not run, so it never looked at the items.
    static func finderNotRunning(_ urls: [URL]) -> String {
        "\(notDeleted(urls)): Dir fehlen die Rechte, und der Finder läuft gerade nicht."
    }

    /// Refused for missing rights, and the Finder was not asked: the job was cancelled or the app quits.
    static func notHandedToFinder(_ urls: [URL]) -> String {
        "\(notDeleted(urls)): Dir fehlen die Rechte dafür."
    }

    /// After the request something else lies where the item was: whether the Finder took it is not known.
    static func replacedDuringFinder(_ urls: [URL]) -> String {
        let one = urls.count == 1
        return someNames(urls) + (one ? " wurde" : " wurden")
            + " inzwischen verändert: An \(one ? "seiner" : "ihrer") Stelle liegt jetzt etwas anderes. Ob der Finder "
            + "\(one ? "es" : "sie") in den Papierkorb gelegt hat, ist nicht sicher."
    }

    /// Refused, and no longer the item the user chose when the Finder was to be asked.
    static func changedBeforeFinder(_ urls: [URL]) -> String {
        "\(notDeleted(urls)): \(urls.count == 1 ? "Es hat" : "Sie haben") sich verändert, bevor der Finder gefragt wurde."
    }

    /// Items that were gone already when the Trash came to them.
    static func vanished(_ urls: [URL]) -> String {
        urls.count == 1 ? "\(quoted(urls[0].lastPathComponent)) gibt es nicht mehr." : "\(objects(urls.count)) gibt es nicht mehr."
    }

    /// An undo that took back everything.
    static func undone(_ action: UndoEntry.Action) -> String {
        switch action {
        case .rename: "Umbenennen rückgängig gemacht."
        case let .move(count): "Verschieben von \(objectsDative(count)) rückgängig gemacht."
        case let .copy(count): "Kopieren von \(objectsDative(count)) rückgängig gemacht."
        case let .trash(count): "\(objects(count)) aus dem Papierkorb zurückgeholt."
        case .newFolder: "Neuer Ordner rückgängig gemacht."
        case let .pack(count): "Packen von \(objectsDative(count)) rückgängig gemacht."
        case let .unpack(count): "Entpacken von \(archivesDative(count)) rückgängig gemacht." + archivesStay(count)
        }
    }

    static func deletedForGood(_ count: Int) -> String { "\(objects(count)) endgültig gelöscht." }
    /// "„a“ kopiert.", "3 Objekte kopiert."
    private static func done(_ urls: [URL], _ verb: String) -> String {
        urls.count == 1 ? "\(quoted(urls[0].lastPathComponent)) \(verb)." : "\(objects(urls.count)) \(verb)."
    }

    static func copied(_ urls: [URL]) -> String { done(urls, "kopiert") }
    static func moved(_ urls: [URL]) -> String { done(urls, "verschoben") }
    static func received(_ urls: [URL]) -> String { done(urls, "abgelegt") }

    /// In the status bar while promised files of another app arrive.
    static func receiving(_ count: Int) -> String { count == 1 ? "Empfange 1 Datei …" : "Empfange \(count) Dateien …" }

    // MARK: Jobs in the status bar

    static let of = "von"

    enum JobWhat {
        case copy, move, trash, undo, rename, newFolder, receive, pack, unpack
    }

    /// "Kopiere", as the start of "Kopiere 3 von 12".
    private static func jobVerb(_ what: JobWhat) -> String {
        switch what {
        case .copy: "Kopiere"
        case .move: "Verschiebe"
        case .trash: "In den Papierkorb:"
        case .undo: "Nehme zurück"
        case .rename: "Benenne um"
        case .newFolder: "Lege Ordner an"
        case .receive: "Empfange"
        case .pack: "Packe"
        case .unpack: "Entpacke"
        }
    }

    /// "Kopieren", as the start of "Kopieren: Wartet".
    private static func jobNoun(_ what: JobWhat) -> String {
        switch what {
        case .copy: "Kopieren"
        case .move: "Verschieben"
        case .trash: "In den Papierkorb"
        case .undo: "Zurücknehmen"
        case .rename: "Umbenennen"
        case .newFolder: "Neuer Ordner"
        case .receive: "Empfangen"
        case .pack: "Packen"
        case .unpack: "Entpacken"
        }
    }

    /// "Kopiere 3 von 12 · 1,2 von 4,5 GB", without bytes "Kopiere 3 von 12", without a count "Kopiere …".
    static func jobProgress(_ what: JobWhat, items: Int, of total: Int, bytes: (Int64, Int64)?) -> String {
        let verb = jobVerb(what)
        guard total > 0 else {
            return verb.hasSuffix(":") ? "\(verb.dropLast()) …" : "\(verb) …"
        }
        let count = "\(verb) \(items) \(of) \(total)"
        guard let (done, all) = bytes else { return count }
        return "\(count) · \(Formatters.sizeProgress(done, of: all))"
    }

    static let jobPreparing = "Bereite vor …"
    static let jobWaiting = "Wartet"
    static let jobPaused = "Pausiert"
    static let jobAsking = "Wartet auf deine Antwort"
    static let jobCancelling = "Wird abgebrochen …"

    /// "Kopieren: Wartet".
    static func jobState(_ what: JobWhat, _ state: String) -> String { "\(jobNoun(what)): \(state)" }

    /// "+ 2 weitere": the jobs behind the one shown, running, paused or waiting.
    static func moreJobs(_ count: Int) -> String { "+ \(count) weitere" }

    /// For VoiceOver: "Kopiere 3 von 12, 25 Prozent".
    static func jobAccessibility(_ text: String, percent: Int?) -> String {
        guard let percent else { return text }
        return "\(text), \(percent) Prozent"
    }

    // MARK: Quitting

    enum Running { case copying, moving, packing, unpacking, other }

    static func quitQuestion(_ running: Running) -> String {
        switch running {
        case .copying: "Es wird noch kopiert."
        case .moving: "Es wird noch verschoben."
        case .packing: "Es wird noch gepackt."
        case .unpacking: "Es wird noch entpackt."
        case .other: "Es läuft noch etwas."
        }
    }

    static func keepGoing(_ running: Running) -> String {
        switch running {
        case .copying: "Weiter kopieren"
        case .packing: "Weiter packen"
        case .unpacking: "Weiter entpacken"
        case .moving, .other: "Weitermachen"
        }
    }
    static let cancelAndQuit = "Abbrechen und beenden"

    static let pauseJob = "Pause"
    static let resumeJob = "Fortsetzen"
    static let cancelJob = "Abbrechen"

    /// Promised files that did not arrive: `names` as given, quoted and nothing else (empty ones are counted), and
    /// `unnamed` more whose names are not known.
    static func notDelivered(_ names: [String], unnamed: Int = 0) -> String {
        let named = names.filter { !$0.isEmpty }
        let counted = unnamed + names.count - named.count
        var parts: [String] = []
        if named.count == 1 {
            parts.append("\(given(named[0])) ist nicht angekommen.")
        } else if !named.isEmpty {
            let shown = named.prefix(3).map(given)
            let rest = named.count - shown.count
            let list = rest > 0 ? shown.joined(separator: ", ") + " und \(rest) weitere" : joined(shown)
            parts.append("Nicht angekommen: \(list).")
        }
        if counted > 0 {
            let more = named.isEmpty ? "" : "weitere "
            parts.append(
                counted == 1 ? "1 \(more)Datei wurde nicht geliefert." : "\(counted) \(more)Dateien wurden nicht geliefert.")
        }
        return parts.joined(separator: " ")
    }

    /// Received files the user skipped because their name is taken; where they went is said after it.
    static func skippedReceived(_ names: [String]) -> String {
        if names.count == 1 { return "\(given(FileNames.shown(names[0]))) wurde übersprungen." }
        let shown = names.prefix(3).map { given(FileNames.shown($0)) }
        let rest = names.count - shown.count
        let list = rest > 0 ? shown.joined(separator: ", ") + " und \(rest) weitere" : joined(shown)
        return "Übersprungen: \(list)."
    }

    /// The visible folder in the target that keeps files that have arrived but could not be placed.
    static let receivedFolder = "Empfangene Dateien"

    /// Files that have arrived and lie in `folder` (a "Empfangene Dateien") in the target.
    static func keptReceived(_ names: [String], in folder: String) -> String {
        names.count == 1
            ? "\(given(FileNames.shown(names[0]))) liegt in \(given(folder))."
            : "\(names.count) Dateien liegen in \(given(folder))."
    }

    /// Files another app reported as failed but wrote at least in part: what there is of them is kept in `folder`.
    /// A file called damaged at the end of a reception that the other app reports as whole afterwards.
    static func arrivedAfterAll(_ name: String, in folder: String) -> String {
        "\(given(FileNames.shown(name))) ist doch ganz angekommen und liegt in \(given(folder))."
    }

    static func keptDamaged(_ names: [String], in folder: String) -> String {
        names.count == 1
            ? "\(given(FileNames.shown(names[0]))) kam mit einem Fehler an; was davon da ist, liegt in \(given(folder))."
            : "\(names.count) Dateien kamen mit einem Fehler an; was davon da ist, liegt in \(given(folder))."
    }

    /// Received files the user gave up, now in the Trash.
    static func receivedInTrash(_ names: [String]) -> String {
        names.count == 1
            ? "\(given(FileNames.shown(names[0]))) liegt im Papierkorb."
            : "\(names.count) Dateien liegen im Papierkorb."
    }

    /// Received files the user gave up that could not go to the Trash (none there, or it refused): they stay in
    /// `folder` with the rest.
    static func notTrashedReceived(_ names: [String], in folder: String) -> String {
        names.count == 1
            ? "\(given(FileNames.shown(names[0]))) ließ sich nicht in den Papierkorb legen und liegt in \(given(folder))."
            : "\(names.count) Dateien ließen sich nicht in den Papierkorb legen und liegen in \(given(folder))."
    }

    /// Received files whose folder of ours could not be given a visible name in `target`: they lie in it, hidden.
    static func receivedHidden(_ names: [String], in target: String) -> String {
        let what = names.count == 1
            ? "\(given(FileNames.shown(names[0]))) liegt noch in einem versteckten Ordner in \(quoted(target))."
            : "\(names.count) Dateien liegen noch in einem versteckten Ordner in \(quoted(target))."
        return what + " Wenn finderchen \(quoted(target)) nach dem nächsten Start öffnet, versucht es wieder, ihn als \(given(receivedFolder)) sichtbar zu machen."
    }

    /// Received files whose folder of ours was moved away from outside before they could be placed or kept.
    /// Our receiving folder could not be read at the end, or was never known as ours: it stays as it is, hidden.
    static func receivedUnreadable(_ names: [String], in target: String) -> String {
        let what: String
        switch names.count {
        case 0: what = "Was angekommen ist, liegt"
        case 1: what = "\(given(FileNames.shown(names[0]))) liegt"
        default: what = "\(names.count) Dateien liegen"
        }
        return what + " noch in einem versteckten Ordner in \(quoted(target)), den finderchen nicht lesen konnte; er bleibt, wie er ist."
    }

    /// The same, when some of `waiting` went to the Trash before the folder could no longer be read: those are named
    /// as in the Trash, the rest as left in the folder.
    static func receivedUnreadable(_ waiting: [String], trashed: [String], in target: String) -> [String] {
        guard !trashed.isEmpty else { return [receivedUnreadable(waiting, in: target)] }
        let rest = waiting.filter { !trashed.contains($0) }
        return [receivedInTrash(trashed)] + (rest.isEmpty ? [] : [receivedUnreadable(rest, in: target)])
    }

    static func receivedMoved(_ names: [String]) -> String {
        names.count == 1
            ? "\(given(FileNames.shown(names[0]))) ist angekommen, aber der versteckte Ordner, in dem es lag, wurde von außerhalb verschoben."
            : "\(names.count) Dateien sind angekommen, aber der versteckte Ordner, in dem sie lagen, wurde von außerhalb verschoben."
    }

    /// A name another app gave, quoted as it is.
    private static func given(_ name: String) -> String { "\u{201E}\(name)\u{201C}" }
    static let cancelledSoFar = "Abgebrochen. Bis dahin:"

    /// What a job left in place because the user skipped it (after a question or a conflict).
    static func skipped(_ urls: [URL]) -> String {
        if urls.count == 1 { return "\(quoted(urls[0].lastPathComponent)) wurde übersprungen und ist geblieben, wo es war." }
        return "\(objects(urls.count)) wurden übersprungen und sind geblieben, wo sie waren: \(someNames(urls))."
    }

    /// Originals of a move across volumes that stayed although their copy is complete.
    static func keptOriginals(_ urls: [URL]) -> String {
        if urls.count == 1 {
            return "Das Original von \(quoted(urls[0].lastPathComponent)) ist geblieben, weil sich dort etwas geändert hat oder es sich nicht entfernen ließ."
        }
        return "\(urls.count) Originale sind geblieben, weil sich dort etwas geändert hat oder sie sich nicht entfernen ließen."
    }

    /// Title of the sheet for an undo that took back nothing (`partly` false) or only some of its steps.
    static func undoRefused(_ action: UndoEntry.Action, partly: Bool) -> String {
        let what: String
        switch action {
        case .rename: what = "Das Umbenennen"
        case let .move(count): what = "Das Verschieben von \(objectsDative(count))"
        case let .copy(count): what = "Das Kopieren von \(objectsDative(count))"
        case let .trash(count): what = "Das Zurückholen von \(objectsDative(count)) aus dem Papierkorb"
        case .newFolder: what = "Das Anlegen des neuen Ordners"
        case let .pack(count): what = "Das Packen von \(objectsDative(count))"
        case let .unpack(count): what = "Das Entpacken von \(archivesDative(count))"
        }
        return partly ? "\(what) ließ sich nur zum Teil rückgängig machen." : "\(what) ließ sich nicht rückgängig machen."
    }

    static let undoGivenUp = "Dieser Schritt wird übersprungen; ⌘Z macht mit dem davor weiter."
    static let newFolderFailed = "Der neue Ordner wurde nicht angelegt."
}

// MARK: - Dialogs

extension Strings {
    static let keepBoth = "Beide behalten"
    static let replace = "Ersetzen"
    static let merge = "Zusammenführen"
    static let skip = "Überspringen"
    static let retry = "Nochmal"
    static let deleteForGood = "Endgültig löschen"
    static let forAll = "Für alle weiteren übernehmen"
    static let newer = "neuer"
    static let existing = "Vorhanden"
    static let incoming = "Kommt dazu"

    /// Title of the conflict dialog.
    static func conflict(_ name: String, folders: Bool) -> String {
        folders ? "Den Ordner \(quoted(name)) gibt es hier schon." : "\(quoted(name)) gibt es hier schon."
    }

    /// What the buttons of the conflict dialog do, where that is not plain.
    static func conflictDetail(_ pair: Conflict.Pair, sourceIsFolder: Bool) -> String? {
        switch pair {
        case .files:
            return nil
        case .folders:
            return "Ersetzen legt den ganzen vorhandenen Ordner in den Papierkorb, und der neue nimmt seinen Platz ein. Zusammenführen legt den Inhalt beider zusammen. Überspringen lässt den ganzen neuen Ordner aus."
        case .mixed:
            let replace = sourceIsFolder
                ? "Ersetzen legt die vorhandene Datei in den Papierkorb."
                : "Ersetzen legt den ganzen vorhandenen Ordner in den Papierkorb."
            return sourceIsFolder ? replace + " Überspringen lässt den ganzen neuen Ordner aus." : replace
        }
    }

    static let failureQuestion = "Nochmal versuchen, nur dies überspringen oder den ganzen Vorgang abbrechen?"
    /// When trying again would change nothing.
    static let failureQuestionWithoutRetry = "Nur dies überspringen oder den ganzen Vorgang abbrechen?"

    /// The question before deleting for good on a volume without Trash.
    static func confirmDeletion(_ urls: [URL]) -> String {
        if urls.count == 1 { return "\(quoted(urls[0].lastPathComponent)) endgültig löschen?" }
        return "\(objects(urls.count)) endgültig löschen?"
    }

    static func confirmDeletionDetail(_ urls: [URL]) -> String {
        let names = urls.count == 1 ? "" : "\(someNames(urls)). "
        return names + "Auf diesem Laufwerk gibt es keinen Papierkorb. Das lässt sich nicht rückgängig machen."
    }
}

// MARK: - Packing and unpacking

extension Strings {
    static let archiveName = "Archiv"
    static let packAsZip = "Als ZIP packen"
    static let unpack = "Entpacken"

    /// What a failure of packing or unpacking is about: something to pack, an archive to unpack, what is being made
    /// (the archive when packing, a result under its name when unpacking), or the folder it all goes to.
    enum ArchiveRole {
        case source, archive, made, folder
    }

    // MARK: Names

    /// A name from an archive or from a disk, for a sentence: on one line (control characters, line and paragraph
    /// separators and bidi controls are replaced by "\u{FFFD}", so that nothing breaks the line or turns the text
    /// around) and cut in the middle when it is longer than `limit` characters, so that both ends stay. Counted in
    /// Unicode scalars: one letter with a thousand combining marks is one `Character`.
    static func oneLine(_ text: String, limit: Int = 60) -> String {
        let scalars = text.unicodeScalars.map { isUnsafeInLine($0) ? "\u{FFFD}" : $0 }
        guard scalars.count > limit else { return String(String.UnicodeScalarView(scalars)) }
        let head = limit / 2
        let tail = limit - head - 1
        return String(String.UnicodeScalarView(scalars.prefix(head))) + "…"
            + String(String.UnicodeScalarView(scalars.suffix(tail)))
    }

    private static func isUnsafeInLine(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: return true
        default: break
        }
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }

    /// A name inside an archive (its path as the archive spells it), in German quotation marks.
    private static func entry(_ path: String) -> String { "\u{201E}\(oneLine(path))\u{201C}" }

    /// The name of a file as the user sees it.
    private static func named(_ url: URL) -> String { entry(FileNames.shown(url.lastPathComponent)) }

    /// "„a“", "„a“ und „b“", "„a“, „b“, „c“ und 2 weitere": at most three names, each as `named`.
    private static func listed(_ urls: [URL]) -> String {
        let names = urls.prefix(3).map(named)
        let rest = urls.count - names.count
        if rest > 0 { return names.joined(separator: ", ") + " und \(rest) " + (rest == 1 ? "weiteres" : "weitere") }
        return joined(names)
    }

    private static func archives(_ count: Int) -> String { count == 1 ? "1 Archiv" : "\(count) Archive" }

    // MARK: After a job

    /// The archive is made. `count`: how many of the chosen items lie in it; `single`: the one item, if one was chosen.
    static func packed(archive: URL, count: Int, single: URL?, undoable: Bool) -> String {
        let what = single.map(named) ?? objects(count)
        let done = "\(what) in \(named(archive)) gepackt."
        return undoable ? done + " ⌘Z entfernt das Archiv wieder." : done
    }

    /// What the unpacking made, one item per archive.
    static func unpacked(_ placed: [URL], undoable: Bool) -> String {
        if placed.count == 1 {
            let done = "\(named(placed[0])) entpackt."
            return undoable ? done + " ⌘Z entfernt es wieder." : done
        }
        let done = "\(archives(placed.count)) entpackt."
        return undoable ? done + " ⌘Z entfernt die Ergebnisse wieder." : done
    }

    /// Said in a sheet that is about something else.
    static func alsoUnpacked(_ placed: [URL]) -> String {
        placed.count == 1 ? "Entpackt wurde: \(listed(placed))." : "Entpackt wurden: \(listed(placed))."
    }

    /// After a job in a search: where the result lies, since the list does not select it.
    static func packedLies(in folder: URL) -> String { "Das Archiv liegt in \(named(folder))." }
    static func unpackedLie(count: Int) -> String {
        count == 1 ? "Das Ergebnis liegt neben dem Archiv." : "Die Ergebnisse liegen neben ihren Archiven."
    }

    /// Packing: what the user skipped is not in the archive, or there is no archive at all.
    static func packSkipped(_ urls: [URL], archiveMade: Bool) -> String {
        guard archiveMade else {
            // Only the Finder's notes were chosen: nobody skipped them, they are never packed.
            if urls.allSatisfy({ $0.lastPathComponent == ".DS_Store" }) {
                return "Es wurde kein Archiv angelegt: „.DS_Store“ packt finderchen nicht mit."
            }
            return "Es wurde kein Archiv angelegt. Übersprungen: \(listed(urls))."
        }
        if urls.count == 1 { return "\(named(urls[0])) wurde übersprungen und ist nicht im Archiv." }
        return "\(objects(urls.count)) wurden übersprungen und sind nicht im Archiv: \(listed(urls))."
    }

    /// In the sheet of a failed packing, which already says that no archive was made.
    static func skippedList(_ urls: [URL]) -> String { "Übersprungen: \(listed(urls))." }

    /// Archives that go to the default program but are not the ones that were looked at any more.
    static func notOpenedChanged(_ urls: [URL]) -> String {
        if urls.count == 1 {
            return "\(named(urls[0])) hat sich inzwischen verändert und wird deshalb nicht geöffnet." + notUnpackedWhy(1, past: true)
        }
        return "\(archives(urls.count)) haben sich inzwischen verändert und werden deshalb nicht geöffnet: \(listed(urls))."
            + notUnpackedWhy(urls.count, past: true)
    }

    /// Why an archive for the default program was not unpacked: said where it is not opened either. Of an archive
    /// that changed, the reason is about the file that was looked at, not the one lying there now: past tense.
    private static func notUnpackedWhy(_ count: Int, past: Bool = false) -> String {
        if past {
            return count == 1
                ? " Entpackt wurde es nicht: Es war verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann."
                : " Entpackt wurden sie nicht: Sie waren verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann."
        }
        return count == 1
            ? " Entpackt wurde es nicht: Es ist verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann."
            : " Entpackt wurden sie nicht: Sie sind verschlüsselt oder mit einem Verfahren gepackt, das finderchen nicht kann."
    }

    /// Many archives for the default program, and the window was closed: nobody could be asked.
    static func notOpenedWindowClosed(_ urls: [URL]) -> String {
        if urls.count == 1 { return "\(named(urls[0])) wurde nicht geöffnet, weil das Fenster geschlossen wurde." + notUnpackedWhy(1) }
        return "\(archives(urls.count)) wurden nicht geöffnet, weil das Fenster geschlossen wurde: \(listed(urls))."
            + notUnpackedWhy(urls.count)
    }

    /// Archives the user did not want to open when asked, as for many files.
    static func notOpenedDeclined(_ urls: [URL]) -> String {
        if urls.count == 1 { return "\(named(urls[0])) wurde auf deinen Wunsch nicht geöffnet." + notUnpackedWhy(1) }
        return "\(archives(urls.count)) wurden auf deinen Wunsch nicht geöffnet: \(listed(urls))." + notUnpackedWhy(urls.count)
    }

    /// Unpacking: archives the user skipped after a question.
    static func archivesSkipped(_ urls: [URL]) -> String {
        if urls.count == 1 { return "\(named(urls[0])) wurde übersprungen und nicht entpackt." }
        return "\(archives(urls.count)) wurden übersprungen und nicht entpackt: \(listed(urls))."
    }

    /// Archives that were refused; the reasons are in the sheet.
    static func archivesRefused(_ urls: [URL]) -> String {
        if urls.count == 1 { return "\(named(urls[0])) wurde nicht entpackt." }
        return "\(archives(urls.count)) wurden nicht entpackt: \(listed(urls))."
    }

    /// Archives the job did not get to, or ended at.
    static func notUnpacked(_ urls: [URL]) -> String {
        "Nicht entpackt: \(listed(urls))."
    }

    /// Archives that go to the default program: the app cannot unpack them. Every one of them is opened once.
    static func openedByDefault(_ refusals: [ArchiveRefusal]) -> String {
        if refusals.count == 1, let one = refusals.first {
            let archive = named(one.archive)
            return one.reason == .encrypted
                ? "\(archive) ist verschlüsselt und wird mit dem Standardprogramm geöffnet."
                : "\(archive) ist mit einem Verfahren gepackt, das finderchen nicht kann, und wird mit dem Standardprogramm geöffnet."
        }
        return "\(listed(refusals.map(\.archive))) werden mit dem Standardprogramm geöffnet: finderchen kann sie nicht entpacken (verschlüsselt oder mit einem anderen Verfahren gepackt)."
    }

    /// Something half-made of ours that could not be removed, with its place; also after a success.
    static func leftovers(_ urls: [URL]) -> String {
        func place(_ url: URL) -> String { "\(named(url)) in \(named(url.deletingLastPathComponent()))" }
        if urls.count == 1 {
            return "Ein unfertiger oder leerer Rest von finderchen ließ sich nicht entfernen. Er liegt versteckt als \(place(urls[0])) und kann in den Papierkorb."
        }
        let shown = urls.prefix(3).map(place)
        let rest = urls.count - shown.count
        let list = rest > 0 ? shown.joined(separator: ", ") + " und \(rest) " + (rest == 1 ? "weiterer" : "weitere") : joined(shown)
        return "\(urls.count) unfertige oder leere Reste von finderchen ließen sich nicht entfernen. Sie liegen versteckt: \(list). Sie können in den Papierkorb."
    }

    static let cancelledFirst = "Abgebrochen."

    // MARK: Refusals

    /// Why an archive was not unpacked, as a sentence about the archive.
    static func refusalReason(_ reason: ArchiveRefusal.Reason) -> String {
        switch reason {
        case .encrypted: return "Es ist verschlüsselt."
        case .unsupportedMethod: return "Es ist mit einem Verfahren gepackt, das finderchen nicht kann."
        case .damaged: return "Es ist beschädigt, abgeschnitten oder gar kein ZIP-Archiv."
        case let .unsafeName(path):
            return "Der Eintrag \(entry(path)) hat einen Pfad, den finderchen aus Sicherheitsgründen nicht entpackt."
        case let .throughLink(path):
            return "Der Eintrag \(entry(path)) läge hinter einem Link des Archivs. Dorthin schreibt finderchen nicht."
        case let .sameName(first, second):
            if Array(first.utf8) == Array(second.utf8) { return "Es enthält \(entry(first)) zweimal." }
            return "Die Einträge \(entry(first)) und \(entry(second)) unterscheiden sich nur in der Schreibweise. Auf den meisten Laufwerken wären sie ein und dasselbe."
        case let .fileAndFolder(path): return "\(entry(path)) ist darin zugleich eine Datei und ein Ordner."
        case .empty: return "Es enthält nichts."
        case let .nameTooLong(path): return "\(entry(path)) ist hier als Name oder Pfad zu lang."
        case let .nameNotStorable(path):
            return "Das Laufwerk nimmt den Namen \(entry(path)) nicht an: Es erlaubt ihn nicht oder hält ihn für den eines anderen Eintrags."
        case let .linkNotStorable(path):
            return "Der Eintrag \(entry(path)) ist ein Link, und dieses Laufwerk kann keine Links anlegen."
        case let .needsSpace(needed, free):
            return "Zum Entpacken braucht es etwa \(Formatters.size(needed)), auf dem Laufwerk sind \(Formatters.size(free)) frei."
        case .tooManyEntries: return "Es enthält zu viele Einträge oder zu lange Pfade für finderchen."
        case let .attributeName(path):
            return "Der Eintrag \(entry(path)) lässt sich auf diesem Laufwerk nicht ablegen: Namen, die mit „._“ beginnen, sind dort für Zusatzdaten von Dateien reserviert."
        }
    }

    /// The lines of the sheet about refused archives: three at most, and how many more there are.
    static func refusalLines(_ refusals: [ArchiveRefusal]) -> [String] {
        var lines = refusals.prefix(3).map { "\(named($0.archive)): \(refusalReason($0.reason))" }
        let rest = refusals.count - lines.count
        if rest > 0 { lines.append(rest == 1 ? "Und 1 weiteres." : "Und \(rest) weitere.") }
        return lines
    }

    static func refusalTitle(_ refusals: [ArchiveRefusal]) -> String {
        refusals.count == 1 ? "\(named(refusals[0].archive)) wurde nicht entpackt." : "\(archives(refusals.count)) wurden nicht entpackt."
    }

    static let alsoNotUnpacked = "Außerdem nicht entpackt:"

    // MARK: Failures

    /// What a failure means for packing or unpacking, by the part of the job it is about. Never "nothing was touched":
    /// of several archives, the earlier ones may be unpacked already. Every name is on one line and cut in the middle,
    /// also in the texts the other jobs share.
    static func archiveMessage(_ failure: FileFailure, role: ArchiveRole, packing: Bool) -> String {
        let name = named(failure.url)
        let reading = role == .source || role == .archive
        let nothingMade = packing ? " Das Archiv wurde nicht angelegt." : " Von diesem Archiv wurde nichts abgelegt."
        switch (role, failure.reason) {
        case (_, .changed): return "\(name) hat sich inzwischen verändert."
        case let (_, .ejecting(volume)): return "\(entry(volume)) wird gerade ausgeworfen."
        case (.source, .nameTooLong), (.folder, .nameTooLong): return "\(name) ist hier als Name oder Pfad zu lang."
        case (.source, .noPermission): return "Dir fehlen die Rechte, um \(name) zu lesen."
        case (.source, .taken): return "\(name) und ein anderes Objekt haben im Archiv denselben Namen. Nur eines passt hinein."
        case (.source, .invalidName):
            return "Der Name von \(name) oder das Ziel, auf das es als Link zeigt, lässt sich in einem ZIP-Archiv nicht speichern."
        case (.source, .unsupportedKind): return "\(name) ist von einer Art, die sich nicht packen lässt."

        case (.archive, .noPermission): return "Dir fehlen die Rechte, um \(name) zu entpacken."
        case (.archive, .unsupportedKind): return "\(name) ist keine gewöhnliche Datei und lässt sich nicht entpacken."
        case (.archive, .volumeFull): return "Auf dem Laufwerk ist nicht genug Platz, um \(name) zu entpacken."
        case (.archive, .tooLargeForVolume): return "Eine Datei in \(name) ist zu groß für dieses Laufwerk."
        case (.archive, .nameTooLong):
            return "\(name) liegt zu tief in Ordnern: Der Pfad zum Entpacken wäre zu lang. Lege das Archiv weiter oben ab."
        case (.archive, .readOnlyVolume):
            return "Das Laufwerk, auf dem \(name) liegt, kann nur gelesen werden. Dort lässt sich nichts entpacken."
        case (.archive, .locked): return "Der Ordner, in dem \(name) liegt, ist gesperrt. Darin lässt sich nichts entpacken."
        case (.archive, .other(0)):
            return "Beim Entpacken von \(name) hat ein anderes Programm etwas verändert, das finderchen dafür angelegt hatte." + nothingMade

        case (.made, .nameTooLong): return "\(name) ist hier als Name oder Pfad zu lang." + nothingMade
        case (.made, .volumeFull): return "Auf dem Laufwerk ist nicht genug Platz für \(name)." + nothingMade
        case (.made, .tooLargeForVolume): return "\(name) wäre zu groß für dieses Laufwerk." + nothingMade
        case (.made, .noPermission) where packing: return "Dir fehlen die Rechte, um \(name) anzulegen." + nothingMade
        case (.made, .taken):
            return packing
                ? "Für \(name) fand sich kein freier Name." + nothingMade
                : "Für \(name) fand sich kein freier Name. Das Archiv dazu wurde nicht entpackt."
        case (.made, .readOnlyVolume): return "\(name) lässt sich nicht anlegen: Das Laufwerk kann nur gelesen werden." + nothingMade
        // Placing a result names the archive (`.archive`), never the result: these two only come with packing.
        case (.made, .locked) where packing: return "Der Ordner, in dem \(name) entstehen sollte, ist gesperrt." + nothingMade
        case (.made, .gone) where packing:
            return "Den Ordner, in dem \(name) entstehen sollte, gibt es nicht mehr." + nothingMade
        case (.made, .other(0)):
            return "Beim Schreiben von \(name) ist etwas schiefgegangen. Ein anderes Programm hat vielleicht etwas daran verändert." + nothingMade
        case (.made, _): return reasonMessage(for: failure, file: name, reading: false) + nothingMade

        case (.folder, .noPermission):
            return packing ? "Dir fehlen die Rechte, um in \(name) ein Archiv anzulegen." : "Dir fehlen die Rechte, um in \(name) etwas zu entpacken."
        case (.folder, .readOnlyVolume):
            return packing
                ? "\(name) liegt auf einem Laufwerk, das nur gelesen werden kann. Dort lässt sich kein Archiv anlegen. Kopiere die Objekte in einen Ordner, in dem du schreiben darfst, und packe sie dort."
                : "\(name) liegt auf einem Laufwerk, das nur gelesen werden kann. Dort lässt sich nichts entpacken. Kopiere das Archiv in einen Ordner, in dem du schreiben darfst, und entpacke es dort."
        case (.folder, .locked):
            return packing ? "\(name) ist gesperrt. Darin lässt sich kein Archiv anlegen." : "\(name) ist gesperrt. Darin lässt sich nichts entpacken."
        case (.folder, .targetChanged):
            return packing
                ? "\(name) ist nicht mehr der Ordner, in dem das Archiv entstehen sollte." + nothingMade
                : "\(name) ist nicht mehr der Ordner, in dem entpackt werden sollte. Ab da wurde nichts mehr entpackt."
        default: return reasonMessage(for: failure, file: name, reading: reading)
        }
    }

    // MARK: Undo

    static func archivesStay(_ count: Int) -> String {
        count == 1 ? " Am Archiv wurde nichts geändert." : " An den Archiven wurde nichts geändert."
    }
}

// MARK: - Always open with

extension Strings {
    /// While a change of default applications waits: for the system's question, for the end of another change before
    /// it, or only for the system. So it promises no question.
    static func waitingForDefaultApp(_ app: String, for items: [FileItem]) -> String {
        "Warte auf macOS: \(kinds(of: items)) immer mit \(given(app)) öffnen."
    }

    /// finderchen itself chosen in "Öffnen mit" or "Immer öffnen mit": nothing was opened or changed.
    static let notWithFinderchen = "Mit finderchen selbst lässt sich das nicht öffnen. Wähl ein anderes Programm."

    /// The end of a change: what opens with `app` now, what did before, what stays as it was, what something else
    /// changed meanwhile, and the files that may still have a choice of their own. An application with the name and
    /// identifier of another one here, but another version, carries its version.
    static func defaultAppEnd(_ outcome: DefaultAppChange.Outcome, app: AppInfo, for items: [FileItem]) -> String {
        func named(_ result: DefaultAppChange.Result) -> String? {
            let types = outcome.results.filter { $0.result == result }.map(\.type)
            let found = items.filter { item in AppChoices.type(of: item).map(types.contains) ?? false }
            return found.isEmpty ? nil : kinds(of: found)
        }
        let apps = [app] + outcome.results.compactMap {
            switch $0.result {
            case let .unchanged(current), let .other(current): current
            case .changed, .alreadySet: nil
            }
        }
        func title(_ app: AppInfo) -> String {
            guard let version = app.version,
                  apps.contains(where: { $0.name == app.name && $0.bundleID == app.bundleID && $0.version != version })
            else { return given(app.name) }
            return given("\(app.name) (\(version))")
        }
        var sentences: [String] = []
        if let changed = named(.changed) { sentences.append("\(changed) öffnen jetzt mit \(title(app)).") }
        if let same = named(.alreadySet) { sentences.append("\(same) öffnen schon mit \(title(app)).") }
        var told: [DefaultAppChange.Result] = []
        for result in outcome.results.map(\.result) where !told.contains(result) {
            told.append(result)
            guard let what = named(result) else { continue }
            switch result {
            case .changed, .alreadySet: break
            case let .unchanged(current?): sentences.append("Unverändert: \(what) öffnen weiter mit \(title(current)).")
            case .unchanged(nil): sentences.append("Unverändert: Für \(what) ist kein Standardprogramm festgelegt.")
            case let .other(current?): sentences.append("Nicht wie gewählt: \(what) öffnen jetzt mit \(title(current)).")
            case .other(nil): sentences.append("Nicht wie gewählt: Für \(what) ist jetzt kein Standardprogramm festgelegt.")
            }
        }
        if !outcome.keptOverrides.isEmpty {
            // Only a possibility: the choice may be unreadable, or the answer came too late.
            let names = someNames(outcome.keptOverrides)
            sentences.append(
                outcome.keptOverrides.count == 1
                    ? "Falls für \(names) ein eigenes Programm festgelegt ist, gilt das vielleicht weiter."
                    : "Falls für \(names) eigene Programme festgelegt sind, gelten die vielleicht weiter.")
        }
        return sentences.joined(separator: " ")
    }

    /// ".pdf-Dateien", ".jpg- und .png-Dateien", ".pdf-Dateien und .rtfd-Pakete": the extensions of the items, each
    /// once. A package is not called a file: its context menu says "Paketinhalt zeigen".
    private static func kinds(of items: [FileItem]) -> String {
        func compound(_ word: String, _ items: [FileItem]) -> String? {
            var extensions: [String] = []
            for item in items {
                let ext = ".\(FileNames.shown(fileExtension(of: item.name)))-"
                if !extensions.contains(ext) { extensions.append(ext) }
            }
            return extensions.isEmpty ? nil : joined(extensions) + word
        }
        let files = compound("Dateien", items.filter { $0.kind != .package })
        let packages = compound("Pakete", items.filter { $0.kind == .package })
        return joined([files, packages].compactMap { $0 })
    }
}

// MARK: - Settings window

extension Strings {
    static let settingsTitle = "Einstellungen"
    static let standardFileManager = "finderchen als Standard-Dateimanager"
    static let backToFinder = "Zurück zum Finder"
    static let newWindowsOpenIn = "Neue Fenster öffnen in"
    static let downloads = "Downloads"
    static let homeFolder = "Benutzerordner"
    static let otherFolder = "Anderer Ordner…"
    static let chooseFolder = "Auswählen"

    /// ⌘N with a browser window in front opens the folder of that window; the Dock icon opens a window only when there
    /// is none, else it brings one back.
    static let newWindowsNote =
        "Gilt beim Start, für das Dock-Symbol ohne offene Dateifenster und für ⌘N, wenn keines vorn ist."
    /// Says nothing about why: it may be deleted, on a drive that is not connected, or out of reach.
    static let newWindowFolderMissing =
        "Dieser Ordner ist gerade nicht zu finden. Solange er fehlt, öffnet sich stattdessen dein Benutzerordner."
    static let newWindowFolderSilent =
        "Ob es diesen Ordner noch gibt, ist gerade unklar: Das Laufwerk antwortet nicht rechtzeitig."

    /// A chosen folder in the list; one named like a fixed entry also says where it is.
    static func chosenFolder(_ folder: URL) -> String {
        let name = FileNames.shown(folder.lastPathComponent)
        guard [downloads, homeFolder].contains(name) else { return name }
        let place = (folder.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        return "\(name) (\(FileNames.shown(place)))"
    }

    // The standard file manager. "Führen zu finderchen" is what the two entries say: the desktop and programs that
    // address the Finder itself stay with it.
    static let readingFileManager = "Wird gelesen …"
    /// The system has not said in time where finderchen is entered; the answer may still come.
    static let fileManagerSilent =
        "macOS antwortet gerade nicht. Ob finderchen eingetragen ist, ist deshalb unklar; sobald die Antwort da ist, steht sie hier."

    /// While a change runs: the system may ask about folders, not ask at all, or still have a question open about
    /// something else, for which this change waits.
    static func changingFileManager(on: Bool) -> String {
        "Wird \(on ? "ein" : "aus")geschaltet: finderchen wartet auf macOS. Ist noch eine Frage von macOS offen, beantworte sie bitte."
    }

    private static let foldersOfOthers = "Ordner aus anderen Programmen"
    private static let revealsOfOthers = "„Im Finder zeigen“"

    /// Where finderchen is entered.
    private static func fileManagerPlaces(_ state: FileManagerSwitch.State) -> String {
        let (folders, reveals) = (foldersOfOthers, revealsOfOthers)
        switch (state.folders, state.reveals, state.isRevealsKnown) {
        case (true, true, _): return "\(folders) und \(reveals) führen zu finderchen."
        case (true, false, true): return "\(folders) führen zu finderchen, \(reveals) nicht."
        case (true, false, false):
            return "\(folders) führen zu finderchen. Ob \(reveals) das auch tut, kann finderchen gerade nicht feststellen."
        case (false, true, _): return "\(reveals) führt zu finderchen, \(folders) nicht."
        case (false, false, true): return "\(folders) und \(reveals) führen nicht zu finderchen."
        case (false, false, false):
            return "\(folders) führen nicht zu finderchen. Ob \(reveals) das tut, kann finderchen gerade nicht feststellen."
        }
    }

    /// The same, and what the user can do about it.
    static func fileManager(_ state: FileManagerSwitch.State) -> String {
        let places = fileManagerPlaces(state)
        let foldersBack = "„\(backToFinder)“ stellt für Ordner den Finder ein."
        switch (state.folders, state.reveals, state.isRevealsKnown) {
        case (true, true, _):
            return "\(places) Laufende Programme merken das vielleicht erst nach einem Neustart oder einer Neuanmeldung. "
                + "Ausschalten stellt den Finder ein."
        case (true, false, true): return "Nur halb eingeschaltet: \(places) Einschalten ergänzt das Fehlende, \(foldersBack)"
        case (true, false, false): return "\(places) Einschalten versucht beides, \(foldersBack)"
        case (false, true, _):
            return "Nur halb eingeschaltet: \(places) "
                + "Einschalten ergänzt das Fehlende, „\(backToFinder)“ stellt \(revealsOfOthers) auf den Finder um."
        case (false, false, true):
            return "\(places) Beim Einschalten fragt macOS vielleicht nach. Späteres Ausschalten stellt den Finder ein."
        case (false, false, false):
            return "\(places) Versuch es mit dem Schalter oder öffne dieses Fenster später noch einmal."
        }
    }

    /// For the status bar when the settings are closed: a change that did not work, or only half, and what is true
    /// after it, in the words of the settings; `nil` for the other ends.
    static func fileManagerUnseenEnd(_ outcome: FileManagerSwitch.Outcome, on: Bool) -> String? {
        switch outcome {
        case let .partly(state), let .failed(state):
            return [fileManagerEnd(outcome, on: on), fileManagerPlaces(state)].compactMap { $0 }.joined(separator: " ")
        case .done, .declined, .notInstalled: return nil
        }
    }

    /// The end of a change, said before `fileManager`; `nil` when that says it all. Only what happened: the state may
    /// be another one by the time this is read.
    static func fileManagerEnd(_ outcome: FileManagerSwitch.Outcome, on: Bool) -> String? {
        switch outcome {
        case .done:
            return on
                ? nil
                : "Ausgeschaltet. Laufende Programme merken das vielleicht erst nach einem Neustart oder einer Neuanmeldung."
        case .declined:
            return on
                ? "Du hast für Ordner das bisherige Programm behalten, deshalb wurde nichts geändert."
                : "Du hast für Ordner finderchen behalten, deshalb wurde nichts geändert."
        case .partly: return "Das \(on ? "Ein" : "Aus")schalten hat nicht ganz geklappt."
        case .failed: return "Das \(on ? "Ein" : "Aus")schalten hat nicht geklappt."
        // The switch is off limits where finderchen is not installed, so only a copy without an identifier gets here.
        case .notInstalled: return "Mit diesem finderchen geht das nicht, es wurde nichts geändert. Installier es neu."
        }
    }

    /// Not in "Programme": why the switch is off limits. It shows "off", so an entry that is there all the same (of
    /// another copy, or from before this one was moved) has to be said.
    static func fileManagerNotInstalled(_ state: FileManagerSwitch.State?) -> String {
        let reason = "Umschalten geht nur, wenn finderchen im Ordner „Programme“ liegt. Leg es dort hinein und öffne es von dort."
        let entered: String
        switch (state?.folders ?? false, state?.reveals ?? false) {
        case (true, true): entered = "für Ordner aus anderen Programmen und für „Im Finder zeigen“"
        case (true, false): entered = "für Ordner aus anderen Programmen"
        case (false, true): entered = "für „Im Finder zeigen“"
        case (false, false): return reason
        }
        return reason + " Eingetragen ist ein finderchen trotzdem schon: \(entered)."
    }
}
