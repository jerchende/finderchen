# finderchen Stufe 1 „Ansehen“ Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Eine benutzbare App zum Ansehen: Fenster, Liste, Favoriten, Geräte mit Auswerfen, Pfadleiste, Sortieren je Ordner, Filtern beim Tippen, Öffnen, Quick Look, Aktualisierung von außen.

**Architecture:** Ein Swift-Paket mit zwei Bibliotheken: `FinderchenKit` (Logik ohne Oberfläche) und `FinderchenUI` (AppKit). Das App-Target enthält nur `main.swift`, damit `swift test` auch Fenster und Tastatur ohne Xcode prüfen kann. Gelesen wird auf Hintergrund-Queues, ein `FolderModel` je Fenster hält den sichtbaren Zustand auf dem Hauptthread.

**Tech Stack:** Swift (Sprachmodus 5), AppKit, XCTest, XcodeGen. Keine fremden Pakete.

**Spec:** `docs/superpowers/specs/2026-12-16-finderchen-design.md`

## Global Constraints

- macOS 26.0 oder neuer, Apple Silicon, Bundle-ID `net.erchen.finderchen`.
- Keine App-Sandbox, Hardened Runtime an, Signatur über `CODE_SIGN_IDENTITY`, sonst ad hoc mit Hinweis.
- Öffentliches Repo: keine echten Pfade, Dateinamen, Favoriten oder Screenshots. Tests erzeugen ihre Daten in temporären Ordnern.
- Bezeichner Englisch, Oberfläche und Doku Deutsch. Alle sichtbaren Texte stehen in `Strings.swift`.
- Kein Dateizugriff auf dem Hauptthread. Kein Netzwerkcode, kein Index, keine wiederkehrenden Timer.
- Zeilen 24 pt, Pfadleiste oben, Statusleiste unten, Farben vom System.
- Geschwindigkeit: 700 Dateien < 50 ms, 10.000 < 100 ms, Filter bei 10.000 < 16 ms, Start < 500 ms.
- Commits im Angular-Stil ohne Ticket. Arbeit auf Branch `feature/stage-1-browse` (`--no-track`).
- Stufe 1 verändert keine Dateien des Nutzers. Umbenennen, Einfügen, Papierkorb und Ablegen von Dateien kommen in Stufe 2.

## Review Focus

1. Ordner ohne Leserecht oder verschwundener Ordner: Meldung in der Liste statt leerer Liste oder Absturz (Task 5).
2. Umlaute in zerlegter Unicode-Form (`u` + Trema): Filter `ü` und `u` finden sie (Task 3).
3. Schneller Ordnerwechsel: Das Ergebnis des langsameren, älteren Ladens darf das neue nicht überschreiben (Task 5).
4. Änderungen von außen, während gefiltert wird oder etwas markiert ist: Filter, Auswahl und Scrollposition bleiben (Task 5, 7).
5. Beschädigte Einstellungsdatei: App startet mit Vorgaben, die alte Datei bleibt als `.defekt` erhalten (Task 4).

---

### Task 1: Gerüst, das baut und ein Fenster zeigt

**Files:** Create `Package.swift`, `project.yml`, `.gitignore`, `scripts/generate-project.sh`, `scripts/build.sh`, `App/main.swift`, `Sources/FinderchenKit/FileItem.swift`, `Sources/FinderchenUI/{AppDelegate,Strings,MainMenu}.swift`, `Tests/FinderchenUITests/AppMenuTests.swift`

**Interfaces:**
- Produces: `public final class AppDelegate: NSObject, NSApplicationDelegate`; `enum MainMenu { static func build() -> NSMenu }`; `enum Strings` mit statischen Texten.
- Produces: `public struct FileItem: Equatable, Sendable { name: String; displayName: String; kind: Kind; isSymlink: Bool; isHidden: Bool; size: Int64?; modified: Date; fileID: UInt64 }`, `enum Kind { case folder, package, file }`. `size` ist nur bei `.file` gesetzt.

- [ ] **Step 1:** Branch anlegen: `git switch -c feature/stage-1-browse --no-track origin/main`.
- [ ] **Step 2:** Test `testMenuHasShortcuts`: Im gebauten Menü hat „Neues Fenster“ ⌘N, „Übergeordneter Ordner“ ⌘↑, „Öffnen“ ⌘↓, „Zurück“ ⌘[, „Vor“ ⌘], „Pfad eingeben“ ⌘L, „Neu laden“ ⌘R, „Versteckte Dateien zeigen“ ⇧⌘., „Pfad kopieren“ ⌥⌘C, „Auswerfen“ ⌘E.
- [ ] **Step 3:** `swift test` schlägt fehl, weil `MainMenu` fehlt.
- [ ] **Step 4:** Paket, Menü und Delegate anlegen. Menüpunkte schicken Selektoren an die Responder-Kette. `project.yml` mit einem App-Target `finderchen` aus `App/`, das `FinderchenUI` einbindet, `.gitignore`: `.build/ build/ *.xcodeproj .swiftpm/ .superpowers/ .DS_Store`.
- [ ] **Step 5:** `swift test` grün; `scripts/build.sh` endet mit `Built: …/build/finderchen.app`; `codesign -d --entitlements - build/finderchen.app` zeigt keine Sandbox.
- [ ] **Step 6:** Commit `feat: scaffold app and package`.

### Task 2: Ordner lesen

**Files:** Create `Sources/FinderchenKit/{DirectoryReader,FolderNames}.swift`, `Tests/FinderchenKitTests/{DirectoryReaderTests,TempFolder}.swift`

**Interfaces:**
- Produces: `public enum DirectoryReader { public static func read(_ folder: URL) throws -> [FileItem] }`, `public enum ReadError: Error, Equatable { case notFound, noPermission, notAFolder, other(Int32) }`.
- Produces: `public enum FolderNames { public static func displayName(of folder: URL) -> String }`.
- Produces (Tests): `final class TempFolder { let url: URL; func file(_ name: String, size: Int = 0, modified: Date? = nil) throws; func folder(_ name: String) throws -> URL }`, räumt im `deinit` auf.

- [ ] **Step 1:** Tests:
  - `testReadsNamesSizesDatesAndKinds`: Datei mit 1234 Byte und gesetztem Datum, Ordner, `X.app`-Ordner (`.package`), Symlink auf Ordner (`isSymlink`, `.folder`), kaputter Symlink (`.file`), `.hidden` und per `UF_HIDDEN` versteckte Datei (`isHidden`).
  - `testReadsMoreThanOneBuffer`: 5.000 Dateien, 5.000 verschiedene Namen.
  - `testErrors`: fehlend → `.notFound`, Rechte 000 → `.noPermission`, Datei → `.notAFolder`.
  - `testDisplayNames`: `FolderNames` liefert für `/Applications` dasselbe wie `FileManager.displayName(atPath:)`, für einen eigenen Ordner den echten Namen.
- [ ] **Step 2:** Tests schlagen fehl.
- [ ] **Step 3:** `read` mit `getattrlistbulk`, 256-KB-Puffer, Attribute Name, Objekttyp, Änderungszeit, Flags, Datei-ID, Datenlänge; `ATTR_CMN_RETURNED_ATTRS` und `ATTR_CMN_ERROR` auswerten. Unterstützt ein Dateisystem den Aufruf nicht (`ENOTSUP`), auf `readdir` + `lstat` ausweichen. Pakete über `UTType(filenameExtension:)` konform zu `.package`, je Endung gemerkt. Übersetzte Namen nur für Ordner direkt unter `/`, `/Users`, dem Benutzerordner und für `.localized`-Ordner abfragen.
- [ ] **Step 4:** Tests grün. Commit `feat: read folders with getattrlistbulk`.

### Task 3: Sortieren und Filtern

**Files:** Create `Sources/FinderchenKit/{SortOrder,FileKinds,NameFilter}.swift` und passende Tests

**Interfaces:**
- Produces: `public struct SortOrder: Codable, Equatable, Sendable { enum Key: String { case name, modified, size, kind }; key; ascending; static let byName; static let newestFirst; func toggled(_ key: Key) -> SortOrder }`, `public func sorted(_ items: [FileItem], by: SortOrder) -> [FileItem]`.
- Produces: `public enum FileKinds { static func name(for item: FileItem) -> String }` („Ordner“, sonst Beschreibung des `UTType`, sonst „Dokument“).
- Produces: `public struct FoldedNames { init(_ items: [FileItem]); func indexes(matching query: String) -> [Int] }`, `public func matchRange(of query: String, in name: String) -> Range<String.Index>?`.

- [ ] **Step 1:** Tests:
  - `testFoldersAlwaysFirst`: für alle vier Merkmale in beiden Richtungen.
  - `testNameOrderIsNatural`: `a2`, `a10`, `Ä`, `b` in genau dieser Reihenfolge wie `localizedStandardCompare`.
  - `testSizeOrder`: Ordner nach Namen, Dateien nach Größe, Pakete nach Namen hinter den Dateien, auch absteigend.
  - `testEqualValuesFallBackToName`.
  - `testToggled`: anderes Merkmal beginnt bei Datum und Größe absteigend, sonst aufsteigend; gleiches Merkmal dreht um.
  - `testFilter`: `RECH` findet `Abrechnung`; `u` und `ü` finden `Über` in beiden Unicode-Formen; leere Anfrage liefert alle in unveränderter Reihenfolge; `matchRange` trifft im Originalnamen die richtige Stelle.
- [ ] **Step 2:** Rot, umsetzen, grün. Gefilterte Namen werden einmal je Ordner vorbereitet, nicht je Tastendruck.
- [ ] **Step 3:** Commit `feat: sort and filter file lists`.

### Task 4: Einstellungen, Verlauf, Pfadeingabe

**Files:** Create `Sources/FinderchenKit/{JSONStore,FolderSorts,Favorites,SavedWindows,NavigationHistory,PathInput}.swift` und passende Tests

**Interfaces:**
- Produces: `public final class JSONStore<Value: Codable> { init(file: URL, default: Value); var value: Value { get set } }`; Setzen schreibt atomar auf einer Hintergrund-Queue, `flush()` wartet darauf.
- Produces: `public struct FolderSorts: Codable { func order(for folder: URL) -> SortOrder; mutating func set(_:for:); mutating func move(from: URL, to: URL) }`.
- Produces: `public struct Favorites: Codable { var folders: [URL]; static let initial; mutating func insert(_ url: URL, at: Int); mutating func move(from: Int, to: Int); mutating func remove(at: Int) }`.
- Produces: `public struct SavedWindow: Codable { folder: URL; frame: String }`, `public struct ViewSettings: Codable { showHidden: Bool }`.
- Produces: `public struct NavigationHistory { struct Entry { folder: URL; selection: Set<String>; scrollY: Double }; current; canGoBack; canGoForward; mutating func visit(_:leaving:); mutating func back(leaving:) -> Entry?; mutating func forward(leaving:) -> Entry? }`.
- Produces: `public enum PathInput { enum Target: Equatable { case folder(URL), file(URL), notFound }; static func resolve(_ text: String, relativeTo: URL, home: URL) -> Target }`.

- [ ] **Step 1:** Tests:
  - `testDamagedFileFallsBackAndIsKept`: kaputtes JSON → Vorgabe, Datei liegt als `….defekt` daneben.
  - `testSortDefaults`: Downloads → `newestFirst`, sonst `byName`; gesetzte Ordnung überlebt Neuladen; `move` nimmt auch Unterordner mit.
  - `testFavorites`: Anfang Downloads, Dokumente, Programme; doppeltes Einfügen verschiebt statt zu verdoppeln.
  - `testHistory`: zurück und vor stellen Auswahl und Scrollwert her; neuer Besuch leert „vor“.
  - `testPathInput`: `~`, `~/x`, absolut, relativ, Leerraum am Rand, `file://`-Adresse, Datei → `.file`, Unsinn → `.notFound`.
- [ ] **Step 2:** Rot, umsetzen, grün. Commit `feat: remember sort orders, favorites and history`.

### Task 5: Ordnermodell mit Beobachtung

**Files:** Create `Sources/FinderchenKit/{FolderModel,DirectoryWatcher}.swift` und Tests

**Interfaces:**
- Consumes: alles aus Task 2 bis 4.
- Produces: `public final class DirectoryWatcher { init(folder: URL, onChange: @escaping @Sendable () -> Void); func stop() }` (FSEvents, Bündelung 0,2 s).
- Produces: `@MainActor public final class FolderModel { enum State { case loading, loaded, failed(ReadError) }; private(set) var folder: URL; state; rows: [FileItem]; totalCount: Int; var filter: String; var showHidden: Bool; var sort: SortOrder; var selection: Set<String>; var onChange: ((Change) -> Void)?; enum Change { case replaced, updated, state }; init(reader: @escaping @Sendable (URL) throws -> [FileItem] = DirectoryReader.read); func open(_ folder: URL); func reload() }`.

- [ ] **Step 1:** Tests:
  - `testStaleLoadIsDropped`: Ordner A liest 200 ms, B sofort; nach beidem zeigt das Modell B.
  - `testReloadKeepsSelectionAndFilter`: fremde neue und gelöschte Datei; Filter bleibt, verschwundene Namen fallen aus der Auswahl.
  - `testExternalChangeArrives`: echte Datei anlegen, `updated` kommt innerhalb von 0,5 s.
  - `testVanishedFolderGoesUp`: gelöschter Ordner → nächster vorhandener darüber.
  - `testNoPermission`: `state == .failed(.noPermission)`, `rows` leer.
  - `testFilterSelectsFirstMatch` und `testOpenClearsFilter`.
  - `testHiddenFilesAreExcludedFromTotal`.
  - `testReaderNeverRunsOnMainThread`.
- [ ] **Step 2:** Rot, umsetzen, grün. Jedes Laden trägt eine laufende Nummer, nur die neueste darf übernehmen. Unveränderte Listen lösen kein `onChange` aus. `loading` wird erst nach 1 s gemeldet.
- [ ] **Step 3:** Commit `feat: add live folder model`.

### Task 6: Laufwerke und Auswerfen

**Files:** Create `Sources/FinderchenKit/{Volumes,Ejector}.swift` und Tests

**Interfaces:**
- Produces: `public struct Volume: Equatable { url; name; isEjectable: Bool; isNetwork: Bool; freeBytes: Int64?; deviceID: String? }`, `public enum Volumes { static func mounted() -> [Volume]; static func sharingDevice(with: Volume, in: [Volume]) -> [Volume] }`.
- Produces: `public enum Ejector { static func eject(_ volume: Volume) async throws }`, `struct EjectError: Error { volumeName: String; blockers: [String] }`.

- [ ] **Step 1:** Tests: `testStartupVolumeIsNotEjectable`; `testDiskImageMountsAndEjects` und `testBusyImageNamesBlocker` mit einem selbst erzeugten 10-MB-Image (`hdiutil`), bei dem ein Testprozess eine Datei offen hält. Verbietet die Umgebung `hdiutil`, überspringt sich der Test mit Grund.
- [ ] **Step 2:** Rot, umsetzen mit `FileManager.unmountVolume(at:options:[.allPartitionsAndEjectDisk])`; das blockierende Programm kommt aus `NSFileManagerUnmountDissentingProcessIdentifierErrorKey`. Grün.
- [ ] **Step 3:** Commit `feat: list and eject volumes`.

### Task 7: Liste mit Tastatur, Filter und Statusleiste

**Files:** Create `Sources/FinderchenUI/{FileListController,FileTableView,FileRowViews,IconProvider,StatusBar,Formatters}.swift`, `Tests/FinderchenUITests/FileListTests.swift`

**Interfaces:**
- Consumes: `FolderModel`, `FileKinds`, `matchRange`.
- Produces: `final class FileListController: NSViewController { init(model: FolderModel); let table: FileTableView; var onOpen: (([FileItem], _ newWindow: Bool) -> Void)?; var onSort: ((SortOrder.Key) -> Void)?; var selectedItems: [FileItem]; var scrollY: Double }`.
- Produces: `@MainActor final class IconProvider { func icon(for item: FileItem, in folder: URL, update: @escaping (NSImage) -> Void) -> NSImage }` (Typ-Icon sofort, echtes Icon nur für Pakete und Ordner, asynchron).
- Produces: `enum Formatters { static func date(_: Date, now: Date) -> String; static func size(_: Int64?) -> String }`.

- [ ] **Step 1:** Tests mit künstlichen `NSEvent`s in einem nicht sichtbaren Fenster:
  - `testTypingFilters`: `r`,`e`,`c`,`h` → nur Treffer, erster markiert; Rücktaste kürzt; Esc leert.
  - `testSpace`: nach Buchstaben Teil des Filters, nach einer Pfeiltaste Quick Look (Rückruf `onPreview`).
  - `testReturnAndDoubleClickOpen`, `testCommandDoubleClickOpensNewWindow`.
  - `testHeaderClickSorts`: meldet das Merkmal, Pfeil steht in der richtigen Spalte.
  - `testReloadKeepsScrollAndSelection`: 1.000 Zeilen, gescrollt, eine Datei kommt oben dazu; die oberste sichtbare Datei bleibt dieselbe.
  - `testFormatters`: „Heute, 17:08“, „Gestern, 14:30“, „14.12.26, 22:27“, „182 KB“, „–“.
  - `testErrorAndEmptyTexts`: „Kein Zugriff auf diesen Ordner“, „Dieser Ordner ist leer.“, „Kein Treffer. Esc zeigt wieder alles.“
- [ ] **Step 2:** Rot, umsetzen, grün. Spalten Name, Geändert, Größe, Art; feste Zeilenhöhe 24, abwechselnde Zeilenfarben, Mehrfachauswahl, Treffer im Namen hervorgehoben. Die Statusleiste zeigt Filter mit ✕, „4 von 20“, „3 von 20 ausgewählt“ oder „20 Objekte“, rechts den freien Platz. Zeilen sind Ziehquelle mit Datei-URLs, nach außen nur Kopieren.
- [ ] **Step 3:** Commit `feat: show files in a fast list`.

### Task 8: Fenster, Pfadleiste, Navigation

**Files:** Create `Sources/FinderchenUI/{BrowserWindowController,PathBar,WindowManager}.swift`, Modify `AppDelegate.swift`, `Tests/FinderchenUITests/{BrowserWindowTests,PathBarTests}.swift`

**Interfaces:**
- Consumes: `FileListController`, `NavigationHistory`, `PathInput`, `JSONStore`.
- Produces: `final class BrowserWindowController: NSWindowController { init(folder: URL, select: Set<String>, services: Services); func go(to: URL, select: Set<String>); let model: FolderModel }`, `struct Services { sorts, favorites, windows, view: JSONStore<…>; icons: IconProvider; opener: (URL) -> Void }`, `final class WindowManager { func newWindow(at: URL, select: Set<String>); func restore(); func leaveVolume(_: URL) }`.

- [ ] **Step 1:** Tests:
  - `testSortIsRememberedPerFolder`: A nach Größe sortieren, nach B (Name) und zurück → A wieder nach Größe.
  - `testUpSelectsLeftFolder`, `testBackRestoresSelection`.
  - `testPathSegments`: Klick auf Segment öffnet es; bei 300 pt Breite bleiben erstes und letztes Segment sichtbar.
  - `testPathEntry`: ⌘L, Dateipfad, Enter → Ordner offen, Datei markiert; Unsinn → Feld bleibt, Text „Ordner nicht gefunden“; Esc schließt.
  - `testNewWindowUsesCurrentFolder`, `testRestoreSkipsMissingFolders` (fehlender Ordner → nächster vorhandener).
  - `testOpenFileUsesOpener`, `testOpenSymlinkToFolderNavigates`.
- [ ] **Step 2:** Rot, umsetzen, grün. Titelzeile transparent mit Pfadleiste darin, Seitenleiste in voller Höhe, Mindestgröße 560 × 320. Das Suchsymbol erscheint erst in Stufe 3.
- [ ] **Step 3:** Commit `feat: browse folders in multiple windows`.

### Task 9: Seitenleiste

**Files:** Create `Sources/FinderchenUI/SidebarController.swift`, Modify `BrowserWindowController.swift`, `Tests/FinderchenUITests/SidebarTests.swift`

**Interfaces:**
- Consumes: `Favorites`, `Volumes`, `Ejector`, `WindowManager.leaveVolume`.
- Produces: `final class SidebarController: NSViewController { var onOpen: ((URL, _ newWindow: Bool) -> Void)?; func show(current: URL) }`.

- [ ] **Step 1:** Tests: `testShowsFavoritesAndVolumes`; `testMissingFavoriteIsDimmedAndDoesNotOpen`; `testDropFolderAddsFavorite`, Datei wird abgelehnt; `testReorder`; `testRemoveFromMenu`; `testCurrentFolderIsHighlighted`; `testEjectLeavesVolumeFirst`: Fenster auf dem Volume stehen vor dem Auswerfen im Benutzerordner; `testEjectErrorText`: „Backup lässt sich nicht auswerfen: Vorschau benutzt es noch.“; `testSeveralVolumesText`: „Backup und Daten ausgeworfen. Du kannst das Gerät jetzt abziehen.“
- [ ] **Step 2:** Rot, umsetzen, grün. Geräte aktualisieren sich über `NSWorkspace`-Meldungen, nicht per Timer. Breite 200 pt, veränderbar.
- [ ] **Step 3:** Commit `feat: add sidebar with favorites and devices`.

### Task 10: Quick Look, Kontextmenü, Festplattenvollzugriff

**Files:** Create `Sources/FinderchenUI/{PreviewController,ContextMenu,DiskAccess}.swift`, Modify `BrowserWindowController.swift`, `AppDelegate.swift`, Tests dazu

**Interfaces:**
- Produces: `enum ContextMenu { static func menu(for items: [FileItem]) -> NSMenu }`, `enum DiskAccess { static func isGranted() -> Bool }`.

- [ ] **Step 1:** Tests: `testMenuForFile` (Öffnen, Vorschau, Pfad kopieren), `testMenuForPackage` zusätzlich „Paketinhalt zeigen“, `testMenuForFolder` zusätzlich „In neuem Fenster öffnen“; `testCopyPath`: mehrere Pfade zeilenweise; `testPreviewFollowsSelection`.
- [ ] **Step 2:** Rot, umsetzen, grün. Fehlt der Vollzugriff, erklärt beim ersten Start ein Hinweis den Grund und öffnet auf Knopfdruck die passende Seite der Systemeinstellungen; „Später“ geht immer.
- [ ] **Step 3:** Commit `feat: add quick look and context menu`.

### Task 11: Messen und beschreiben

**Files:** Create `Sources/finderchen-bench/main.swift`, `scripts/measure.sh`, `README.md`, Modify `Package.swift`

- [ ] **Step 1:** `scripts/measure.sh` baut Release, erzeugt Ordner mit 700, 10.000 und 100.000 Dateien in `$TMPDIR` und misst über die echte Liste in einem Fenster: Öffnen bis gezeichnet, Filter-Tastendruck, Scrollen über 100 Bildschirmseiten (längstes Bild), App-Start. Ausgabe als Tabelle Ziel/Median/Maximum, Exitcode 1 bei verfehltem Median.
- [ ] **Step 2:** `scripts/measure.sh` läuft grün. Wird ein Ziel verfehlt, erst profilieren, dann beheben, nicht das Ziel ändern.
- [ ] **Step 3:** README auf Deutsch: was es ist, Stand, Bauen, Signieren mit Zertifikat, Tastenkürzel, Messwerte.
- [ ] **Step 4:** Einmal von Hand in der gebauten App: zwei Fenster, USB-Laufwerk oder Image auswerfen, Hell/Dunkel, Quick Look mit Pfeiltasten, Leerlauf in der Aktivitätsanzeige bei 0 % CPU.
- [ ] **Step 5:** Commit `feat: measure speed targets`.
