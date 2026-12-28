# finderchen: ein schlanker, schneller Dateimanager für den Mac

**Wunsch:** Ein einfacher Dateimanager, der sich sofort anfühlt. Der Finder gefällt nicht, Path Finder ist träge geworden und hat viel, was nie gebraucht wird. Im Alltag geht es um Umbenennen, Verschieben, Kopieren und Einfügen, ab und zu Suchen, dazu Favoriten und das Auswerfen von Laufwerken.

**Stand:** Umfang und Bedienung sind an einem klickbaren Mockup abgestimmt. Die Stufen 1 bis 4 sind gebaut (siehe „Reihenfolge“); von Stufe 4 ist nur das Ausschalten von „Im Finder zeigen“ noch nicht gegen den echten Eintrag ausprobiert. Was mit „(Entwurf)“ markiert ist, hat der Entwurf festgelegt und nicht der Nutzer.

## Ziele

- Ordner öffnen, Filtern und Umbenennen ohne spürbare Wartezeit, auch bei 10.000 Dateien.
- Die täglichen Handgriffe gehen komplett mit der Tastatur und komplett mit der Maus.
- finderchen ersetzt den Finder, soweit macOS das zulässt.
- Keine Dateioperation verliert Daten, auch nicht bei Abbruch oder Absturz.

**Nicht-Ziele:** Tabs, zwei Spalten, aufklappbare Ordner, Symbol-, Spalten- und Galerieansicht, Stapel-Umbenennen, Ordner aus Auswahl, Vorschau-Spalte, Inhaltssuche, Tags, Ablagestapel, letzte Dokumente, Cloud- und Serververbindungen, Terminal, Git, Ordnergrößen, Ersatz für Schreibtisch oder Öffnen/Sichern-Dialoge, Verteilung an andere.

**Anti-Ziele:** Funktionen, die im Hintergrund Arbeit machen, ohne dass jemand sie nutzt. Ein Suchindex. Netzwerkcode. Eine Oberfläche, die beim Warten auf ein Laufwerk einfriert.

## Rahmen

- macOS 26 oder neuer, Apple Silicon (Entwurf, wie im Projekt clauder).
- **Öffentliches Repo:** keine echten Pfade, Dateinamen, Favoriten oder Screenshots aus dem Alltag in Code, Tests, Doku oder Commits. Testdaten werden erzeugt.
- Code und Bezeichner Englisch, Oberfläche und Doku Deutsch.
- Keine App-Sandbox: Darin verbietet macOS das Ändern von Standardprogrammen. Hardened Runtime bleibt an.
- finderchen braucht Festplattenvollzugriff und erklärt das beim ersten Start. Damit die Freigabe einen Neubau übersteht, wird mit einer festen Identität signiert (`CODE_SIGN_IDENTITY`), nicht ad hoc. Dafür ist einmalig ein kostenloses „Apple Development“-Zertifikat über Xcode nötig. Ohne Zertifikat baut das Skript ad hoc und weist darauf hin, dass die Freigabe nach jedem Bau neu erteilt werden muss.

## Ansätze

- **A. Swift + AppKit (gewählt).** `NSTableView` recycelt Zeilen und bringt Umbenennen, Drag & Drop, Quick Look und Bedienungshilfen vom System mit. Nachteil: mehr Code als SwiftUI.
- **B. Swift + SwiftUI.** Am wenigsten Code. Nachteil: Entwickler berichten von Rucklern bei langen Listen. Für das Einstellungsfenster in Ordnung.
- **C. Rust + GPUI.** Sehr schnelle Darstellung. Nachteil: noch vor Version 1.0, und viel Mac-Typisches müsste nachgebaut werden.

Messung auf einem M1 Ultra, Cache warm, Median: Der Systemaufruf `getattrlistbulk` braucht für 10.000 Dateien in C und in Swift je 13 ms, `FileManager` mit denselben Angaben 51 ms. Die Sprache ist nicht der Engpass, der Aufruf schon. Sortieren nach Name mit `localizedStandardCompare` kostet bei 10.000 Dateien 38 ms, echte Icons kosten rund 0,05 ms pro Datei.

## Oberfläche

```
┌───────────────┬──────────────────────────────────────────────────────────┐
│ ● ● ●         │ ‹ ›  Macintosh HD › Benutzer › ich › Downloads         ⌕ │
│ Favoriten     ├──────────────────────────────┬──────────┬────────┬───────┤
│  Downloads    │ Name                         │ Geändert▾│  Größe │ Art   │
│  Dokumente    │ 📁 Druckvorlagen             │ Gestern  │      – │ Ordner│
│  coding       │ 📄 Rechnung.pdf              │ Heute    │ 182 KB │ PDF   │
│ Geräte        │ 📄 Foto.jpg                  │ Heute    │ 5,2 MB │ JPEG  │
│  Macintosh HD ├──────────────────────────────┴──────────┴────────┴───────┤
│  Backup     ⏏ │ Filter: rech ✕  4 von 20       Kopiere … ▓▓░ Pause  ✕    │
└───────────────┴──────────────────────────────────────────────────────────┘
```

Kompakte Zeilen (24 pt), Pfadleiste oben in der Titelzeile, Statusleiste unten. Hell und Dunkel folgen dem System, Auswahl in der Akzentfarbe. Keine Werkzeugleiste außer Vor, Zurück und Suche.

- **Mehrere Fenster statt Tabs.** ⌘N öffnet ein Fenster mit dem aktuellen Ordner, ⌘-Doppelklick einen Ordner in einem neuen Fenster. Drag & Drop geht zwischen Fenstern und zu anderen Programmen. Beim Start öffnet finderchen ein Fenster im Ordner für neue Fenster (Standard: Downloads; gibt es ihn nicht, der Benutzerordner), mit Größe, Lage und Seitenleistenbreite des zuletzt benutzten Fensters. Ohne Fenster öffnen ⌘N und ein Klick auf das Dock-Symbol ebenfalls dort.
- **Pfadleiste:** Ein Klick auf ein Segment öffnet es, Dateien lassen sich darauf ablegen. ⌘L oder ein Klick auf die freie Fläche macht daraus ein Textfeld. Es versteht `~`; ein Pfad zu einer Datei öffnet ihren Ordner und markiert sie. Ist das Fenster zu schmal, verschwinden zuerst die mittleren Segmente.
- **Favoriten:** Ordner hineinziehen, umsortieren, per Kontextmenü entfernen. Anfangs Downloads, Dokumente und Programme. Ein Favorit, dessen Ziel fehlt, erscheint ausgegraut.
- **Geräte:** alle eingehängten Laufwerke, Images und Netzlaufwerke, die auch der Finder zeigt. Auswerfen per Symbol oder ⌘E. Fenster auf diesem Laufwerk wechseln vorher in den Benutzerordner. Klappt es nicht, nennt die Meldung das blockierende Programm, sofern macOS es verrät. Hat ein Gerät mehrere Volumes, werden alle ausgeworfen, und die Meldung sagt das.
- **Namen:** Systemordner erscheinen übersetzt wie im Finder („Programme“, „Benutzer:innen“). Programme und andere Pakete verhalten sich wie Dateien und stehen zwischen ihnen. Als Größe zeigen sie „–“, beim Sortieren nach Größe stehen sie nach Namen hinter den Dateien. „Paketinhalt zeigen“ im Kontextmenü öffnet sie wie einen Ordner (Entwurf). Versteckte Dateien schaltet ⇧⌘. für alle Fenster um.

## Verhalten

### Sortieren (vom Nutzer entschieden)

- Ein Klick auf einen Spaltenkopf sortiert, ein zweiter dreht um. Die Sortierung gilt **nur für diesen Ordner und bleibt gemerkt**.
- **Ordner stehen immer oben** und sind untereinander nach demselben Merkmal sortiert. Ordner haben keine Größe; bei „Größe“ stehen sie nach Namen.
- Ohne eigene Einstellung gilt Name aufsteigend, für Downloads Änderungsdatum, neueste zuerst.
- Gemerkt wird nach Pfad. Wird ein Ordner in finderchen umbenannt oder verschoben, zieht die Einstellung mit (Entwurf).

### Filtern und Suchen

- **Lostippen filtert** den aktuellen Ordner nach Namensteil, ohne Groß/Klein und Akzente zu unterscheiden. Treffer sind hervorgehoben, der erste ist markiert. Rücktaste kürzt, Esc löscht, ein Ordnerwechsel auch.
- **⌘F sucht** Namen im aktuellen Ordner und allen Unterordnern, direkt auf der Platte. Treffer erscheinen laufend, mit zusätzlicher Spalte „Ort“. Sie verhalten sich wie normale Zeilen; „Im Ordner zeigen“ springt hin. Symbolischen Links und fremden Laufwerken folgt die Suche nicht, versteckte Dateien nur, wenn sie eingeblendet sind. Esc beendet sie.

### Tastatur und Maus

| Eingabe | Wirkung |
|---|---|
| ⇧⌘R | Umbenennen; markiert ist der Name ohne Endung (bei Ordnern ganz) |
| Tab / ⇧Tab beim Umbenennen | übernehmen und nächste / vorige Zeile umbenennen, in der Reihenfolge vor dem Umbenennen |
| Enter, Doppelklick, ⌘↓ | Öffnen |
| ⌘↑ | übergeordneter Ordner, der verlassene ist dort markiert; in einer Suche mit genau einem markierten Treffer dessen Ordner |
| ⌘[ / ⌘] | Zurück / Vor, mit alter Auswahl und Scrollposition |
| Leertaste | Quick Look. Während man einen Filter tippt, ein Leerzeichen; nach einer Pfeiltaste wieder Quick Look |
| ⌘C, ⌘X, ⌘V | Kopieren, Ausschneiden, Einfügen |
| ⌥⌘V | Kopiertes hierher verschieben |
| ⌘⌫ | In den Papierkorb, ohne Rückfrage |
| ⌘Z | Rückgängig |
| ⇧⌘N | Neuer Ordner, Name gleich im Bearbeiten |
| ⇧⌘C, ⌥⌘C | Pfad kopieren; im Menü steht ⇧⌘C, ⌥⌘C ist das Kürzel des Finders |
| ⌘R | Ordner neu laden; in einer Suche: neu suchen |
| ⌘F | Suchen im Ordner und allen Unterordnern |
| Esc in der Suche | Suche beenden, der Ordner erscheint mit der Auswahl von vorher |

- Einfügen liest auch Dateien, die im Finder oder anderen Programmen kopiert wurden, und umgekehrt. Ausgeschnittenes erscheint blass und bleibt liegen, bis es eingefügt ist.
- Ziehen verschiebt auf demselben Laufwerk und kopiert auf ein anderes; ⌥ erzwingt Kopieren, ⌘ Verschieben.
- Einfügen in denselben Ordner erzeugt „Name Kopie“, „Name Kopie 2“.
- Gibt es den neuen Namen schon, bleibt das Feld offen und sagt es. Eine geänderte Endung wird ohne Rückfrage übernommen (Entwurf; ⌘Z hilft).
- Kontextmenü: Öffnen, Öffnen mit (mit ⇧ Immer öffnen mit; beides nicht bei Ordnern und Programmen), bei Paketen Paketinhalt zeigen, in einer Suche Im Ordner zeigen, Vorschau, Umbenennen, Kopieren, Ausschneiden, Einfügen, Pfad kopieren, Als ZIP packen, bei ZIP-Archiven dazu Entpacken, In den Papierkorb, Neuer Ordner.

### „Öffnen mit“ und Standardprogramm (vom Nutzer gewünscht)

Viele Dateitypen öffnen sich mit dem falschen Programm, und in Path Finder bleibt die Änderung nie hängen.

- „Öffnen mit“ listet die passenden Programme, das aktuelle Standardprogramm zuerst, dazu „Anderes Programm…“.
- **Mit gedrückter Umschalttaste wird daraus „Immer öffnen mit“**, sichtbar schon im offenen Menü. Die Wahl macht das Programm zum **Standard für alle Dateien dieses Typs**, nicht nur für diese eine, und öffnet dann die Datei. Erst wird umgestellt, dann geöffnet, auch nach „Behalten“: Öffnete sich das Programm zuerst, läge sein Fenster womöglich über der Frage von macOS.
- Seit macOS 26.4 fragt das System bei jeder solchen Änderung nach („Verwenden“ oder „Behalten“). Abschalten lässt sich das nicht. Chromium dokumentiert, dass der Dialog hinter Fenstern landen kann; dann wird die Änderung nie bestätigt. Das ist eine plausible, aber nicht nachgewiesene Ursache für das Verhalten von Path Finder; auch eine Ausnahme an der einzelnen Datei oder mehrere Typen für dieselbe Endung kommen infrage. finderchen holt den Dialog nicht selbst nach vorn: Im Versuch mit macOS 27.2 kam er von selbst vor das Fenster der aufrufenden App. Solange finderchen auf macOS wartet, sagt das die Statusleiste. Quelle: scriptingosx.com, „macOS 26.4 brings more default app confirmation prompts“.
- Danach **prüft finderchen nach**, welches Programm nun eingetragen ist, und meldet es: „.pdf-Dateien öffnen jetzt mit ‚Vorschau‘.“ oder „Unverändert: .pdf-Dateien öffnen weiter mit ‚…‘.“. War das Programm schon der Standard, wird macOS nicht gefragt.
- Eine Ausnahme, die nur an der angeklickten Datei hängt (`com.apple.LaunchServices.OpenWith`), wird entfernt, wenn das Programm danach der Standard ist, sonst würde sie ihn überstimmen. Gelingt das nicht, nennt die Meldung die Datei.
- Bei mehreren Dateitypen in der Auswahl gilt die Wahl für jeden Typ, auch für einen, den das gewählte Programm nicht nennt (über „Anderes Programm…“), denn macOS nimmt das an; die Liste selbst zeigt nur Programme, die alle öffnen können. macOS fragt je Typ, und „Behalten“ bei einem hält die anderen nicht auf.
- Auch für Endungen, die kein Programm angemeldet hat, nimmt macOS einen Standard an. Ohne Endung bleibt „Immer öffnen mit“ ausgegraut: Es würde sonst alle unbekannten Dateien umstellen.

### Dateioperationen

- **Warteschlange:** Kopieren, Verschieben über Laufwerke, Packen und Entpacken laufen nacheinander im Hintergrund, eine Schlange für alle Fenster. Die Statusleiste zeigt Fortschritt, Pause und Abbrechen; ein Klick listet die wartenden Aufträge. Umbenennen, Papierkorb und Verschieben auf demselben Laufwerk gehen sofort.
- **Konflikte:** Der Dialog zeigt beide Dateien mit Datum und Größe und bietet Beide behalten (Vorgabe), Ersetzen, Überspringen und Abbrechen, dazu „Für alle weiteren übernehmen“. Bei zwei Ordnern kommt „Zusammenführen“ dazu. Abgefragt wird vor dem Start des Auftrags. Taucht ein Konflikt erst unterwegs auf, hält der Auftrag an und fragt.
- **Keine halben Dateien:** Kopiert wird unter einem vorläufigen Namen im Zielordner, umbenannt erst am Ende, ohne je etwas stillschweigend zu überschreiben. Abbruch und Fehler räumen das Vorläufige weg; Reste eines Absturzes erkennt finderchen am Namen und räumt sie beim nächsten Öffnen des Ordners weg, wenn kein laufender Auftrag sie benutzt.
- **Verschieben über Laufwerke** löscht das Original erst, wenn die Kopie vollständig ist.
- **Ersetzen** legt die alte Datei in den Papierkorb. Hat das Laufwerk keinen, fragt finderchen, bevor endgültig gelöscht wird. Dasselbe gilt für ⌘⌫.
- **Papierkorb ohne Rechte:** Weist der Papierkorb ein Objekt ab, weil dir die Rechte fehlen, bittet finderchen ohne eigene Rückfrage den Finder per Apple Event (aus Datei-URLs gebaut, nie als Skripttext), alle abgewiesenen Objekte des Auftrags auf einmal in den Papierkorb zu legen; die Freigabe per Touch ID oder Passwort fragt der Finder ab. Vorher prüft finderchen, ob jedes Objekt noch dasselbe ist, danach, ob es seinen Platz verlassen hat, und sagt je Objekt, was stimmt. Für diese Objekte gibt es kein ⌘Z. Das gilt nur für „In den Papierkorb“, nicht für endgültiges Löschen, Ersetzen, Rückgängig, gesperrte Objekte und nicht beim Beenden. Einen eigenen Weg mit der Freigabe des Systems gibt es nicht: Er bräuchte Apples Berechtigung für privilegierte Dateioperationen.
- **Auf demselben APFS-Laufwerk** wird geklont, also ohne Wartezeit und Platzverbrauch. Datum, Rechte und erweiterte Attribute bleiben erhalten.
- **Rückgängig** gilt für Umbenennen, Verschieben, Kopieren, Papierkorb, neuen Ordner, Packen und Entpacken, für alle Fenster gemeinsam, bis zum Beenden. Kopien wandern dabei in den Papierkorb. Wurde etwas inzwischen verändert oder ist der Platz belegt, bricht finderchen ab und sagt warum, statt zu überschreiben.
- **Fehler** nennen Datei und Grund. Ein Fehler bei einer Datei hält den Auftrag an: Überspringen, Nochmal, Abbrechen.
- **Beenden** mit laufendem Auftrag fragt nach.
- **ZIP:** Packen legt das Archiv daneben („Name.zip“, bei mehreren „Archiv.zip“), ohne Mac-Zusatzordner `__MACOSX`. Entpacken legt einen Ordner mit dem Archivnamen an; enthält das Archiv nur ein Element, landet dieses direkt daneben. Nichts darf außerhalb des Ziels landen. Beschädigte und unsichere Archive lehnt finderchen als Ganzes ab und nennt den Grund. Verschlüsselte Archive und solche mit einem anderen Packverfahren als „gespeichert“ und DEFLATE öffnet das Standardprogramm. Ein Doppelklick auf ein ZIP öffnet es wie bisher mit dem Standardprogramm.

### Aktuell bleiben

Änderungen von außen erscheinen von selbst, spätestens nach einer halben Sekunde. Auf Netzlaufwerken gilt das nur für Änderungen von diesem Mac, weil macOS fremde dort nicht meldet. Statt regelmäßig nachzufragen, liest finderchen solche Ordner neu, wenn das Fenster nach vorn kommt; ⌘R lädt jeden Ordner von Hand neu (Entwurf). Auswahl, Scrollposition und ein gerade offenes Umbenennen bleiben dabei erhalten. Ist der angezeigte Ordner weg, wechselt das Fenster zum nächsten vorhandenen darüber.

Cloud-Ordner wie Google Drive sind für finderchen normale Ordner. Anzeigen, Sortieren, Filtern und Suchen lesen nur Namen und Angaben, nie Dateiinhalte; eine nur online liegende Datei wird also erst durch Öffnen, Vorschau oder Kopieren geladen. Eine eigene Kennzeichnung gibt es nicht (Entwurf).

### Finder ersetzen

- Ein Schalter in den Einstellungen lässt „Im Finder zeigen“ in anderen Programmen zu finderchen führen (globale Einstellung `NSFileViewer`). Ein zweiter Klick stellt den Finder wieder her, nicht einen früher eingetragenen anderen Dateimanager; geändert wird dabei nur, was auf finderchen zeigt. Neu gestartete Programme halten sich sofort daran, laufende vielleicht erst nach ihrem Neustart, das sagt die App. Umschalten kann nur ein finderchen im Ordner „Programme“. Das Einschalten ist gegen den echten Eintrag von Hand ausprobiert, das Ausschalten noch nicht.
- Ordner, die ein Programm oder das Dock direkt öffnet, bleiben beim Finder: macOS 27.2 schützt den Typ `public.folder` und lehnt jedes andere Programm dafür ohne Rückfrage ab. finderchen meldet den Typ trotzdem als Dokumenttyp an, damit „Öffnen mit“ und das Ablegen von Ordnern auf dem Symbol gehen.
- „Im Finder zeigen“ aus anderen Programmen holt ein Fenster nach vorn, das den Ordner schon zeigt, sonst öffnet es ein neues, und markiert die Datei. Wird statt einer Datei ein Ordner genannt, wird er geöffnet, nicht in seinem übergeordneten Ordner markiert: „Ordner öffnen“ und „Ordner zeigen“ kommen gleich an. Nennt ein Programm nur den Ordner, in dem es etwas zeigen will, und keine Datei, kommt der Ordner nicht an; finderchen kommt nur nach vorn.
- Schreibtisch, Öffnen/Sichern-Dialoge und Programme, die ausdrücklich den Finder ansprechen, bleiben beim Finder.

### Einstellungen

Wenige: „Im Finder zeigen“ mit finderchen, versteckte Dateien, Ordner für neue Fenster (Standard Downloads), in einem kleinen Fenster (⌘,); alles gilt sofort. Favoriten, Sortierungen und Fenster liegen nur lokal unter `~/Library/Application Support/finderchen/`.

## Geschwindigkeit

Gemessen auf dem M1 Ultra, Release-Build, Cache warm (Entwurf):

| Vorgang | Ziel |
|---|---|
| Ordner mit 700 Dateien, Klick bis sichtbar | unter 50 ms |
| Ordner mit 10.000 Dateien | unter 100 ms |
| Tastendruck im Filter bei 10.000 Dateien | unter 16 ms |
| Scrollen bei 100.000 Dateien | ohne Aussetzer |
| Start bis zum benutzbaren Fenster | unter 500 ms |
| Leerlauf | keine messbare CPU-Last |
| Suche bis zum ersten Treffer, 100.000 Dateien in 1.111 Ordnern | unter 250 ms |
| Suche bis fertig, 100.000 Dateien | unter 500 ms |
| Tastendruck im Suchfeld während einer Suche | unter 16 ms |
| Leerlauf mit Suchergebnissen, CPU-Zeit in 10 s | unter 0,1 s |

Regeln dafür: kein Dateizugriff auf dem Hauptthread, Lesen mit `getattrlistbulk`, Icons nach Dateityp aus dem Cache und echte Icons nur für sichtbare Zeilen, vorberechnete Sortierschlüssel. Antwortet ein Laufwerk nicht, bleibt das Fenster bedienbar und zeigt nach einer Sekunde „Lädt…“. Die Ziele prüft ein Messskript, nicht das Gefühl.

## Aufbau

- **FinderchenKit** (Swift-Paket ohne Oberfläche): Ordner lesen, beobachten, sortieren, filtern, suchen, Dateioperationen mit Warteschlange und Rückgängig, ZIP, Laufwerke, Standardprogramme, Einstellungen.
- **finderchen** (App): Fenster, Liste, Seitenleiste, Dialoge, Menüs. Xcode-Projekt aus `project.yml` mit XcodeGen, Bundle-ID `net.erchen.finderchen`. Keine fremden Pakete.

**Tests:** FinderchenKit mit echten temporären Ordnern, vor allem Abbruch, Konflikte, volle Platte, Laufwerkswechsel (kleines Disk-Image), Rückgängig nach fremden Änderungen und Namen mit Umlauten in beiden Unicode-Formen. Kein Test ändert Standardprogramme oder den Papierkorb des Nutzers; diese Teile liegen hinter Schnittstellen und werden einmal von Hand geprüft.

## Reihenfolge

Jede Stufe ist für sich benutzbar:

1. **Ansehen:** Fenster, Liste, Seitenleiste mit Auswerfen, Pfadleiste, Sortieren, Filtern, Öffnen, Quick Look, Beobachten.
2. **Arbeiten:** Umbenennen, Kopieren, Verschieben, Einfügen, Drag & Drop, Papierkorb, Konflikte, Warteschlange, Rückgängig.
3. **Finden und Packen:** Suche mit Unterordnern, ZIP.
4. **Einbinden:** „Immer öffnen mit“, „Im Finder zeigen“ mit finderchen, Einstellungen.

**Zwei Annahmen** wurden am Anfang von Stufe 4 mit Wegwerf-Apps unter macOS 27.2 geprüft, nach Rückfrage beim Nutzer; der alte Zustand ist wiederhergestellt. „Im Finder zeigen“ mit einer Datei kommt bei einer eigenen App, die als `NSFileViewer` eingetragen ist, als gewöhnliches „Dokument öffnen“ mit den Dateien an, ohne Hinweis, dass „zeigen“ gemeint war; nennt das Programm nur einen Ordner, wird die App bloß erneut geöffnet, ohne den Ordner. Das Setzen eines Standardprogramms klappt: macOS fragte jedes Mal, bei „Verwenden“ gilt das neue Programm sofort, bei „Behalten“ bleibt das alte. Mit der installierten, signierten App zeigte sich später, dass macOS für Ordner (`public.folder`) keine andere App annimmt: `setDefaultApplication` wird sofort und ohne Frage abgelehnt, weil der Typ geschützt ist, und das ältere `LSSetDefaultRoleHandlerForContentType` ändert ebenfalls nichts (Fehler -50). Nach Absprache mit dem Nutzer stellt der Schalter deshalb nur „Im Finder zeigen“ um. Nicht geprüft ist, ob schon laufende Programme einem neuen `NSFileViewer` folgen.

## Dem Umsetzer überlassen

Klassenschnitt, genaue Abstände und Symbole, Texte der Meldungen, Dateiformat der Einstellungen, ZIP (gebaut als eigener Leser und Schreiber auf Compression und libz), Verfahren zum Beobachten von Ordnern.
