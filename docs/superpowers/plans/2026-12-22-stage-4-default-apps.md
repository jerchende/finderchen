# finderchen Stufe 4 „Einbinden“ Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** „Öffnen mit“ und „Immer öffnen mit“ im Kontextmenü, „Im Finder zeigen“ aus anderen Programmen landet in finderchen, und ein kleines Einstellungsfenster schaltet das ein und aus.

**Architecture:** `FinderchenKit` bekommt die Regeln (welche Typen, welche Reihenfolge, was nach dem Umstellen wirklich gilt) hinter zwei Protokollen, `AppRegistry` und `FileManagerRegistry`. Nur die App setzt die echten Umsetzungen über NSWorkspace und CFPreferences ein; Tests bekommen aufzeichnende. Eingehende Dateien nimmt `application(_:open:)` an und gibt sie an `WindowManager.reveal`.

**Tech Stack:** Swift (Sprachmodus 5), AppKit, UniformTypeIdentifiers, CFPreferences, XCTest. Keine fremden Pakete.

**Spec:** `docs/superpowers/specs/2026-12-16-finderchen-design.md`, Abschnitte „‚Öffnen mit‘ und Standardprogramm“, „Finder ersetzen“, „Einstellungen“, „Reihenfolge“.

## Global Constraints

- macOS 26.0 oder neuer, Apple Silicon. Öffentliches Repo: keine echten Pfade, Datei- oder Benutzernamen, keine Screenshots; Testdaten werden erzeugt.
- Bezeichner Englisch, Oberfläche und Doku Deutsch. Sichtbare Texte nur in `Strings.swift`, und jeder ist in jedem Fall wahr, der ihn auslösen kann.
- **Kein Test ändert oder liest Standardprogramme, `NSFileViewer` oder die Einstellungen des Nutzers.** `Services.make` nimmt beide Registries ohne Vorgabe entgegen, wie heute `trasher` und `finder`; nur `AppDelegate` übergibt die echten. `ReachGuard` lehnt die echten in Tests ab.
- Kein Dateizugriff und keine Abfrage von Launch Services auf dem Hauptthread, keine wiederkehrenden Timer. Das Kontextmenü wartet beim Öffnen auf nichts.
- Tests warten auf Bedingungen, nie auf feste Zeiten. Ein Test, der erwartet, dass etwas *nicht* geschieht, wird einmal mit eingebautem Fehler belegt.
- Auf dem Mac des Nutzers nur gezielte Tests, jeweils einmal; die ganze Suite läuft auf GitHub. Keine Messläufe mit Fenstern. Kein Test macht einen Ton, zeigt ein Fenster oder einen Systemdialog oder erreicht Papierkorb, Finder oder allgemeine Zwischenablage.
- `App/Info.plist` wird aus `project.yml` erzeugt; Änderungen nur dort.
- Commits im Angular-Stil, klein, ohne Ticket und Trailer, auf `feature/stage-4-default-apps`. Umsetzer pushen nicht.

## Geprüfte Tatsachen

Am 22.12.2026 mit zwei Wegwerf-Apps und erfundenen Endungen geprüft, mit Zustimmung des Nutzers, macOS 27.2. `NSFileViewer` steht wieder wie vorher.

| Frage | Ergebnis |
|---|---|
| Setzen mit `setDefaultApplication(at:toOpen: UTType)` | macOS fragte jedes Mal; der Dialog erschien nach etwa 0,25 s, vor dem Fenster der aufrufenden, aktiven App |
| „Verwenden“ | Abschluss ohne Fehler, nicht auf dem Hauptthread; `urlForApplication(toOpen:)` nennt sofort das neue Programm, für Typ und Datei |
| „Behalten“ | `NSCocoaErrorDomain` 256 mit `NSUnderlyingError` `NSOSStatusErrorDomain` -128; das alte Programm bleibt |
| Endung, die kein Programm angemeldet hat | geht ebenso (dynamischer Typ), auch mit einem Programm, das die Endung nicht nennt |
| Apps in temporären Ordnern | bietet macOS nicht an; aus `/Applications` schon |
| `NSFileViewer` (globale Einstellung) auf eine eigene App | wirkte sofort, ohne Neuanmeldung, für ein **danach** gestartetes Programm. Schon laufende Programme: nicht geprüft |
| `activateFileViewerSelecting`, `selectFile(_:inFileViewerRootedAtPath:)` mit Datei | kommen als gewöhnliches „Dokument öffnen“ (`aevt`/`odoc`) mit **den Dateien** an, mehrere in einem Ereignis, auch mit nicht angemeldetem Typ. Im Ereignis steht kein Hinweis, dass „zeigen“ gemeint war |
| Dasselbe beim Kaltstart | das Ereignis kommt vor `applicationDidFinishLaunching` |
| `selectFile(nil, inFileViewerRootedAtPath: Ordner)` | nur „erneut geöffnet“ (`rapp`), der Ordner kam **nicht** an |
| Programme je Typ (pdf, txt, jpg, html, md) | 16 bis 22; Liste 0,3 bis 7,3 ms beim ersten, 0,1 bis 0,2 ms beim zweiten Mal; Namen und Icons 4 bis 9 ms; das erste ist immer das Standardprogramm |
| Datei ohne Endung | Typ `public.data`, also „beliebige Daten“ |
| Eintrag für `public.folder` | Finder, auch wenn für `NSFileViewer` ein anderer Dateimanager eingetragen ist |
| **Nicht geprüft** | ob macOS für `public.folder` eine eigene App annimmt; ob ein Menüeintrag *mit Untermenü* bei gedrückter Umschalttaste im offenen Menü wechselt. Beides klärt die Handprüfung, die Rückfallwege stehen in 4 und 15 |

## Entscheidungen, die der Entwurf offen ließ

„[sichtbar]“ heißt: Der Nutzer merkt es.

**Öffnen mit**

1. [sichtbar] „Öffnen mit“ steht direkt nach „Öffnen“, wenn alle markierten Objekte Dateien oder Dokumentpakete sind. Bei Ordnern und Programmen (`.app`) fehlt es.
2. Der Typ folgt aus der Endung in der Zeile (`UTType(filenameExtension:)`, bei Paketen `conformingTo: .package`), ohne Dateizugriff. Ohne Endung gilt `public.data`.
3. [sichtbar] Reihenfolge: Standardprogramm zuerst mit dem Zusatz „(Standard)“, Trennlinie, die übrigen nach Namen, Trennlinie, „Anderes Programm…“. Bei mehreren Typen nur Programme, die alle öffnen können; „(Standard)“ nur, wenn es für alle dasselbe ist. Gleichnamige Programme tragen ihre Version dahinter, bei gleicher Version ihren Ordner.
4. [sichtbar] Umschalttaste: zwei Einträge, der zweite als `isAlternate` mit `.shift`, beide mit eigenem Untermenü. Wechselt das in der Handprüfung nicht im offenen Menü, tauscht ein `CFRunLoopObserver` während der Menüverfolgung Titel und Bedeutung nach `NSEvent.modifierFlags`.
5. Die Programmliste lädt im Hintergrund, sobald das Kontextmenü entsteht. Bis sie da ist, zeigt das Untermenü „Lädt…“ und füllt sich dann selbst. Kein Zwischenspeicher: Ein frisch installiertes Programm soll sofort erscheinen.
6. [sichtbar] „Anderes Programm…“ öffnet den Auswahldialog in „Programme“, nur für Programme.
7. [sichtbar] Mehr als `openLimit` Dateien fragen vorher, wie beim Öffnen. Ein laufendes Umbenennen wird erst abgeschlossen (`afterRenames`).
8. [sichtbar] „Immer öffnen mit“ **stellt erst um und öffnet dann**, auch nach „Behalten“. Grund: Öffnete sich das Programm zuerst, läge sein Fenster womöglich über der Frage von macOS.
9. [sichtbar] Solange macOS auf die Antwort wartet, sagt die Statusleiste das. Ein eigenes Nach-vorn-Holen entfällt, der Dialog kam von selbst nach vorn.
10. [sichtbar] Das Ergebnis kommt aus dem Nachprüfen, nicht aus dem Fehlercode: „.pdf-Dateien öffnen jetzt mit ‚Vorschau‘.“, „Unverändert: .pdf-Dateien öffnen weiter mit ‚…‘.“ oder „… öffnen schon mit …“ (dann fragt macOS gar nicht). Mehrere Typen: eine Meldung.
11. [sichtbar] Mehrere Typen nacheinander, je Typ eine Frage von macOS; „Behalten“ bei einem hält die anderen nicht auf. Abweichung vom Entwurf: Es gilt für jeden Typ der Auswahl, denn macOS nimmt auch ein Programm an, das den Typ nicht nennt.
12. [sichtbar] Ohne Endung ist „Immer öffnen mit“ ausgegraut. Es würde sonst alle unbekannten Dateien umstellen.
13. Nach einer angenommenen Umstellung entfernt finderchen `com.apple.LaunchServices.OpenWith` an den ausgewählten Dateien (`removexattr` mit `XATTR_NOFOLLOW`). Misslingt das, nennt die Meldung die Dateien. Andere Dateien mit eigener Ausnahme bleiben, wie sie sind (README).
14. Eine zweite Umstellung wartet, bis die erste beantwortet ist. Schließt das Fenster vorher, zeigt ein anderes das Ergebnis (`showElsewhere`).

**Finder ersetzen**

15. [sichtbar] Der Schalter stellt zwei Dinge um: das Programm für Ordner (`public.folder`, macOS fragt voraussichtlich) und `NSFileViewer`. Reihenfolge: erst Ordner; bei „Behalten“ bleibt alles, wie es war, und der Schalter springt zurück. Nimmt macOS Ordner grundsätzlich nicht an, stellt der Schalter nur „Im Finder zeigen“ um und sagt es; das wird vorher mit dem Nutzer abgesprochen.
16. [sichtbar] Ausschalten setzt den Finder für Ordner ein und löscht `NSFileViewer`. Ein früherer anderer Dateimanager kommt nicht zurück (Entwurf). Gelingt nur eine Hälfte, sagt der Text, welche.
17. [sichtbar] Der Schalter zeigt den wirklichen Stand, gelesen beim Öffnen des Fensters und wenn finderchen nach vorn kommt. Ist nur eine Hälfte eingetragen, steht er auf „aus“ und darunter, was gilt.
18. [sichtbar] Der Hinweis heißt: Neu gestartete Programme benutzen es sofort, laufende vielleicht erst nach einem Neustart oder einer Neuanmeldung.
19. [sichtbar] Liegt finderchen nicht in `/Applications` oder `~/Applications`, ist der Schalter aus und erklärt warum. Grund: macOS bietet Apps aus temporären Ordnern nicht an, und eine Testversion soll nichts umstellen.
20. `project.yml` meldet `public.folder` als Dokumenttyp an (`Viewer`, `LSHandlerRank: Alternate`). Dateien meldet finderchen nicht an, es soll nie als Programm für Dateien erscheinen.

**Zeigen**

21. [sichtbar] Eine Datei, ein Paket oder ein Programm wird in seinem Ordner markiert. Ein Ordner wird **geöffnet**, nicht in seinem Elternordner markiert: „Ordner öffnen“ und „Ordner zeigen“ kommen gleich an. Art und Existenz werden im Hintergrund geprüft, mit `checkTimeout`.
22. [sichtbar] Ein Fenster, das den Ordner schon zeigt und nicht sucht, kommt nach vorn, auch aus dem Dock; sonst ein neues. Der Lostipp-Filter wird gelöscht, wenn er das Ziel verdeckt. Dateien aus mehreren Ordnern: je Ordner ein Fenster, bei mehr als `openLimit` Ordnern fragt finderchen.
23. [sichtbar] Ist das Ziel weg oder versteckt und versteckte Dateien sind aus, öffnet der Ordner, und die Statusleiste sagt es. Ist auch der Ordner weg, gilt der nächste vorhandene darüber.
24. [sichtbar] Startet finderchen durch ein „Zeigen“, erscheint nur dieses Fenster, nicht zusätzlich das am Startordner.
25. Ein laufendes Umbenennen in dem Fenster wird abgeschlossen, bevor die Auswahl wechselt.

**Einstellungen**

26. [sichtbar] „Einstellungen …“ (⌘,) im App-Menü, ein kleines Fenster ohne Reiter: Schalter Standard-Dateimanager, „Versteckte Dateien zeigen“, „Neue Fenster öffnen in“ (Downloads, Benutzerordner, zuletzt gewählter Ordner, „Anderer Ordner…“). Alles gilt sofort, ohne „OK“. ⇧⌘. und das Fenster zeigen immer denselben Stand.

## Review Focus

1. **Die Frage von macOS bleibt liegen**, der Nutzer arbeitet weiter, wählt noch einmal „Immer öffnen mit“ oder schließt das Fenster: nichts blockiert, die zweite Umstellung wartet, die Antwort wird gemeldet (Task 3).
2. **Datei ohne Endung, unbekannte Endung, `.app`, gemischte Auswahl mit Ordner:** nie wird `public.data` umgestellt (Task 1 und Task 2).
3. **„Zeigen“, während finderchen nicht läuft:** genau ein Fenster, am richtigen Ordner, Datei markiert (Task 4).
4. **Ziel versteckt, gelöscht, auf einem hängenden Laufwerk, oder das Fenster liegt im Dock:** finderchen kommt nach vorn, bleibt bedienbar und sagt, was fehlt (Task 4).
5. **Der Schalter wird halb umgesetzt** („Behalten“, Schreibfehler, von außen geändert): Er zeigt, was wirklich gilt (Task 5).

## Dateien

| Datei | Aufgabe |
|---|---|
| `FinderchenKit/AppChoices.swift` | Typen einer Auswahl, Reihenfolge der Programme, Protokoll `AppRegistry` |
| `FinderchenKit/DefaultAppChange.swift` | Umstellen nacheinander, Nachprüfen, Ausnahme an der Datei entfernen |
| `FinderchenKit/FileManagerSwitch.swift` | Stand und Umstellen des Standard-Dateimanagers, Protokoll `FileManagerRegistry` |
| `FinderchenUI/SystemApps.swift` | die echten Umsetzungen; nur `AppDelegate` erzeugt sie |
| `FinderchenUI/OpenWithMenu.swift`, `BrowserWindowController+OpenWith.swift` | Untermenüs, Ablauf im Fenster |
| `FinderchenUI/WindowManager+Reveal.swift` | „Zeigen“ aus anderen Programmen |
| `FinderchenUI/SettingsWindow.swift` | Einstellungen |

---

### Task 1: Programme für eine Auswahl

**Files:** Create `Sources/FinderchenKit/AppChoices.swift`, `Sources/FinderchenUI/SystemApps.swift`, `Tests/FinderchenKitTests/AppChoicesTests.swift`; Modify `Services.swift`, `AppDelegate.swift`, `Tests/FinderchenUITests/ReachGuard.swift` und alle Aufrufe von `Services.make`

**Interfaces:**
- Produces: `public struct AppInfo: Equatable, Sendable { public var url: URL; public var bundleID: String?; public var name: String; public var version: String? }`
- Produces: `public protocol AppRegistry: Sendable { func apps(for type: UTType) -> [AppInfo]; func defaultApp(for type: UTType) -> AppInfo?; func info(of app: URL) -> AppInfo; func setDefault(_ app: URL, for type: UTType) async throws }`; `apps` liefert in der Reihenfolge des Systems und wird nur abseits des Hauptthreads gerufen.
- Produces: `public struct AppChoices: Equatable, Sendable { public struct Entry: Equatable, Sendable { public var app: AppInfo; public var title: String }; public var standard: Entry?; public var others: [Entry]; public static func types(of items: [FileItem]) -> [UTType]?; public static func canSetDefault(for items: [FileItem]) -> Bool; public static func load(_ types: [UTType], from registry: any AppRegistry) -> AppChoices }`. `types` ist `nil`, wenn „Öffnen mit“ fehlt, sonst ohne Doppelte in Listenreihenfolge.
- Produces: `final class SystemApps: AppRegistry` (NSWorkspace) und `Services.apps: any AppRegistry`.

- [ ] **Step 1:** `AppChoicesTests` mit aufzeichnender `FakeApps`:
  - `testTypesFollowTheExtension`: `a.pdf`, `b.PDF`, `c.txt` → `[.pdf, .plainText]`; mit einem Ordner oder `X.app` in der Auswahl → `nil`; leere Auswahl → `nil`; `README` → `[.data]`; `x.fndnone` → ein dynamischer Typ; ein Dokumentpaket → Typ, der `.package` entspricht.
  - `testNoDefaultWithoutExtension`: `canSetDefault` ist `false` für `README`, für `.config` und für `a.pdf` mit `README` zusammen, `true` für `x.fndnone`.
  - `testStandardComesFirstThenByName`: `standard` ist das Standardprogramm, `others` nach `localizedStandardCompare`, ohne `standard`.
  - `testSeveralTypesKeepOnlyCommonApps`: Schnittmenge; verschiedene Standardprogramme → `standard == nil`.
  - `testEqualNamesAreToldApart`: zwei „Editor“ 1.0 und 2.0 → „Editor (1.0)“, „Editor (2.0)“; gleiche Version → Ordnername statt Version.
- [ ] **Step 2:** Rot, umsetzen, einmal grün. `SystemApps` nur mit den im Plan genannten Aufrufen; `ReachGuard` lässt jeden Test scheitern, der `SystemApps` erzeugt. Commit `feat: list the apps for a selection`.

### Task 2: „Öffnen mit“ im Kontextmenü

**Files:** Create `Sources/FinderchenUI/{OpenWithMenu,BrowserWindowController+OpenWith}.swift`, `Tests/FinderchenUITests/OpenWithTests.swift`; Modify `ContextMenu.swift`, `BrowserWindowController+Actions.swift`, `Services.swift`, `Strings.swift`

**Interfaces:**
- Consumes: Task 1.
- Produces: `ContextMenu.Actions.openWith: ((URL, [FileItem], OpenWithMenu.Choice) -> Void)?` und `loadApps: (([UTType], @escaping @MainActor (AppChoices) -> Void) -> Void)?`; `enum OpenWithMenu { enum Choice: Equatable { case app(AppInfo, always: Bool), other(always: Bool) } }`.
- Produces: `Services.openWith: ([URL], URL) -> Void` (Dateien, Programm; echt: `NSWorkspace.open(_:withApplicationAt:configuration:)` abseits des Hauptthreads mit der Fehlermeldung von `Opener`) und `Services.chooseApp: (NSWindow?, @escaping (URL?) -> Void) -> Void` (echt: `NSOpenPanel`, `.applicationBundle`, Start in `/Applications`).

- [ ] **Step 1:** Tests Menü: `a.txt` → „Öffnen“, „Öffnen mit“, „Immer öffnen mit“ (`isAlternate`, `.shift`), dann wie bisher; Ordner, `.app` und freie Fläche ohne beide; vor der Lieferung „Lädt…“ (ausgegraut), danach „Vorschau (Standard)“, Linie, übrige, Linie, „Anderes Programm…“; ohne Programme nur „Anderes Programm…“; bei `README` ist „Immer öffnen mit“ ausgegraut; eine Lieferung nach dem Schließen des Menüs ändert nichts.
- [ ] **Step 2:** Test „kein Warten“: Eine `loadApps`, die nie liefert, hält `ContextMenu.menu` nicht auf; `FakeApps` meldet jeden Aufruf auf dem Hauptthread als Fehler.
- [ ] **Step 3:** Tests Ablauf ohne „Immer“: Auswahl von drei Dateien → ein Aufruf mit drei URLs und dem Programm, kein `setDefault`; 11 Dateien fragen; „Anderes Programm…“ mit Abbruch öffnet nichts; Treffer einer Suche öffnen unter ihrer Adresse (`url(in:)`); ein offenes Umbenennen wird vorher abgeschlossen, die Datei öffnet unter dem neuen Namen.
- [ ] **Step 4:** Umsetzen, `OpenWithTests` und `ContextMenuTests` einmal grün. Icons der Programme mit 16 pt, im Hintergrund geladen. Commit `feat: open with another app`.

### Task 3: „Immer öffnen mit“

**Files:** Create `Sources/FinderchenKit/DefaultAppChange.swift`, `Tests/FinderchenKitTests/DefaultAppChangeTests.swift`; Modify `BrowserWindowController+OpenWith.swift`, `Services.swift`, `Strings.swift`, `Tests/FinderchenUITests/OpenWithTests.swift`

**Interfaces:**
- Consumes: Task 1 und 2.
- Produces: `public actor DefaultAppChange { public enum Result: Equatable, Sendable { case changed, alreadySet, unchanged(AppInfo?) }; public struct Outcome: Equatable, Sendable { public var results: [(type: UTType, result: Result)]; public var keptOverrides: [URL] }; public init(registry: any AppRegistry, removeOverride: @escaping @Sendable (URL) -> Bool = DefaultAppChange.removeOverride); public func run(_ app: AppInfo, types: [UTType], files: [URL]) async -> Outcome; public static func removeOverride(_ file: URL) -> Bool }` (`Outcome` vergleicht von Hand, falls das Tupel es verlangt; oder ein kleines Struct). Aufrufe laufen strikt nacheinander, auch über ein `await` hinweg.
- Produces: `Services.defaultAppChange: DefaultAppChange`, eines für alle Fenster.

- [ ] **Step 1:** Kit-Tests: angenommen → `.changed`; Fehler 256/-128 → `.unchanged` mit dem alten Programm; **kein Fehler, aber das alte Programm steht noch** → `.unchanged`; Fehler, aber das neue steht → `.changed`; schon Standard → `.alreadySet` ohne `setDefault`; verglichen wird nach Bundle-ID, ohne ID nach Pfad; zwei Typen, der erste abgelehnt → der zweite wird trotzdem gesetzt.
- [ ] **Step 2:** Review Focus 1: Ein `setDefault`, das hängt (`Hold`); ein zweites `run` beginnt nicht (mit Fehlerbeleg), nach dem Loslassen kommen beide Ergebnisse in Reihenfolge.
- [ ] **Step 3:** Tests Ausnahme an der Datei: `com.apple.LaunchServices.OpenWith` an einer Testdatei ist nach `.changed` weg, nach `.unchanged` noch da; andere Attribute und Inhalt bleiben; an einem Link wird das Ziel nicht angefasst; eine schreibgeschützte Datei steht in `keptOverrides`; eine Datei ohne das Attribut zählt als Erfolg.
- [ ] **Step 4:** Fenster-Tests: erst `setDefault`, dann `openWith`, auch nach „Behalten“; währenddessen bleibt der Hinweis in der Statusleiste und geht mit der Antwort; je Ergebnis ein Test des Textes, auch mehrere Typen und ohne früheres Programm; Fenster zu vor der Antwort → `showElsewhere` bekommt das Ergebnis, die Datei öffnet trotzdem.
- [ ] **Step 5:** Umsetzen, Testklassen einmal grün. Commit `feat: always open a file type with an app`.

### Task 4: „Im Finder zeigen“ annehmen

**Files:** Create `Sources/FinderchenUI/WindowManager+Reveal.swift`, `Tests/FinderchenUITests/RevealTests.swift`; Modify `AppDelegate.swift`, `WindowManager.swift`, `BrowserWindowController+Navigation.swift`, `Services.swift`, `Strings.swift`, `project.yml`

**Interfaces:**
- Produces: `struct RevealTarget: Equatable { var folder: URL; var names: [String]; var missing: [String] }`, `Services.revealTargets: @Sendable ([URL]) -> [RevealTarget]` (nur im Hintergrund; Regeln 21 und 23, ein Eintrag je Ordner in Reihenfolge des Eingangs).
- Produces: `WindowManager.reveal(_ urls: [URL])`, `WindowManager.start(revealing urls: [URL])` (ersetzt den Aufruf von `restore()` in `AppDelegate`; ohne URLs wie bisher), `BrowserWindowController.show(_ names: [String], missing: [String])`.
- `AppDelegate.application(_:open:)` sammelt vor `applicationDidFinishLaunching` und reicht danach direkt weiter.

- [ ] **Step 1:** Tests `revealTargets` mit echten Testordnern: Datei → Elternordner und Name; Ordner → er selbst, keine Namen; `X.app` und Dokumentpaket → Elternordner; Link auf einen Ordner → der Ordner, auf den er zeigt; zwei Dateien eines Ordners → ein Eintrag; Datei weg → `missing`; Ordner weg → nächster vorhandener; NFD-Name bleibt byte-gleich; `/` geht.
- [ ] **Step 2:** Tests Fenster: Ordner schon gezeigt → kein neues Fenster, dieses vorn, Datei markiert und sichtbar gescrollt; minimiert → `bringBack`; sucht gerade → neues Fenster, die Suche bleibt; Filter verdeckt das Ziel → gelöscht; Ziel versteckt oder weg → Text in der Statusleiste; zwei Ordner → zwei Fenster; 11 Ordner → Frage; offenes Umbenennen wird abgeschlossen.
- [ ] **Step 3:** Review Focus 3 und 4: `start(revealing:)` mit einer Datei → genau ein Fenster am richtigen Ordner; mit leerer Liste → Startordner wie bisher; `application(_:open:)` vor und nach dem Start. Eine `revealTargets`, die hängt → nach `checkTimeout` beim Start das Fenster am Startordner und eine Meldung, sonst nur die Meldung; der Hauptthread läuft weiter.
- [ ] **Step 4:** `project.yml`: `CFBundleDocumentTypes` nach Entscheidung 20. Test: `App/Info.plist` nennt genau diesen einen Typ.
- [ ] **Step 5:** Umsetzen, `RevealTests` und `WindowManagerTests` einmal grün. Commit `feat: show files other apps reveal`.

### Task 5: Standard-Dateimanager umstellen

**Files:** Create `Sources/FinderchenKit/FileManagerSwitch.swift`, `Tests/FinderchenKitTests/FileManagerSwitchTests.swift`; Modify `SystemApps.swift`, `Services.swift`, `AppDelegate.swift`, `ReachGuard.swift`

**Interfaces:**
- Consumes: `AppRegistry` (für `.folder`).
- Produces: `public protocol FileManagerRegistry: Sendable { func fileViewer() -> String?; func setFileViewer(_ bundleID: String?) -> Bool }` (echt: CFPreferences, `kCFPreferencesAnyApplication`, aktueller Nutzer, jeder Rechner, danach synchronisieren; `nil` löscht den Eintrag).
- Produces: `public struct FileManagerSwitch: Sendable { public struct State: Equatable, Sendable { public var folders: Bool; public var reveals: Bool; public var isOn: Bool }; public enum Outcome: Equatable, Sendable { case done, declined, partly(State), failed(State) }; public init(app: URL, bundleID: String, apps: any AppRegistry, viewer: any FileManagerRegistry); public var isInstalled: Bool; public func state() -> State; public func turnOn() async -> Outcome; public func turnOff() async -> Outcome }`. Finder: `/System/Library/CoreServices/Finder.app`.

- [ ] **Step 1:** Tests Einschalten: Reihenfolge erst Ordner, dann `NSFileViewer`; „Behalten“ → `.declined`, `setFileViewer` nie gerufen (mit Fehlerbeleg); Schreibfehler danach → `.partly` mit dem gelesenen Stand; ein fremder Eintrag wird ersetzt.
- [ ] **Step 2:** Tests Ausschalten: Finder für Ordner, Eintrag gelöscht; „Behalten“ beim Ordner → `NSFileViewer` ist trotzdem gelöscht, `.partly`; war schon alles aus → `.done` ohne Aufrufe. Trägt inzwischen ein anderer Dateimanager in `NSFileViewer`, bleibt er unberührt.
- [ ] **Step 3:** Tests Stand: jede der vier Mischungen; `isInstalled` für `/Applications/x.app`, `~/Applications/x.app`, einen temporären Ordner und `/Applications2/x.app`.
- [ ] **Step 4:** Umsetzen, Testklasse einmal grün. Commit `feat: switch the default file manager`.

### Task 6: Einstellungsfenster

**Files:** Create `Sources/FinderchenUI/SettingsWindow.swift`, `Tests/FinderchenUITests/SettingsWindowTests.swift`; Modify `MainMenu.swift`, `AppDelegate.swift`, `WindowManager.swift`, `BrowserWindowController+Actions.swift`, `Strings.swift`, `Tests/FinderchenUITests/AppMenuTests.swift`

**Interfaces:**
- Consumes: Task 5, `Services.view`.
- Produces: `AppDelegate.showSettings(_:)`, `@MainActor final class SettingsWindow: NSWindowController` mit `init(services: Services, switcher: FileManagerSwitch, onViewSettingsChange: @escaping () -> Void)`; `WindowManager.viewSettingsChanged()` für beide Wege.

- [ ] **Step 1:** Tests: „Einstellungen …“ mit ⌘, nach „Über finderchen“; ein zweiter Aufruf holt dasselbe Fenster; „Versteckte Dateien zeigen“ wirkt sofort auf alle Fenster, ⇧⌘. ändert das Häkchen im offenen Fenster; Ordner wählen → `newWindowFolder`, Downloads → `nil`, Abbruch im Dialog ändert nichts, ein gelöschter Ordner bleibt mit Hinweis stehen.
- [ ] **Step 2:** Review Focus 5, Tests Schalter: zeigt beim Öffnen den gelesenen Stand; während der Frage von macOS ausgegraut; `.declined` springt zurück; `.partly` und `.failed` zeigen Stand und Text; von außen geändert → beim Aktivwerden der App richtig; nicht installiert → aus, ausgegraut, mit Grund. Gelesen wird nie auf dem Hauptthread.
- [ ] **Step 3:** Layout-Test wie `DialogLayoutTests` (nichts abgeschnitten, hell und dunkel, alle Texte aus Step 2). VoiceOver-Beschriftung für jedes Element.
- [ ] **Step 4:** Umsetzen, Testklassen einmal grün. Commit `feat: settings window`.

### Task 7: README, Entwurf, Abnahme

**Files:** Modify `README.md`, `docs/superpowers/specs/2026-12-16-finderchen-design.md`

- [ ] **Step 1:** README nach dem Lesen des Codes: „Stand“, Tastenkürzel (⌘, und Umschalttaste im Menü), „Bekannte Grenzen“: macOS fragt bei jeder Umstellung; Dateien mit eigener Ausnahme; keine Umstellung ohne Endung; Ordner werden geöffnet statt markiert; Programme, die nur einen Ordner nennen (`selectFile(nil, …)`), bringen finderchen nur nach vorn; Schreibtisch und Öffnen/Sichern-Dialoge bleiben beim Finder; vor dem Löschen von finderchen den Schalter ausschalten.
- [ ] **Step 2:** Entwurf: „Zwei Annahmen“ durch das Ergebnis ersetzen, Abweichungen aus 8, 9, 11 und 21 nachtragen. Commit `docs: describe stage 4`.
- [ ] **Step 3:** Handprüfung Teil 1, Testversion mit eigenen Einstellungen und Wegwerf-Dateien, ohne etwas umzustellen: „Öffnen mit“, Wechsel mit der Umschalttaste im offenen Menü, „Anderes Programm…“, Einstellungsfenster (Schalter erklärt, warum er aus ist).
- [ ] **Step 4:** Handprüfung Teil 2, erst **nach** Zusammenführen und Installieren (nur eine App in „Programme“ kann Standard werden) und nur durch den Nutzer: „Immer öffnen mit“ für einen Typ seiner Wahl; Schalter ein; „Im Finder zeigen“ aus Browser und einem weiteren Programm, bei laufendem und beendetem finderchen; ein Ordner aus dem Dock; Schalter aus und wieder ein. Lehnt macOS Ordner ab, gilt 15.

Merge nach `main` und Installation nach `/Applications` nur nach Rückfrage.
