# finderchen Stufe 3 „Finden und Packen“ Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** finderchen sucht Namen im Ordner und allen Unterordnern (⌘F) und packt und entpackt ZIP-Archive, ohne je etwas zu überschreiben oder außerhalb des Ziels zu schreiben.

**Architecture:** Ein Suchtreffer ist eine gewöhnliche `FileItem`-Zeile mit `location` (Ordnerpfad unter dem Startordner). `FolderModel` bekommt einen Suchmodus: eine Breitensuche mit `getattrlistbulk` liefert Treffer im Hintergrund nach, FSEvents über den ganzen Baum halten sie aktuell. Die Oberfläche adressiert jede Zeile nur über `FileItem.url(in:)` und erkennt sie an `FileItem.key`, so wirken die Befehle aus Stufe 2 auf Treffern unverändert. ZIP liest und schreibt eigener Code in `FinderchenKit` auf Compression (rohes DEFLATE) und `crc32` aus libz; Packen und Entpacken sind Aufträge der bestehenden Warteschlange, schreiben unter einem vorläufigen Namen und legen am Ende mit `FileMover.moveOwnPartial` ab.

**Tech Stack:** Swift (Sprachmodus 5), AppKit, `getattrlistbulk`, FSEvents, Compression (`COMPRESSION_ZLIB`), libz (`crc32`, Modul `zlib` linkt selbst), `openat`/`mkdirat`/`symlinkat`, XCTest. Keine fremden Pakete, kein externes Programm in der App.

**Spec:** `docs/superpowers/specs/2026-12-16-finderchen-design.md`, Abschnitte „Filtern und Suchen“, „Dateioperationen“ (Warteschlange, Rückgängig, ZIP), „Tastatur und Maus“ (Kontextmenü), „Geschwindigkeit“, „Aktuell bleiben“, „Dem Umsetzer überlassen“. Stufe 4 („Öffnen mit“, Einstellungen) gehört nicht hierher.

## Global Constraints

- macOS 26.0 oder neuer, Apple Silicon. Öffentliches Repo: keine echten Pfade, Datei- oder Benutzernamen, keine Screenshots; Testdaten werden erzeugt.
- Bezeichner Englisch, Oberfläche und Doku Deutsch. Sichtbare Texte nur in `Strings.swift`, und jeder ist in jedem Fall wahr, der ihn auslösen kann; der Test eines Textes deckt jeden dieser Fälle. Auch Namen, die die App auf der Platte anlegt („Archiv.zip“), kommen aus `Strings.swift` und werden dem Kit übergeben.
- Kein Dateizugriff auf dem Hauptthread, keine wiederkehrenden Timer. Solange nichts gesucht wird, gibt es keinen Suchfaden und keinen Baumbeobachter.
- **Nie stillschweigend überschreiben.** Jedes Umbenennen und Ablegen geht durch `FileMover.move`, das Ablegen eigener vorläufiger Dateien durch `FileMover.moveOwnPartial`; neue Dateien entstehen mit `O_CREAT | O_EXCL | O_NOFOLLOW`, Ordner mit `mkdir`/`mkdirat`, Links mit `symlinkat`. `FileManager.moveItem`, `copyItem`, `replaceItem` und `Process` werden in der App nicht verwendet.
- **Endgültig gelöscht** wird weiter nur, was das README unter „Was finderchen mit Dateien nie tut“ nennt; vorläufige Dateien und Ordner von Packen und Entpacken zählen zu den eigenen vorläufigen Dateien.
- Alles, was Dateien anfasst, ist an ihre Identität gebunden (Gerät und Inode; beim Archiv dazu Größe und Änderungsdatum) und bestimmt Arten mit `lstat`. Ein Link ist der Link, nie sein Ziel: Suche, Packen und Entpacken folgen keinem Link und schreiben nie durch einen.
- Tests warten auf Bedingungen (`waitUntil`, `reach`, `within`, Erwartungen, `Hold`), nie auf feste Zeiten. Ein Test, der erwartet, dass etwas *nicht* geschieht (nichts geschrieben, keine Lieferung nach Abbruch, kein Ton), wird einmal mit dem Fehler belegt: Fehler in eine Kopie einbauen, diesen einen Test rot sehen; der Bericht nennt den Fehler.
- **Testläufe auf diesem Mac (Entscheidung des Nutzers vom 19.12.2026, ersetzt jede frühere Regel über wiederholte Läufe):** Ein Umsetzer führt nur die Tests aus, die er geändert hat oder prüft (`swift test --filter …`), jeweils einmal. Keine wiederholten Läufe, kein Lauf der ganzen Suite; die ganze Suite läuft auf GitHub, nachdem der Koordinator gepusht hat. Disk-Image-Tests (`FINDERCHEN_DISK_TESTS=1`), der neue Test mit 5 GB (`FINDERCHEN_LARGE_TESTS=1`) und alles, was ein Fenster zeigt (Bench, `scripts/measure.sh`), nur, wenn ein Task es nennt, und so oft, wie er es nennt.
- Kein Test macht einen Ton, zeigt ein Fenster oder einen Systemdialog, erreicht den echten Papierkorb, den echten Finder, die allgemeine Zwischenablage oder die Ordner des Nutzers. Tests dürfen `/usr/bin/unzip`, `/usr/bin/zipinfo`, `/usr/bin/zip` und `/usr/bin/ditto` als Gegenprobe auf eigenen Testdateien aufrufen und `/System/Volumes` lesen.
- Suchen, Packen und Entpacken machen keinen Ton (die Töne aus Stufe 2 bleiben, wie sie sind).
- Die Geschwindigkeitsziele der Stufen 1 und 2 gelten weiter, dazu die aus Task 10.
- README-Sätze schreibt, wer den Code gelesen hat; dieser Plan sagt, was stimmen muss, nicht den Wortlaut.
- Commits im Angular-Stil, klein, ohne Ticket und Trailer, auf `feature/stage-3-find-pack`. Umsetzer pushen nicht.

## Geprüfte Tatsachen

Mit Wegwerf-Programmen auf erfundenen Dateien unter `$TMPDIR` gemessen, macOS 27.2, M1 Ultra, Load Average um 5, Cache warm:

| Frage | Ergebnis |
|---|---|
| `ditto -c -k` ohne Schalter | legt neben jede Datei eine `._`-Datei (hier trägt jede Datei ein erweitertes Attribut), mit `--sequesterRsrc` unter `__MACOSX/`; mit `--norsrc --noextattr --noqtn --noacl` sauber. Nur eine Quelle je Archiv |
| UTF-8-Kennzeichen (Bit 11) | `ditto` und `zip` setzen es nie, Umlaute und Emoji sind für andere Systeme dann CP437-Zeichensalat; `bsdtar` setzt es. Alle speichern die Namensbytes der Platte (NFD bleibt NFD) |
| `bsdtar --format zip` | 5,8 s für 10.000 kleine Dateien (ditto und zip 1,0 s); macht beim Entpacken aus NFC-Namen NFD |
| Entpacken von `../x`, `a/../../x`, `/abs/x` | kein Werkzeug schreibt außerhalb: unzip und ditto schneiden `../` ab, bsdtar lehnt ab; absolute Pfade landen bei allen unterhalb des Ziels |
| Link-Eintrag, dann Datei „durch“ ihn (auch Link auf absoluten Ordner) | keiner folgt; ditto und unzip brechen ab, bsdtar überspringt den Eintrag |
| Doppelter Name, Paar `A.txt`/`a.txt` | alle drei überschreiben stillschweigend den ersten |
| Verschlüsselt (Bit 0) | ditto: Fehler, nichts geschrieben; unzip überspringt; **bsdtar fragt ohne Terminal 10.002-mal nach dem Kennwort und hinterlässt eine Datei** |
| Ein Byte in den Daten gekippt | alle melden es, alle hinterlassen Teile (ditto 625, bsdtar 626 von 10.000 Dateien, unzip alle mit einer leeren) |
| Abgeschnittenes Archiv | **ditto meldet „Couldn't read pkzip central header“ und endet mit 0**; bsdtar endet mit 0 |
| Namen ohne Kennzeichen, kein gültiges UTF-8 (`M\x81ller`) | ditto liest Mac Roman („MÅller“), bsdtar scheitert; nach ZIP-Norm ist es CP437 („Müller“) |
| Zeilenumbruch im Namen, absoluter Link | unzip macht `ab.txt` und verweigert den Link (Exit 2); ditto und bsdtar behalten beides |
| Ordnerdaten nach `ditto -x -k` | Dateien behalten Datum und Rechte, Ordner bekommen die Uhrzeit des Entpackens |
| Über 4 GB (5 GB dünn besetzt) | ditto schreibt ZIP64 (Extra `0x0001`, Datenbeschreibung), 15 s, `unzip -t` in Ordnung. Entpackt wurden die 5 GB nicht (Platz) |
| `COMPRESSION_ZLIB` | ist rohes DEFLATE (RFC 1951): zlib entpackt es mit `wbits = -15` |
| Packen 1 GB Text / 1 GB Zufall | ditto 30,0 / 23,0 s; bsdtar 29,0 / 24,4 s; eigener Durchlauf mit Compression samt `crc32` **14,0 / 19,5 s**; zlib Stufe 6 25,6 / 19,6 s |
| Entpacken 10.000 kleine Dateien / 1 GB | ditto 2,9 / 1,2–3,4 s, unzip 1,7 s, bsdtar 1,5 / 1,4 s |
| AppleArchive, libarchive | AppleArchive kennt nur `aar`, kein ZIP; libarchive liegt nur als `libarchive.tbd` ohne Header im SDK |
| Namenssuche mit `getattrlistbulk`, Breitensuche | 100.000 Dateien in 1.111 Ordnern: fertig 180 ms, erster Treffer (dritte Ebene) 4 ms. 456.000 Einträge in 160.000 Ordnern: 5,1 s warm, 9,0 s kalt; die Kosten liegen je Ordner (rund 30 µs) |
| Einhängepunkte | `ATTR_CMN_DEVID` meldet in der Liste beim Einhängepunkt das Gerät des Elternordners; nur `ATTR_DIR_MOUNTSTATUS` (`DIR_MNTSTATUS_MNTPOINT`) erkennt ihn. `stat` meldet für `/` und `/System/Volumes/Data` dasselbe `st_dev`: Eine Suche ab `/` fände ohne diese Prüfung alle Benutzerdateien doppelt |
| Nicht prüfbar | Archive Utility und Windows (Fenster bzw. kein Rechner; `ditto -x -k` las UTF-8-Kennzeichen, NFC, NFD und Emoji richtig); ob ditto die Quarantäne des Archivs weitergibt (der Befehls-Sandkasten versieht jede neue Datei ohnehin damit); Netzlaufwerke |

## Entscheidungen, die der Entwurf offen ließ

„[sichtbar]“ heißt: Der Nutzer merkt es.

**Suchen**

1. [sichtbar] ⌘F oder das ⌕ rechts in der Titelzeile öffnet dort ein Suchfeld. Solange es Text hat, zeigt das Fenster Treffer: Spalte „Ort“ rechts neben „Name“, die Statusleiste zeigt den Stand der Suche statt des Filters, der Fenstertitel nennt die Suche. Grund: Dort sitzt das ⌕ im Entwurf.
2. [sichtbar] Suche und Lostipp-Filter laufen nie zusammen: Die Suche löscht den Filter; Tippen in der Liste geht ins Suchfeld (der Fokus wandert dorthin), die Rücktaste kürzt den Suchtext, ↓ und Return im Feld markieren den ersten Treffer in der Liste. Grund: zwei Texte zugleich wären nicht zu lesen.
3. Treffer ist, was die Regel des Filters trifft: Teil des angezeigten Namens, ohne Groß/Klein und Akzente. Grund: eine Regel, die der Nutzer schon kennt.
4. [sichtbar] Treffer stehen sortiert wie der Ordner, Ordner oben; ein Klick auf einen Spaltenkopf (auch „Ort“) sortiert die Treffer und wird nicht für den Ordner gemerkt. Neue Treffer werden eingefügt, die oberste sichtbare Zeile und die Auswahl bleiben stehen. Grund: dieselbe Ordnung wie überall, und nichts springt unter der Hand weg.
5. Gesucht wird in Breite: erst der Startordner, dann jede Ebene tiefer. Grund: Nahe Treffer kommen zuerst.
6. (beim Bau geändert) Die erste Lieferung kommt mit dem ersten Treffer oder, wenn 0,1 s lang keiner kam, mit dem Stand bis dahin (gelesene Ordner); danach höchstens alle 0,1 s, sobald es etwas Neues gibt. Eine neue Suche beginnt 0,1 s nach dem letzten Tastendruck; die alten Treffer bleiben, bis die neue liefert oder endet. Grund: kein leeres Aufblinken, kein Neustart je Taste auf langsamen Laufwerken.
7. [sichtbar] Bei 100.000 Treffern hört die Suche auf und sagt es. Grund: Speicher, und 100.000 Zeilen sind die gemessene Grenze fürs Scrollen.
8. [sichtbar] (beim Bau geändert) Treffer bleiben aktuell wie Zeilen: FSEvents über den ganzen Baum, gesammelt 0,2 s; Verschwundenes geht, Neues erscheint, ein umbenannter Ordner nimmt seine Treffer mit. Wird ein Ordner durch einen anderen gleichen Namens ersetzt, meldet macOS nur den Ordner darüber; die Suche erkennt den Tausch an der Dateinummer und liest den neuen samt Unterordnern neu. Dabei bleiben die alten Treffer etwa 0,2 s stehen (antwortet das Laufwerk nicht, bis es antwortet), damit gleich gebliebene nicht verschwinden und wiederkommen (läuft die Suche noch, gehen sie sofort, und der neue Ordner kommt nach ihrem Ende dran). Verglichen wird nur, wenn der Ordner darüber gemeldet ist: Auf Laufwerken, die bei jedem Lesen neue Nummern vergeben, kostet das je Meldung ein Lesen des Teilbaums. Ein Ereignis, das keinen gelesenen Ordner betrifft, ändert nichts und kostet den Hauptthread nichts. Ein Treffer, der nach eigenem Umbenennen nicht mehr passt, verlässt die Liste, und die Statusleiste sagt es. Auf Netzlaufwerken gilt das nur für Änderungen von diesem Mac; ⌘R sucht neu.
9. Treffer haben dieselben Identitätsregeln wie Zeilen und keine eigenen: Adresse nur über `url(in:)`, Umbenennen an Name und `fileID` gebunden, alle anderen Befehle binden beim Auslösen, was an der Adresse liegt. Die Lücke bis zur nächsten Meldung der Beobachtung (höchstens 0,5 s) ist dieselbe wie bei Zeilen.
10. [sichtbar] Auf Treffern gehen: Öffnen, Quick Look, Umbenennen (auch Tab), Kopieren, Ausschneiden, Pfad kopieren, Papierkorb, ⌘Z, Ziehen, Ablegen auf einen Ordner-Treffer, Packen (nur wenn alle markierten Treffer in einem Ordner liegen), Entpacken. Aus sind Einfügen, ⌥⌘V, Neuer Ordner und Ablegen auf freie Fläche. Grund: Eine Trefferliste ist kein Ordner.
11. [sichtbar] (beim Bau geändert) „Im Ordner zeigen“ (Kontextmenü, Menü „Ablage“, ⌘↑ bei genau einem markierten Treffer, auch aus dem Suchfeld) öffnet den Ordner des Treffers in diesem Fenster, markiert ihn und beendet die Suche. ⌘↑ ohne einen markierten Treffer tut, was es immer tut. Das Menü zeigt ⌘↑ nur bei „Übergeordneter Ordner“, nicht bei „Im Ordner zeigen“: Zwei Einträge mit einem Kürzel verträgt es nicht.
12. Pakete werden gefunden, aber nicht durchsucht; versteckte Objekte nur, wenn sie eingeblendet sind (⇧⌘. sucht neu); Links werden mit ihrem eigenen Namen gefunden und nie betreten; Einhängepunkte (`ATTR_DIR_MOUNTSTATUS`) werden nie betreten, auch `/System/Volumes/Data` nicht. Die Suche liest nur Namen und Angaben, nie Inhalte; Cloud-Dateien werden nicht geladen.
13. [sichtbar] Auf langsamen Laufwerken sagt die Statusleiste von Anfang an, dass gesucht wird, mit der Zahl der gelesenen Ordner; ein eigenes „Lädt…“ gibt es nicht. Esc beendet sofort, auch wenn ein Lesen hängt; dessen Ergebnis wird verworfen.
14. [sichtbar] Esc (im Feld oder in der Liste) beendet die Suche und zeigt den Ordner mit der Auswahl von vorher. Jeder Ordnerwechsel (auch Öffnen eines Ordner-Treffers, Zurück, Seitenleiste, Pfadleiste) und das Schließen des Fensters beenden sie; ⌘N öffnet den Ordner ohne Suche. Die Suche steht nicht im Verlauf: ⌘[ nach dem Öffnen eines Treffer-Ordners führt zum Startordner ohne Suche.
15. Jedes Fenster sucht für sich, mit eigenem Suchlauf und Beobachter.
16. Ohne Suche läuft nichts. Nach dem Ende des Suchlaufs bleibt nur der FSEvents-Strom der gezeigten Treffer, bis die Suche endet.
17. [sichtbar] Ordner, die sich nicht lesen lassen, werden übersprungen und gezählt; die Statusleiste nennt die Zahl.
18. [sichtbar] (beim Bau geändert) „Ort“ zeigt den Ordnerpfad unter dem Startordner, Teile mit „ › “ verbunden; Treffer direkt im Startordner zeigen dessen Anzeigenamen.

**Packen und Entpacken**

19. Werkzeug: eigener ZIP-Leser und -Schreiber in `FinderchenKit` auf Compression und `crc32` aus libz. Gründe: (a) Kein Systemwerkzeug verlässt sich darauf, nichts zu hinterlassen und Fehler zu melden (ditto endet bei abgeschnittenem Archiv mit 0, bsdtar fragt 10.002-mal nach einem Kennwort und hinterlässt eine Datei, alle überschreiben doppelte Namen still); einen eigenen Leser fürs Prüfen vor dem Schreiben braucht es also ohnehin. (b) Compression packt 1 GB schneller als ditto (14,0 statt 30,0 s), der eigene Schreiber setzt das UTF-8-Kennzeichen, das ditto und zip weglassen, und liefert Fortschritt in Bytes, Pause und Abbruch, die kein Werkzeug bietet.
20. Packen und Entpacken laufen in der einen Warteschlange (Entwurf) mit Fortschritt in Bytes, Pause, Abbrechen, Frage beim Beenden und Ablehnung beim Auswerfen. [sichtbar] Ein kleines Packen wartet also hinter einer langen Kopie über Laufwerke.
21. (beim Bau geändert) Geschrieben wird unter einem vorläufigen Namen (`PartialNames`) im Zielordner, Archivdatei wie Entpack-Ordner; am Ende legt `FileMover.moveOwnPartial` ab. Abbruch und Fehler entfernen das Vorläufige; Reste eines Absturzes nimmt das bestehende Aufräumen.
22. [sichtbar] Namen (vom Nutzer entschieden): eine Datei ergibt ihren Namen ohne die letzte Endung mit „.zip“ („Bericht.pdf“ → „Bericht.zip“, „x.tar.gz“ → „x.tar.zip“), geteilt mit `FileNames.split(_:isFolder: false)`; ein Ordner oder Paket (Art nach `lstat`) und ein Name ohne Endung behalten den ganzen Namen („v1.2“ → „v1.2.zip“, „.config“ → „.config.zip“); mehrere Objekte ergeben „Archiv.zip“. Ist der Name belegt, auch erst während des Auftrags, kommt der nächste freie („Bericht 2.zip“, `FileNames.numberedName`), nie ein Dialog, nie ein Überschreiben. Beim Entpacken gilt dasselbe („Fotos 2“).
23. [sichtbar] „Ein Element“: Alle Einträge außer `__MACOSX/` haben denselben ersten Pfadteil, also genau eine Datei oder genau ein Ordner samt Inhalt. Es landet unter seinem Namen neben dem Archiv; sonst entsteht ein Ordner mit dem Archivnamen ohne „.zip“.
24. [sichtbar] „Entpacken“ steht im Menü, wenn jedes markierte Objekt eine Datei ist, deren Name auf „.zip“ endet (Groß/Klein egal); „Als ZIP packen“ bei jeder Auswahl. Entschieden nach Name und Art der Zeile, ohne Dateizugriff.
25. [sichtbar] (beim Bau geändert) Mehrere Archive: ein Auftrag, eins nach dem anderen, ein ⌘Z; ein abgelehntes Archiv wird genannt, die anderen werden entpackt. Sind mehr als 10 davon für das Standardprogramm, fragt finderchen vor dem Öffnen, wie bei vielen Dateien. Ein Abbruch, bevor etwas entpackt, abgelehnt oder übersprungen ist, endet still, wie bei Kopien.
26. [sichtbar] Ein Archiv wird ganz oder gar nicht entpackt; einzelne Einträge werden nicht übersprungen.
27. [sichtbar] (beim Bau geändert) Vor dem ersten Schreiben abgelehnt, mit Archiv und Grund in der Meldung: beschädigt oder abgeschnitten; unsicherer Name (absolut, `.` oder `..` als Teil, leerer Teil, NUL); Pfad durch einen Link-Eintrag; zwei Einträge desselben Namens, auch nur in Groß/Klein oder Unicode-Form verschieden; derselbe Name als Datei und Ordner; leeres Archiv; mehr Bytes als frei; zu viele Einträge (über 1.000.000) oder Ordner oder ein Verzeichnis über 256 MB; ein Name oder Pfad, der zu lang ist. Ob das Laufwerk einen Namen, einen Link oder eine Datei mit dem Namen einer Attributdatei (`._x`, siehe 29) speichern kann, und manchmal auch, ob ein Name zu lang ist, zeigt sich erst beim Schreiben; auch dann wird das Archiv als Ganzes abgelehnt, und nichts bleibt liegen. Verschlüsselte Archive und andere Packverfahren als „gespeichert“ und DEFLATE öffnet das Standardprogramm, und die Statusleiste sagt das.
28. ⌘Z nach Packen und Entpacken legt, was abgelegt wurde, in den Papierkorb (`.trashCreated`, dieselben Prüfungen wie bei Kopien: verändert heißt abgelehnt); das Archiv selbst bleibt beim Entpacken liegen. Ohne Papierkorb gilt die bestehende Frage.
29. [sichtbar] (beim Bau geändert) Packen lässt `.DS_Store`, halb geschriebene Dateien von finderchen selbst (`PartialNames`, Endung `.partial`; empfangene Dateien nicht), erweiterte Attribute, Ressourcen, Etiketten und ACLs weg; es speichert Namen in NFC mit UTF-8-Kennzeichen, Rechte, Änderungsdaten (DOS-Zeit, Extra `0x5455` und für ditto `0x5855`), Links als Links und leere Ordner. Entpacken lässt `__MACOSX/` weg, wendet keine AppleDouble-Daten an und behält die Namensbytes; ohne Kennzeichen gilt gültiges UTF-8 als UTF-8, sonst CP437. Laufwerke wie ExFAT und FAT32 halten die Attribute von `x` in einer Datei `._x`: Beim Packen von dort bleiben solche Dateien weg; beim Entpacken dorthin bleibt ein `._x` mit AppleDouble-Daten weg, wenn `x` im selben Archiv steht. Ein anderes `._x` neben `x` führt zur Ablehnung, bei einem Archiv mit Quarantäne auch ein `._x` ohne `x`, weil es sie nicht tragen kann.
30. Entpacken überträgt `com.apple.quarantine` des Archivs auf jede entpackte Datei und jeden Ordner, damit Gatekeeper Programme aus geladenen Archiven prüft, wie beim Archivierungsprogramm.
31. Das Archiv muss beim Lauf dasselbe sein wie beim Auslösen (Identität, Größe, Datum), sonst `.changed`; gelesen wird über einen beim Vorbereiten geöffneten Deskriptor. Der Zielordner ist an seine Identität gebunden (R39 aus Stufe 2).
32. Ist der Zielordner nicht beschreibbar, scheitert der Auftrag beim Vorbereiten mit der bekannten Meldung; finderchen wählt keinen anderen Ort.
33. [sichtbar] Fehler: Lässt sich beim Packen eine Quelle nicht lesen, fragt der Auftrag wie bisher (Überspringen, Nochmal, Abbrechen). Ein Schreibfehler am Archiv oder im vorläufigen Ordner (etwa volle Platte) beendet den Auftrag mit Meldung und räumt auf; ein „Nochmal“ gibt es dafür nicht. Grund: Ein halbes Archiv lässt sich nicht sicher fortsetzen, und nach Entscheidung 26 wird nichts übersprungen.

## Review Focus

1. **Feindliches oder verkorkstes Archiv aus dem Netz** (`../`, absoluter Pfad, Link-Eintrag und dann eine Datei durch ihn, derselbe Name zweimal oder in zwei Schreibweisen, Zip-Bombe): Nichts landet außerhalb, es wird gar nichts abgelegt, die Meldung nennt Archiv und Eintrag (Task 7).
2. **Name schon belegt**, vorher oder erst während des Auftrags („Name.zip“, Ordner „Fotos“): Nichts wird überschrieben, es entsteht „Name 2“ (Task 8).
3. **Archiv mit Umlauten in beiden Formen, Emoji, langen Namen, Links und leeren Ordnern** von finderchen ist für andere Werkzeuge lesbar und ohne `._`- oder `__MACOSX`-Reste; ein Finder-Archiv mit `__MACOSX` entpackt sauber (Task 6 und Task 7).
4. **Suche über einen Baum mit Link auf einen Elternordner, Paketen, versteckten Ordnern und Einhängepunkten:** jede Datei genau einmal, nichts hinter Link, Paket oder Einhängepunkt, die Suche endet (Task 2).
5. **Treffer, der sich unterdessen änderte** (Ordner woanders umbenannt, Datei ersetzt): Die Liste folgt innerhalb der Beobachtungszeit, und ein Umbenennen auf der alten Zeile benennt nichts anderes um (Task 3 und Task 4).

## Dateien

| Datei | Aufgabe |
|---|---|
| `FinderchenKit/FileItem.swift`, `DirectoryReader.swift`, `SortOrder.swift`, `NameFilter.swift` | Treffer-Zeilen, Einhängepunkte, Ordnung, Suchregel |
| `FinderchenKit/NameScan.swift` | Breitensuche |
| `FinderchenKit/FolderModel+Search.swift`, `SearchResults.swift`, `TreeWatcher.swift` | Suchmodus, sortierte Treffer, Beobachtung des Baums |
| `FinderchenKit/ZipFormat.swift`, `ZipDirectory.swift`, `ZipWriter.swift`, `ZipData.swift` | ZIP lesen und schreiben |
| `FinderchenKit/ArchivePlan.swift`, `ArchiveExtractor.swift` | Prüfen und sicheres Schreiben beim Entpacken |
| `FinderchenKit/ArchiveJobs.swift`, `PackJob.swift`, `UnpackJob.swift`, `OperationCenter+Archives.swift` | Aufträge, Namen, Ablegen, Rückgängig |
| `FinderchenUI/SearchField.swift`, `BrowserWindowController+Search.swift` | Suchfeld und Suchmodus im Fenster |
| `FinderchenUI/BrowserWindowController+Archives.swift` | Packen und Entpacken im Fenster |

---

### Task 1: Treffer als Zeilen

**Files:** Modify `Sources/FinderchenKit/{FileItem,DirectoryReader,SortOrder,NameFilter}.swift`; Test `Tests/FinderchenKitTests/{FileItemTests,DirectoryReaderTests,SortFilterTests}.swift`

**Interfaces:**
- Produces: `FileItem.location: String` (Ordnerpfad unter dem Startordner, Namen wie gespeichert, mit „/“ verbunden; leer bei Ordnerzeilen und Treffern direkt im Startordner) und `FileItem.isMountPoint: Bool`, beide Init-Parameter mit Vorgabe (`location: String = ""`, `isMountPoint: Bool = false`); `var key: String` (`name`, sonst `location + "/" + name`); `url(in:)` hängt `key` an, `url(in:named:)` ersetzt nur den letzten Teil; `static func key(of url: URL, below root: URL) -> String?` als Gegenstück, `nil` für `root` selbst und alles außerhalb.
- Produces: `SortOrder.Key.location` (Rohwert `"location"`); `sorted(_:by:)` ordnet bei gleichem Namensrang nach `location`, dann `fileID`; `public func sortsBefore(_ a: FileItem, _ b: FileItem, by order: SortOrder) -> Bool` mit genau dieser Ordnung, ohne Ränge.
- Produces: `public struct NameQuery: Sendable { public init(_ text: String); public var isEmpty: Bool; public func matches(_ item: FileItem) -> Bool }`, dieselbe Faltung wie `FoldedNames`, auf `displayName`.

- [ ] **Step 1:** Tests:
  - `testKeyAndURLOfAHit`: `name "b.txt", location "x/y"` → `key` „x/y/b.txt“, URL ohne Schrägstrich am Ende; Ordner-Treffer mit Schrägstrich, Link auf Ordner ohne; `key(of:below:)` gibt jeden Schlüssel zurück; Namen mit „:“, NFD-Umlaut und Zeilenumbruch bleiben byte-gleich.
  - `testMountPointsAreMarked`: `DirectoryReader.read` von `/System/Volumes` markiert `Data`; ein Testordner hat keinen Einhängepunkt. `readWithReaddir` ebenso.
  - `testMergingEqualsSorting`: 500 erzeugte Einträge (gleiche Namen in verschiedenen `location`, Umlaute, Zahlen, Ordner, Größen `nil`); für jede `SortOrder` mit jedem `Key`: Einfügen einzeln mit `sortsBefore` ergibt genau `sorted(_:by:)`.
  - `testQueryMatchesLikeTheFilter`: „muller“ trifft „Müller.txt“ in NFC und NFD und „MÜLLER“; leerer Text ist `isEmpty` und trifft nichts; für 200 Namen dieselbe Menge wie `FoldedNames.indexes(matching:)`.
- [ ] **Step 2:** Rot, umsetzen. `ATTR_DIR_MOUNTSTATUS` in die Anfrage, `DIR_MNTSTATUS_MNTPOINT` → `isMountPoint` (nicht über das Gerät: siehe Tatsachen). Im Fallback: `statfs` des Kinds, `f_mntonname` gleich seinem Pfad.
- [ ] **Step 3:** `FileItemTests`, `DirectoryReaderTests`, `SortFilterTests` einmal grün. Commit `feat: hit rows with location and mount points`.

### Task 2: Breitensuche nach Namen

**Files:** Create `Sources/FinderchenKit/NameScan.swift`, `Tests/FinderchenKitTests/NameScanTests.swift`

**Interfaces:**
- Consumes: Task 1, `FolderModel.Reader`.
- Produces: `public struct ScanBatch: Sendable { public var hits: [FileItem]; public var readFolders: [String]; public var folderIDs: [String: [String: UInt64]]; public var unreadable: [String]; public var isFinished: Bool; public var isCapped: Bool; public var failure: ReadError? }` (`readFolders`: `location` jedes in dieser Lieferung gelesenen Ordners, „“ für den Startordner; `folderIDs`: je gelesenem Ordner die Unterordner, die die Suche betritt, mit ihrer `fileID` aus dieser Liste; `unreadable`: `location` jedes Ordners, der sich nicht lesen ließ).
- Produces: `public final class NameScan: @unchecked Sendable { public static let hitLimit = 100_000; public init(root: URL, query: NameQuery, showHidden: Bool, below: [String] = [""], limit: Int = NameScan.hitLimit, reader: @escaping FolderModel.Reader = { try DirectoryReader.read($0) }, now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, deliver: @escaping @Sendable (ScanBatch) -> Void); public func run(); public func cancel() }`. `run()` blockiert. `below` begrenzt die Suche auf diese Ordner samt Unterordnern (für den Abgleich in Task 3); der Startordner selbst ist nie ein Treffer.

- [ ] **Step 1:** Tests mit echten Testordnern:
  - `testFindsNamesOnEveryLevel`: Treffer im Startordner, in der ersten und dritten Ebene, Ordner und Pakete selbst; `location` stimmt; `readFolders` nennt jeden gelesenen Ordner einmal.
  - `testBreadthFirst`: Ein zählender `reader` sieht alle Ordner einer Ebene vor jedem der nächsten.
  - Review Focus 4, `testEachFileOnceNothingBehindLinksPackagesOrMounts`: Link auf den Elternordner und auf einen Ordner außerhalb werden selbst gefunden, dahinter nichts; Treffer in einer `.app` wird nicht gefunden, die `.app` schon; ein Ordner mit `isMountPoint` (über einen `reader`, der die Markierung setzt) wird gefunden, nicht betreten; jeder Schlüssel genau einmal; `run()` kehrt zurück.
  - `testHiddenOnlyWhenShown`: Treffer in `.versteckt/` und `.a.txt` nur mit `showHidden`.
  - `testUnreadableFoldersAreCounted`: Ordner `0000` → er steht einmal in `unreadable`, der Rest gefunden; Rechte im Teardown zurück.
  - `testCancelEndsDeliveries`: Der `reader` hält (`Hold`) im zweiten Ordner; `cancel()`, freigeben → keine Lieferung mehr, `run()` kehrt zurück. Mit Fehlerbeleg.
  - `testBatchesAreSpaced`: mit eingespeister Uhr kommt die erste Lieferung beim ersten Treffer, weitere höchstens alle 0,1 s, die letzte mit `isFinished`.
  - `testStopsAtTheLimit`: `limit: 10` bei 50 Treffern → genau 10, `isCapped`, keine weitere Lieferung.
  - `testMissingRoot`: Startordner fehlt → eine Lieferung mit `failure == .notFound`.
- [ ] **Step 2:** Umsetzen: eine Warteschlange von `location`s, je Ordner `reader(root + location)`; betreten wird nur `.folder` ohne `isSymlink`, ohne `isMountPoint` und (bei ausgeschalteten versteckten Dateien) ohne `isHidden`. `cancel` wird vor jedem Ordner und vor jeder Lieferung geprüft.
- [ ] **Step 3:** `NameScanTests` einmal grün. Commit `feat: breadth first name scan`.

### Task 3: Suchmodus im FolderModel

**Files:** Create `Sources/FinderchenKit/{FolderModel+Search,SearchResults,TreeWatcher}.swift`, `Tests/FinderchenKitTests/{SearchModelTests,SearchResultsTests,TreeWatcherTests}.swift`; Modify `FolderModel.swift`

**Interfaces:**
- Consumes: `NameScan`, `NameQuery`, `sortsBefore`, `FolderModel.Reader`.
- Produces: `public struct SearchState: Equatable, Sendable { public enum Phase: Equatable, Sendable { case starting, searching, finished, capped, failed(ReadError) }; public var text: String; public var phase: Phase; public var hits: Int; public var foldersRead: Int; public var unreadable: Int; public var showsHitsOfText: Bool; public var limit: Int }` (`showsHitsOfText`: `false`, solange noch die Treffer des vorigen Texts stehen; `limit`: die Zahl, bei der `.capped` angehalten hat).
- Produces: `extension FolderModel { public var searchState: SearchState? { get }; public func search(for text: String); public func endSearch(readingFolder: Bool = true); public func abandonSearch(); public func searchFoldersChanged(_ folders: [URL]) -> Int?; public func showsRead(of request: Int) -> Bool }`, `static let searchDelay: TimeInterval = 0.1`. Im Suchmodus ist `folder` der Startordner, `rows` sind die Treffer, `selection` hält Schlüssel, `filter` ist leer. Betreten und Ende melden `.replaced`, neue Treffer `.updated`, nur Zahlen `.state`.
- Produces für Tests: `var searchLimit = NameScan.hitLimit`, `var scansStartedForTests: Int`, `var liveScansForTests: Int`, `var liveWatchersForTests: Int` (laufende Suchläufe und offene Beobachter).
- Produces: `struct SearchResults: Sendable { var items: [FileItem]; mutating func merge(_ hits: [FileItem], by order: SortOrder); mutating func replace(in location: String, with hits: [FileItem], by order: SortOrder); mutating func remove(below location: String); mutating func resort(by order: SortOrder) }`: sortiert, je Schlüssel einmal.
- Produces: `final class TreeWatcher: FolderWatching { init(root: URL, onChange: @escaping @Sendable (TreeChange) -> Void) }`, `enum TreeChange: Equatable, Sendable { case folders([String]), rescan, rootChanged }`; wie `DirectoryWatcher` 0,2 s gesammelt, `init` abseits des Hauptthreads. Tests geben eine eigene Fabrik.

- [ ] **Step 1:** Tests `SearchResultsTests`: `merge` hält die Ordnung von `sorted(_:by:)` und ersetzt gleiche Schlüssel; `replace(in: "a")` lässt „a/b“ und „ab“ stehen; `remove(below: "a")` nimmt „a“ und „a/b“, nicht „ab“.
- [ ] **Step 2:** Tests `SearchModelTests` mit echtem Baum und echter Beobachtung, wo nicht anders gesagt:
  - `testEnterAndEndKeepTheFolderSelection`: Auswahl „x“, Filter „y“; `search(for:)` löscht den Filter, `endSearch()` zeigt die Ordnerzeilen mit Auswahl „x“.
  - `testQuickTypingStartsOneScan`: drei Aufrufe innerhalb von `searchDelay` → ein Suchlauf (Zähler für Tests); die Treffer des vorigen Texts bleiben bis zur ersten Lieferung des neuen.
  - `testHitsArriveSortedAndKeepTheSelection`: bei jedem `.updated` sortiert nach `sort`; ein markierter Schlüssel bleibt markiert, während weitere Lieferungen kommen; Kopfklick-Sortierung über `sort` sortiert um.
  - Review Focus 5, `testChangesOnDiskAreFollowed`: Treffer gelöscht → geht; passende Datei in der dritten Ebene angelegt → kommt; Ordner mit Treffern umbenannt → Treffer unter neuem `location`, die alten weg; Treffer durch eine andere Datei gleichen Namens ersetzt → Zeile mit neuer `fileID`.
  - `testOwnChangesAreReconciledAtOnce`: mit stummer Beobachtung zeigt `searchFoldersChanged` eine Änderung ohne Ereignis.
  - `testRenamedHitThatNoLongerMatchesLeaves`.
  - `testHiddenToggleAndReloadSearchAgain`, `testRootGoneEndsTheSearch` (das Fenster geht wie bisher zum nächsten vorhandenen Ordner, `searchState == nil`).
  - `testOpeningAnotherFolderEndsTheSearch`: Suchlauf hält im `reader`; `open(_:)`, freigeben → keine Treffer-Lieferung mehr, Beobachter gestoppt. Mit Fehlerbeleg.
  - `testNothingRunsWithoutASearch`: vor der ersten und nach `endSearch()` kein Suchlauf und kein `TreeWatcher` (Zähler für Tests).
- [ ] **Step 3:** Test `TreeWatcherTests`: Änderung in der dritten Ebene kommt als `.folders(["a/b/c"])`; Umbenennen des Startordners als `.rootChanged`.
- [ ] **Step 4:** Umsetzen. Suchlauf und Beobachter laufen auf einer eigenen seriellen Warteschlange je Suche; Sortieren, Einfügen und Abgleich dort, der Hauptthread tauscht nur `rows`. Abgleich: jeder gemeldete Ordner, den die Suche gelesen hat, wird neu gelesen und ersetzt; neue Unterordner sucht ein `NameScan(below:)`; verschwundene nehmen ihre Treffer mit; `.rescan` sucht neu und behält die Auswahl; `.rootChanged` lädt den Ordner wie bisher. Ein Lesen, das noch hängt, wenn die Suche endet, wird beim Zurückkehren verworfen.
- [ ] **Step 5:** Die drei Testklassen einmal grün, dazu `FolderModelTests` einmal. Commit `feat: search mode of the folder model`.

### Task 4: Zeilen über Schlüssel und Adresse

**Files:** Modify `Sources/FinderchenUI/{FileListController,FileListController+Menu,ContextMenu,BrowserWindowController+Editing,BrowserWindowController+Clipboard,BrowserWindowController+Drag,BrowserWindowController+Actions,RenameSession,PreviewController,FileRowViews,WindowManager,Services}.swift`; Create `Tests/FinderchenUITests/HitCommandTests.swift`

**Interfaces:**
- Consumes: `FileItem.key`, `url(in:)`, `key(of:below:)`, `FolderModel.search(for:)`, `searchFoldersChanged`.
- Produces: unveränderte Signaturen. Jede Menge von Zeilennamen in `FinderchenUI` hält Schlüssel (`cutNames` heißt `cutKeys`; `ClickStart`, `RenameStop`, `AnsweredRename`, `renameCovers`, `trashing`, `showSelection`, `select(_:in:)`). `Services.folderReader: FolderModel.Reader` (Vorgabe `DirectoryReader.read`) für Fenster und Suche, damit Tests ein hängendes Lesen einspeisen. `WindowManager` ruft für Fenster im Suchmodus, deren Startordner den gemeldeten Ordner enthält, `searchFoldersChanged` statt `reload()`.

- [ ] **Step 1:** Tests mit einem Fenster im Suchmodus über `model.search(for: "x")` auf einem Baum mit `a/x.txt` und `b/x.txt`, eigene Zwischenablage und `FakeTrasher`: Markieren von `b/x.txt` und ⌘⌫ legt genau diese in den Papierkorb, ⌘Z holt sie zurück und die Zeile kommt wieder; ⇧⌘R benennt `b/x.txt` um, das Feld liegt über ihrer Zeile; ⌘C schreibt ihre URL, ⌥⌘C ihren vollen Pfad; Quick Look bekommt ihre URL; das Ziehen schreibt sie; ausgeschnitten ist nur ihre Zeile blass; Doppelklick öffnet sie (aufgezeichneter Opener).
- [ ] **Step 2:** Review Focus 5, `testRenameOnAStaleHitRenamesNothingElse`: Feld auf `b/x.txt` offen; von außen wird sie durch eine andere Datei gleichen Namens ersetzt; Übernehmen benennt die neue Datei nicht um und sagt, dass die alte fehlt (Bindung an `fileID` wie in Ordnern).
- [ ] **Step 3:** Umsetzen: jeden Vergleich von Zeilen über `.name` und jedes `appendingPathComponent(…name…)` an Zeilen in `Sources/FinderchenUI` durch `key` bzw. `url(in:)` ersetzen. In der Ordneransicht ist `key == name`: keine Verhaltensänderung.
- [ ] **Step 4:** Einmal grün: `HitCommandTests` und die Testklassen der geänderten Dateien (`FileListTests`, `EditingTests`, `RenameTests`, `ClipboardTests`, `DropTests`, `PreviewTests`, `ContextMenuTests`, `BrowserWindowTests`). Commit `refactor: address rows by key`.

### Task 5: Suchen im Fenster

**Files:** Create `Sources/FinderchenUI/{SearchField,BrowserWindowController+Search}.swift`, `Tests/FinderchenUITests/SearchTests.swift`; Modify `PathBar.swift`, `FileListController.swift`, `StatusBar.swift`, `MainMenu.swift`, `ContextMenu.swift`, `BrowserWindowController+Actions.swift`, `DropRules.swift`, `WindowManager.swift`, `Strings.swift`

**Interfaces:**
- Consumes: Task 3 und 4.
- Produces: `final class SearchField: NSSearchField { var onChange: ((String) -> Void)?; var onEnd: (() -> Void)?; var onMoveToList: (() -> Void)? }` als `PathBar.searchField`, mit ⌕ am rechten Ende; `BrowserActions.find(_:)` (⌘F, Menü „Ablage“: „Suchen“) und `BrowserActions.showInFolder(_:)` (Menü „Ablage“, ⌘↑ im Suchmodus bei genau einem Treffer); `ContextMenu.Actions.showInFolder: ((URL, [FileItem]) -> Void)?` (Eintrag nur im Suchmodus bei genau einem Treffer); `FileListController.showsLocation: Bool` (Spalte `location`, „Ort“).

- [ ] **Step 1:** Tests Ablauf: ⌘F zeigt das Feld mit Fokus; „rech“ zeigt nach den Lieferungen nur Treffer, „Ort“ rechts neben „Name“ mit „a › b“ bzw. dem Namen des Startordners, Text der Statusleiste und Fenstertitel; Tippen in der Liste hängt ans Suchfeld an und verlegt den Fokus, die Rücktaste kürzt; ↓ und Return im Feld markieren den ersten Treffer und öffnen nichts; Esc im Feld und in der Liste → Ordnerzeilen mit der Auswahl von vorher, keine Spalte „Ort“, `searchState == nil`.
- [ ] **Step 2:** Tests Ende: Ordnerwechsel über Seitenleiste, Pfadleiste und ⌘↑ ohne markierten Treffer beendet die Suche; Doppelklick auf einen Ordner-Treffer öffnet ihn, danach führt ⌘[ zum Startordner ohne Suche; Schließen des Fensters stoppt Suchlauf und Beobachter (`liveScansForTests`, `liveWatchersForTests` auf 0); zwei Fenster suchen unabhängig, das Ende des einen lässt das andere weiterlaufen.
- [ ] **Step 3:** Tests Befehle: Einfügen, ⌥⌘V und Neuer Ordner sind im Suchmodus aus (Menüprüfung, Tastendruck geht an die aufgezeichnete `beep`-Naht); Ablegen auf freie Fläche nimmt nichts an, auf einen Ordner-Treffer legt es in diesen Ordner; „Im Ordner zeigen“ im Kontextmenü nur bei genau einem Treffer, öffnet dessen Ordner, markiert ihn und beendet die Suche, ⌘↑ ebenso; ein Kopfklick sortiert die Treffer, die gemerkte Sortierung des Startordners bleibt; „Ort“ sortiert nach `location`.
- [ ] **Step 4:** Tests Texte der Statusleiste, je Phase einer: sucht (mit gelesenen Ordnern), fertig mit Zahl, keiner gefunden, bei 100.000 angehalten (über `searchLimit` im Test), nicht lesbare Ordner, Startordner fehlt. Jeder Text stimmt im Fall, den er beschreibt.
- [ ] **Step 5:** Test `testAHangingFolderNeverBlocks`: `Services.folderReader` hält in einem Ordner; weiteres Tippen ist im selben Durchlauf verarbeitet, Esc beendet sofort; nach dem Freigeben ändert sich keine Zeile mehr. Mit Fehlerbeleg. Dazu ⇧⌘. im Suchmodus sucht neu (versteckter Treffer erscheint).
- [ ] **Step 6:** Kein Ton: Die Tests laufen mit `SoundGuard`. Testklassen `SearchTests`, `ContextMenuTests`, `AppMenuTests` einmal grün. Commit `feat: search in subfolders`.

### Task 6: ZIP lesen und schreiben

**Files:** Create `Sources/FinderchenKit/{ZipFormat,ZipDirectory,ZipWriter,ZipData}.swift`, `Tests/FinderchenKitTests/{ZipRoundTripTests,ZipReadTests,ZipHelpers}.swift`

**Interfaces:**
- Consumes: `OperationControl`, `Cancelled`.
- Produces: `struct ZipEntry: Equatable, Sendable { enum Kind: Sendable { case file, folder, link }; var path: String; var rawName: [UInt8]; var kind: Kind; var mode: UInt16?; var modified: Date; var method: UInt16; var flags: UInt16; var crc: UInt32; var compressedSize: UInt64; var size: UInt64; var localHeaderOffset: UInt64; var isEncrypted: Bool { get } }` (`path` dekodiert, mit „/“ getrennt, ohne „/“ am Ende; `isEncrypted` bei Bit 0 oder 6).
- Produces: `struct ZipDirectory: Sendable { let entries: [ZipEntry]; static func read(fd: Int32, size: UInt64, maxEntries: Int = 1_000_000, maxDirectorySize: UInt64 = 256 << 20) throws -> ZipDirectory }`, `enum ZipDamage: Error, Equatable, Sendable { case noDirectory, truncated, badHeader, badData, tooManyEntries }`, `enum ZipWriteError: Error, Equatable, Sendable` (`notSeekable, badName, sourceUnreadable(Int32), sourceChanged, archiveUnwritable(Int32), finished`; die Quellenfehler lassen das Archiv, wie es vor dem Eintrag war).
- Produces: `final class ZipWriter { init(fd: Int32, control: OperationControl, onBytes: @escaping (Int64) -> Void, zip64Threshold: UInt64 = 0xFFFF_0000); func addFolder(_ path: String, modified: Date, mode: UInt16) throws; func addLink(_ path: String, target: String, modified: Date, mode: UInt16) throws; func addFile(_ path: String, from source: Int32, size: UInt64, modified: Date, mode: UInt16) throws; func finish() throws }`. Namen werden NFC, Kennzeichen bei Nicht-ASCII; Dateien DEFLATE, leere Dateien und Links gespeichert; Größen werden durch Zurückspringen im eigenen Archiv nachgetragen, ohne Datenbeschreibung; ZIP64 ab `zip64Threshold` und ab 65.535 Einträgen.
- Produces: `enum ZipData { static func extract(_ entry: ZipEntry, from archive: Int32, to output: Int32, control: OperationControl, onBytes: (Int64) -> Void) throws }`: prüft den lokalen Kopf gegen das Verzeichnis, schreibt nie mehr als `entry.size` Bytes, prüft die CRC; Fehler sind `ZipDamage.badData`.

- [ ] **Step 1:** `ZipHelpers`: Baum wie in den Tatsachen (NFC- und NFD-Umlaut, Emoji, „-rf.txt“, Zeilenumbruch, 250-Byte-Name, leerer Ordner, Link auf Datei, Link auf Ordner, hängender und absoluter Link, Rechte `0751` und `0440`, Datum 1.1.2001, eigenes erweitertes Attribut, `.DS_Store`) und ein Aufruf der Systemwerkzeuge mit Ausgabe und Exitcode.
- [ ] **Step 2:** Review Focus 3, `ZipRoundTripTests`: Packen mit `ZipWriter` → `unzip -t` ohne Fehler; `zipinfo -v` zeigt Bit 11 bei Nicht-ASCII-Namen und NFC-Bytes; `ditto -x -k` ergibt dieselben Namen (NFC), Inhalte, Links als Links mit demselben Text, Rechte, Dateidaten und den leeren Ordner; kein Eintrag beginnt mit `._` oder `__MACOSX`. (Das Weglassen von `.DS_Store` und Attributen ist Sache von Task 8.)
- [ ] **Step 3:** `ZipReadTests`: Archive von `ditto -c -k --sequesterRsrc --keepParent`, `zip -r -y` und `zip -r -y -fz` (ZIP64) desselben Baums → `ZipDirectory.read` nennt dieselben Pfade, Arten, Größen und Linktexte, `ZipData.extract` dieselben Bytes; ein Name `M\x81ller.txt` ohne Kennzeichen wird „Müller.txt“, gültige UTF-8-Bytes ohne Kennzeichen bleiben byte-gleich (NFD bleibt NFD); Datum aus `0x5455` als UTC, ohne es aus der DOS-Zeit als Ortszeit.
- [ ] **Step 4:** Tests Schäden: abgeschnitten → `.noDirectory`; Verzeichnis zeigt über das Ende → `.truncated`; lokaler Name anders als im Verzeichnis → `.badHeader`; gekipptes Datenbyte → `.badData`; ein Eintrag, der mehr als `size` Bytes entpackt (Zip-Bombe), hört nach `size + 1` Bytes auf → `.badData`.
- [ ] **Step 5:** Tests ZIP64: `zip64Threshold: 1024` mit 3-KB-Datei und ein Archiv mit 65.536 leeren Einträgen → `unzip -t` in Ordnung, eigener Leser liest Größen und Zahl. `testOver4GB`, nur mit `FINDERCHEN_LARGE_TESTS=1`, in diesem Task einmal und allein (`--filter`): 5-GB-Datei, dünn besetzt (`ftruncate`), → `unzip -t` in Ordnung, Leser meldet 5.368.709.120 Bytes.
- [ ] **Step 6:** Tests Pause und Abbruch über einen Test-Haken zwischen zwei 1-MB-Stücken: nach `pause()` keine Bytes mehr, solange pausiert (mit Fehlerbeleg), nach `resume()` fertig; `cancel()` → `Cancelled`.
- [ ] **Step 7:** Umsetzen. `compression_stream` mit `COMPRESSION_ZLIB` (rohes DEFLATE), `crc32` aus `import zlib`; Stücke zu 1 MB, `control.checkpoint()` je Stück. Testklassen einmal grün (ohne `testOver4GB`). Commit `feat: read and write zip archives`.

### Task 7: Sicher entpacken

**Files:** Create `Sources/FinderchenKit/{ArchivePlan,ArchiveExtractor}.swift`, `Tests/FinderchenKitTests/{ArchivePlanTests,ArchiveExtractorTests,HostileArchives}.swift`

**Interfaces:**
- Consumes: `ZipDirectory`, `ZipEntry`, `ZipData`.
- Produces: `public struct ArchiveRefusal: Equatable, Sendable { public enum Reason: Error, Equatable, Sendable { case encrypted, unsupportedMethod, damaged, unsafeName(String), throughLink(String), sameName(String, String), fileAndFolder(String), empty, nameTooLong(String), nameNotStorable(String), needsSpace(Int64, free: Int64), linkNotStorable(String), tooManyEntries, attributeName(String) }; public var archive: URL; public var reason: Reason }`.
- Produces: `struct ArchivePlan: Sendable { struct Item: Sendable { var components: ArraySlice<String>; var entry: ZipEntry? }; var items: [Item]; var topLevel: [String]; var totalBytes: Int64; static func make(_ directory: ZipDirectory, free: Int64?, control: OperationControl? = nil) throws -> ArchivePlan }` wirft `ArchiveRefusal.Reason`. Ordner, die nur aus Pfaden folgen, bekommen ein `Item` ohne `entry`; `__MACOSX/` fehlt.
- Produces: `struct ArchiveExtractor { init(control: OperationControl, onBytes: @escaping (Int64) -> Void, afterItem: (@Sendable () -> Void)? = nil); func extract(_ plan: ArchivePlan, archive: Int32, into folder: Int32, quarantine: Data?) throws }`. `folder` ist der Deskriptor unseres frischen, leeren vorläufigen Ordners. `afterItem` ist ein Test-Haken.

- [ ] **Step 1:** `HostileArchives` baut Archive Byte für Byte (ohne fremde Werkzeuge), damit jeder Fall genau so im Archiv steht.
- [ ] **Step 2:** Review Focus 1, `ArchivePlanTests`, je ein Archiv → erwarteter Grund: `../x`, `a/../../x`, `./x`, `/abs/x`, `a//b`, NUL im Namen → `.unsafeName` mit dem Eintrag; Link `l` und Datei `l/x` (in beiden Reihenfolgen) und Link `l` auf einen absoluten Ordner mit `l/x` → `.throughLink`; `d.txt` doppelt, `A.txt`/`a.txt`, NFC/NFD desselben Namens → `.sameName`; Datei `x` und `x/y` → `.fileAndFolder`; Bit 0 → `.encrypted`; Verfahren 12 → `.unsupportedMethod`; nur `__MACOSX/…` oder gar nichts → `.empty`; Summe der Größen über `free` → `.needsSpace`. Ein Backslash ist ein gewöhnliches Zeichen. `topLevel`: `Ordner/a`, `Ordner/b` und `__MACOSX/Ordner/._a` → `["Ordner"]`; `a.txt`, `b.txt` → beide.
- [ ] **Step 3:** `ArchiveExtractorTests`: Ein einzelner absoluter Link-Eintrag wird als Link angelegt; Datum und Rechte seines Ziels außerhalb bleiben unverändert (Metadaten mit `AT_SYMLINK_NOFOLLOW`). Im Haken nach dem ersten Eintrag wird der vorläufige Ordner umbenannt und an seinem Pfad ein Link auf einen Ordner außerhalb gelegt → dieser Ordner bleibt leer (alles geht über Deskriptoren). Mit Fehlerbeleg. Rechte werden auf `0o777` begrenzt (kein setuid), Ordner behalten `u+rwx`; Daten der Ordner stimmen nach dem Füllen; ein Testwert in `com.apple.quarantine` des Archivs steht danach an jeder Datei und jedem Ordner. Ein Archiv von `ditto -c -k --sequesterRsrc --keepParent` hinterlässt kein `__MACOSX` und keine `._`-Datei. Ein Fehler mitten im Entpacken (CRC) wirft, der Ordner enthält nur, was bis dahin entstand; Aufräumen ist Sache von Task 8.
- [ ] **Step 4:** Umsetzen: `mkdirat` mit `0700`, Dateien mit `openat(…, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY)`, Links mit `symlinkat`, jeder Ordner des Pfads über `openat(…, O_DIRECTORY | O_NOFOLLOW)` relativ zum Eltern-Deskriptor; Rechte und Daten zuletzt, innen vor außen.
- [ ] **Step 5:** Testklassen einmal grün. Commit `feat: check and unpack archives without leaving the target`.

### Task 8: Packen und Entpacken als Aufträge

**Files:** Create `Sources/FinderchenKit/{ArchiveJobs,OperationCenter+Archives}.swift`, `Tests/FinderchenKitTests/{PackJobTests,UnpackJobTests,ArchiveVolumeTests}.swift`; Modify `UndoHistory.swift`, `TransferTypes.swift`, `OperationJobs.swift`

**Interfaces:**
- Consumes: Task 6 und 7, `PartialNames`, `FileMover`, `FileNames.numberedName`, `TreeStamp`, `JobDecider`, Bindung des Zielordners aus R39.
- Produces: `UndoEntry.Action.pack(Int)`, `.unpack(Int)` (Zahl der Quellen bzw. Archive); `OperationOutcome.archiveRefusals: [ArchiveRefusal]`, `notUnpacked: [URL]` (nach Abbruch oder Fehler: Archive, die nicht drankamen), `packedCount: Int` (wie viele der gewählten Objekte im Archiv liegen) und `leftovers: [URL]` (eigenes Vorläufiges, das sich nicht entfernen ließ); `placed` nennt, was abgelegt wurde; `undo` hat je abgelegtes Objekt `.trashCreated`.
- Produces: `extension OperationCenter { public func pack(_ items: [URL], severalName: String, decider: TransferDecider) async -> OperationOutcome; public func unpack(_ archives: [URL], decider: TransferDecider) async -> OperationOutcome }`. Beide vorbereiten sofort (Identitäten, Baum bzw. Verzeichnisse, Platz), laufen dann auf `.queue`, mit `places` = Quellen und Zielordner, Fortschritt über den bestehenden `TransferProgress`.

- [ ] **Step 1:** Tests Packen: eine Datei `a.txt` → „a.zip“ daneben, darin `a.txt`; `x.tar.gz` → „x.tar.zip“; `.config` und eine Datei ohne Endung behalten den ganzen Namen; ein Ordner → „Ordner.zip“ mit `Ordner/…`, ein Ordner „v1.2“ → „v1.2.zip“; drei Objekte → `severalName + ".zip"`, Objekte oben; ein Ordner samt markiertem Kind wird einmal gepackt; `.DS_Store` und erweiterte Attribute fehlen im Archiv; ein Link auf einen Ordner bleibt Link. Eine Datei `0000` fragt `handle`: Überspringen lässt sie weg (`skipped`), Nochmal nach dem Korrigieren der Rechte nimmt sie auf.
- [ ] **Step 2:** Review Focus 2, Tests Namen: „a.zip“ belegt → „a 2.zip“ (so auch `a.pdf` nach `a.txt`); ein Test-Haken legt „a 2.zip“ an, nachdem der Name gewählt ist → „a 3.zip“, beide fremden Dateien unverändert. Entpacken ebenso: „Fotos“ belegt → „Fotos 2“; ein Element `Ordner` mit belegtem „Ordner“ → „Ordner 2“; unterwegs entstandener Name → nächster.
- [ ] **Step 3:** Tests Entpacken: mehrere Elemente → Ordner mit Archivnamen; eine Datei oder ein Ordner → daneben unter eigenem Namen; das Archiv bleibt liegen; drei Archive, eins verschlüsselt, eins beschädigt → zwei Ablehnungen mit Grund in `archiveRefusals`, das dritte entpackt, ein Eintrag im Verlauf; Archiv zwischen Auslösen und Lauf geändert → `.changed`, nichts geschrieben; Zielordner ersetzt → `.targetChanged`.
- [ ] **Step 4:** Tests Abbruch und Reste: Abbruch während Packen und Entpacken (Test-Haken) → kein vorläufiger Name und nichts unter den Zielnamen übrig, Quellen unverändert (mit Fehlerbeleg); ein Fehler mitten im Entpacken räumt den vorläufigen Ordner weg; der vorläufige Ordner eines toten Prozesses verschwindet mit `cleanLeftovers`.
- [ ] **Step 5:** Tests Rückgängig: ⌘Z nach Packen legt das Archiv in den `FakeTrasher`, nach Entpacken den angelegten Ordner bzw. das Element; nach dem Bearbeiten einer entpackten Datei lehnt ⌘Z mit `.changed` ab und rührt nichts an; `undoAction` nennt `.pack(1)` bzw. `.unpack(2)`.
- [ ] **Step 6:** Tests Warteschlange: Ein Packen wartet hinter einem angehaltenen Übertragen über Laufwerke (`isSameVolume: { _, _ in false }`); `isBusy(on:)` gilt für Quell- und Zielordner, solange es wartet oder läuft; Pause hält den Fortschritt an; Fortschritt erreicht die Gesamtbytes.
- [ ] **Step 7:** Mit `FINDERCHEN_DISK_TESTS=1`, in diesem Task einmal: auf einem ExFAT-Image Packen und Entpacken mit belegtem Namen (`FileMover` ohne `RENAME_EXCL`) → „2“-Namen, nichts überschrieben; `hdiutil info` zeigt danach kein eigenes Image.
- [ ] **Step 8:** Umsetzen: Packen schreibt `<partial>` im Zielordner, wählt am Ende den Namen und legt mit `FileMover.moveOwnPartial` ab, bei `.taken` den nächsten; Entpacken legt einen vorläufigen Ordner an, verschiebt bei einem Element dieses hinaus und entfernt den leeren Ordner, sonst benennt es ihn um. Testklassen einmal grün (ohne die Disk-Tests außer Step 7). Commit `feat: pack and unpack jobs`.

### Task 9: Packen und Entpacken im Fenster

**Files:** Create `Sources/FinderchenUI/BrowserWindowController+Archives.swift`, `Tests/FinderchenUITests/ArchiveCommandTests.swift`; Modify `ContextMenu.swift`, `MainMenu.swift`, `OperationDialogs.swift`, `JobView.swift`, `JobEnd.swift`, `SidebarSource.swift`, `Quitter.swift`, `Strings.swift`

**Interfaces:**
- Consumes: `OperationCenter.pack`, `unpack`, `ArchiveRefusal`, `Services.opener`.
- Produces: `JobKind.pack`, `.unpack`; `BrowserActions.packSelection(_:)` und `unpackSelection(_:)` im Menü „Ablage“ ohne Kürzel; `ContextMenu.Actions.pack`, `.unpack: ((URL, [FileItem]) -> Void)?`; `Strings.archiveName` („Archiv“).

- [ ] **Step 1:** Tests Menü, Reihenfolge nach Entwurf (nach „Pfad kopieren“, vor „In den Papierkorb“): Datei → „Als ZIP packen“; ZIP-Datei → beide; drei ZIP-Dateien → beide; ZIP und andere Datei → nur Packen; freie Fläche → keins; ein Ordner „x.zip“ → nur Packen; Suchmodus mit Treffern aus zwei Ordnern → Packen aus.
- [ ] **Step 2:** Tests Ablauf: Packen einer Datei → Archiv daneben, danach markiert, Meldung; mehrere → „Archiv.zip“; ⌘Z legt es in den `FakeTrasher`, die Menütitel heißen je nach Verlauf „Packen … rückgängig“ und „Entpacken … rückgängig“; Entpacken markiert das Abgelegte; ein Doppelklick auf ein ZIP öffnet es weiter mit dem Standardprogramm (aufgezeichneter Opener), ohne zu entpacken.
- [ ] **Step 3:** Tests Ablehnungen: verschlüsseltes Archiv → aufgezeichneter Opener bekommt seine URL, die Statusleiste sagt, dass es mit dem Standardprogramm geöffnet wurde, nichts geschrieben; unbekanntes Verfahren ebenso; beschädigt, unsicherer Name, Pfad durch Link, gleiche Namen, Datei und Ordner, leer, zu wenig Platz → Meldung mit Archiv und Grund, je Grund ein Test des Textes.
- [ ] **Step 4:** Tests Statusleiste, Beenden, Auswerfen: „Packe 3 von 12 · 1,2 von 4,5 GB“ und „Entpacke …“; die Frage beim Beenden nennt Packen bzw. Entpacken; Auswerfen lehnt ab „… wird noch zum Packen benutzt.“ bzw. „zum Entpacken“.
- [ ] **Step 5:** Kein Ton: `ExpectedEffects(self, expecting: [])` in den Ablauf-Tests von Packen, Entpacken und ⌘Z. Testklassen `ArchiveCommandTests`, `ContextMenuTests`, `JobViewTests`, `OperationDialogTests` einmal grün. Commit `feat: pack and unpack in the window`.

### Task 10: Messung, README, Abnahme

**Files:** Modify `Sources/finderchen-bench/{main,Fixtures}.swift`, `Sources/FinderchenUI/Measuring.swift`, `scripts/measure.sh`, `README.md`, `Tests/FinderchenBenchTests/StatisticsTests.swift`

**Interfaces:**
- Produces: `Fixtures.tree(_ base: URL) -> URL` (10 × 10 × 10 Ordner mit je 100 leeren Dateien, einmal angelegt); `MeasuredBrowser.search(_ text: String) -> (first: Double, finished: Double)?`, `typeInSearch(_ character: String) -> Double`, `idleCPU(seconds: Double) -> Double` (CPU-Zeit des eigenen Prozesses).

- [ ] **Step 1:** Neue Zeilen der Bench, jede zählt für den Exitcode:
  - „Suche, erster Treffer, 100.000 Dateien in 1.111 Ordnern“: vom Text im Feld bis zur ersten Trefferzeile gezeichnet, einschließlich der 0,1 s Wartezeit; Ziel unter 250 ms (gemessen: Suchlauf bis zum ersten Treffer 4 ms).
  - „Suche bis fertig, 100.000 Dateien“, ein Treffer ganz am Ende: Ziel unter 500 ms (gemessen: Suchlauf 180 ms).
  - „Tastendruck im Suchfeld während einer Suche“: Ziel unter 16 ms, wie der Filter.
  - „Leerlauf mit Suchergebnissen, CPU-Zeit in 10 s“: Ziel unter 0,1 s, wie der Leerlauf der App.
  - Nur zur Information: „Packen, 10.000 kleine Dateien“ und „Entpacken, dieselben“ (ditto auf diesem Mac 1,0 s und 2,9 s).
- [ ] **Step 2:** `StatisticsTests` und `MeasuringTests` einmal grün. `scripts/measure.sh` **einmal**, nachdem der Koordinator den Nutzer gefragt hat (Fenster erscheinen). Die Werte gehen ins README, auch verfehlte.
- [ ] **Step 3:** README nach dem Lesen des Codes: „Stand“ und „Das geht jetzt“ mit Suchen und ZIP; Tastenkürzel ⌘F, Esc in der Suche, ⌘↑ im Suchergebnis; „Was finderchen mit Dateien nie tut“ um Packen und Entpacken (vorläufiger Name, nie überschreiben, nie außerhalb des Ziels, ganz oder gar nicht, Ablehnungen); „Bekannte Grenzen“: weggelassene Attribute und `.DS_Store`, Verschlüsselung und andere Verfahren beim Standardprogramm, Lücke der Beobachtung wie bei Zeilen, Netzlaufwerke, 100.000 Treffer; Messwerte mit Bedingungen und Zahl der Dateien; „Tests“: Systemwerkzeuge als Gegenprobe, `FINDERCHEN_LARGE_TESTS=1`. Jeder Satz stimmt mit dem Code. Commit `docs: describe stage 3`.
- [ ] **Step 4:** Handprüfung mit dem Nutzer, vorher ankündigen, nur mit eigens angelegten Wegwerfdateien: ein Archiv von finderchen (Umlaute, Emoji, Ordner, leerer Ordner, Link) per Doppelklick im Archivierungsprogramm öffnen; ein im Finder gepacktes Archiv mit `__MACOSX` entpacken; ein mit Safari geladenes Archiv entpacken und prüfen, dass Gatekeeper ein Programm darin wie gewohnt prüft; ein verschlüsseltes Archiv (öffnet das Standardprogramm); großes Packen auf einem USB-Stick mit Pause, Abbruch, Beenden und Auswerfen mittendrin; Suche im Benutzerordner: Gefühl beim Tippen, Esc, Umbenennen, Papierkorb und ⌘Z auf Treffern, „Im Ordner zeigen“; Suche auf einem USB-Stick und einem Netzlaufwerk, falls vorhanden; VoiceOver liest die Spalte „Ort“.

Merge nach `main` und Installation nach `/Applications` nur nach Rückfrage.
