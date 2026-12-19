# finderchen

Ein kleiner, schneller Dateimanager für den Mac, gebaut mit Swift und AppKit.

finderchen ist ein privates Projekt. Es gibt keinen Support und keine Zusagen, und es ist nicht für die Verteilung an andere gedacht. Es läuft nur auf Apple Silicon mit macOS 26 oder neuer.

## Was es ist und was nicht

Ziel ist ein Dateimanager, der sich sofort anfühlt: Ordner öffnen, filtern, umbenennen, kopieren und verschieben ohne spürbare Wartezeit, auch bei Ordnern mit 10.000 Dateien. Mehrere Fenster statt Tabs, Pfadleiste oben, Seitenleiste mit Favoriten und Laufwerken, 24-Punkt-Zeilen.

Nicht gedacht sind Tabs, Spalten- und Symbolansicht, Inhaltssuche, ein Suchindex und alles, was im Hintergrund Arbeit macht, ohne dass jemand es braucht.

## Stand

Stufe 1 (ansehen) und Stufe 2 (Dateien ändern) sind gebaut, durch Tests geprüft und in den Hauptfunktionen von Hand ausprobiert. Von Hand noch nicht ausprobiert sind das Empfangen aus Mail und Fotos, Laufwerke ohne Papierkorb und das Abmelden, während die Frage beim Beenden offen ist. Die gemessene Geschwindigkeit steht unten; zwei Ziele sind im letzten Lauf verfehlt.

Das geht jetzt:

- Ordner in mehreren Fenstern ansehen. Beim Start öffnet ein Fenster im Ordner „Downloads“ (gibt es ihn nicht, im Benutzerordner), so groß und an der Stelle des zuletzt benutzten Fensters; ohne Fenster öffnen ⌘N und das Dock-Symbol ebenfalls dort
- Seitenleiste mit Favoriten (Ordner hineinziehen, umsortieren, entfernen) und eingehängten Laufwerken, Auswerfen per Symbol oder Tastenkürzel
- Pfadleiste mit Klick auf ein Segment, oder Pfad eintippen
- Sortieren per Klick auf den Spaltenkopf, gemerkt je Ordner
- Lostippen filtert den Ordner
- Öffnen mit dem Standardprogramm, Quick Look, Kontextmenü
- Änderungen von außen erscheinen von selbst
- Hinweis auf den Festplattenvollzugriff beim ersten Start
- Umbenennen in der Liste: Das Feld liegt über der Zeile, markiert ist der Name ohne Endung. Tab und ⇧Tab gehen zur nächsten und zur vorigen Zeile. Gibt es den Namen schon, bleibt das Feld offen und sagt es. Ein „/“ im Namen gilt wie im Finder, ein „:“ wird abgelehnt.
- Neuer Ordner mit dem Namen gleich im Bearbeiten. Versteckt der Filter den neuen Ordner, öffnet sich kein Feld; der Ordner wird markiert, sobald er zu sehen ist.
- Kopieren, Ausschneiden und Einfügen, auch zum und vom Finder und anderen Programmen. Ausgeschnittenes erscheint blass und bleibt liegen, bis es eingefügt ist. Einfügen im selben Ordner macht „Name Kopie“, ⌥⌘V verschiebt das Kopierte hierher.
- Ziehen zwischen Fenstern, in die Pfadleiste, auf Favoriten und Geräte, in andere Programme (auch in eine Mail), aus anderen Programmen und auf den Papierkorb im Dock. Auf demselben Laufwerk wird verschoben, auf ein anderes kopiert; ⌥ erzwingt Kopieren, ⌘ Verschieben. Zwischen zwei Favoriten legt das Ablegen einen Favoriten an.
- In den Papierkorb ohne Rückfrage; hat ein Laufwerk keinen, fragt finderchen vor dem endgültigen Löschen. Gesperrtes entsperrt finderchen dafür nie.
- Rückgängig (⌘Z) für Umbenennen, Verschieben, Kopieren, Papierkorb und neuen Ordner, für alle Fenster gemeinsam, bis zum Beenden. Kopien wandern dabei in den Papierkorb. Wird ein Schritt zweimal aus demselben Grund abgelehnt, ohne dass etwas zurückgenommen wurde, gibt ⌘Z ihn auf, sagt das und macht beim nächsten Mal mit dem davor weiter.
- Kopieren und Verschieben über Laufwerke laufen als Aufträge im Hintergrund, nacheinander, eine Schlange für alle Fenster. Die Statusleiste zeigt Fortschritt, Pause und Abbrechen. Kopieren auf demselben APFS-Laufwerk klont und startet sofort.
- Bei einem Namenskonflikt fragt ein Dialog: beide behalten (der neue heißt „Name 2“), ersetzen, überspringen oder abbrechen, bei zwei Ordnern auch zusammenführen. „Für alle weiteren“ gilt je Art: Dateien, Ordner, gemischt.
- Beenden mit laufendem Auftrag fragt nach; vorgewählt ist „Weiter kopieren“, solange nur kopiert wird, sonst „Weitermachen“. „Abbrechen und beenden“ legt vorher noch ab, was schon von anderen Programmen angekommen ist.
- Ein Laufwerk, das ein Auftrag noch benutzt, wird nicht ausgeworfen; die Meldung sagt, wofür es benutzt wird („zum Kopieren“, „zum Verschieben“ und so weiter).
- Dateien aus anderen Programmen (Mail, Fotos) landen im Zielordner, wenn alle angekommen sind oder wenn du das Empfangen mit ✕ beendest; bis dahin zeigt die Statusleiste das Empfangen. Was nicht abgelegt werden kann, bleibt im Zielordner im Ordner „Empfangene Dateien“; was du beim Ablegen abbrichst oder an einem schon belegten Namen mit „Überspringen“ auslässt, kommt in den Papierkorb; überspringst du nach einem Fehler, bleibt es in „Empfangene Dateien“.
- Eine Meldung am Ende eines Auftrags, die etwas Abgebrochenes, Übersprungenes, Verschwundenes, Liegengebliebenes oder nicht Angekommenes nennt, bleibt in der Statusleiste, bis du in diesem Fenster eine Taste drückst oder klickst, und mindestens fünf Sekunden, nachdem das Fenster vorn war. Reine Erfolgsmeldungen gehen nach fünf Sekunden.
- Kopieren und Verschieben bleiben bei dem Zielordner, der beim Start geprüft wurde: Wird er inzwischen umbenannt, ersetzt oder gegen einen Verweis getauscht, hört der Auftrag dort auf und sagt es.
- Lässt sich eine Einstellungsdatei nicht schreiben, sagt die Statusleiste es einmal je Datei und Start. Die Änderung gilt dann nur bis zum Beenden.

Das ist geplant:

- Stufe 3: Suche in Unterordnern, ZIP
- Stufe 4: „Immer öffnen mit“, finderchen als Standard-Dateimanager, Einstellungen

Der ganze Entwurf steht in `docs/superpowers/specs/2026-12-16-finderchen-design.md`.

## Was finderchen mit Dateien nie tut

- Es überschreibt nichts, ohne zu fragen. Umbenennen, Verschieben und Kopieren legen nie über eine vorhandene Datei. Gibt es den Namen, kommt die Frage.
- Es löscht nichts endgültig außer dreierlei: eigene vorläufige Dateien, Originale, die beim Verschieben auf ein anderes Laufwerk schon vollständig kopiert sind, und was du in einem Dialog ausdrücklich endgültig löschen lässt (auch das alte Original beim Ersetzen auf einem Laufwerk ohne Papierkorb, siehe unten; ist darin etwas gesperrt, bleibt es liegen). Was von anderen Programmen angekommen ist, gehört nie dazu, auch nicht, wenn du das Ablegen abbrichst – außer du lässt es bei ⌘Z auf einem Laufwerk ohne Papierkorb ausdrücklich löschen.
- Kopiert wird unter einem vorläufigen Namen im Zielordner und erst am Ende umbenannt. Bricht etwas ab, bleibt keine halbe Datei mit dem richtigen Namen. Halbe Kopien eines Absturzes räumt finderchen nach dem nächsten Start beim Öffnen des Ordners weg.
- Wird beim Verschieben auf ein anderes Laufwerk etwas übersprungen oder schlägt es fehl, bleibt das betroffene Original liegen, und die Meldung sagt das.
- Löschen heißt Papierkorb. Ersetzen legt die alte Datei oder den alten Ordner in den Papierkorb, auf Laufwerken mit Papierkorb. Auf Laufwerken ohne Papierkorb fragt finderchen, ob das Alte endgültig gelöscht werden soll; bei „Nein“ wird übersprungen. Bei „Ja“ wartet das Alte unter einem sichtbaren, nummerierten Namen, bis das Neue an seinem Platz liegt, und wird dann endgültig gelöscht. Scheitert das Ablegen, kommt das Alte an seinen Namen zurück. Nur wenn das nicht geht oder es sich inzwischen verändert hat, bleibt es unter dem nummerierten Namen liegen, und die Meldung sagt wo.
- Was von anderen Programmen angekommen ist, löscht finderchen nie endgültig, außer du lässt es bei ⌘Z auf einem Laufwerk ohne Papierkorb ausdrücklich löschen; es kann die einzige Kopie sein. Was nicht abgelegt werden kann, bleibt im Zielordner im Ordner „Empfangene Dateien“. Brichst du das Ablegen ab oder überspringst etwas, kommt es in den Papierkorb des Laufwerks; gibt es dort keinen oder nimmt er es nicht, bleibt es ebenfalls in „Empfangene Dateien“. Liegt nach einem Absturz noch etwas in einem versteckten Empfangsordner, zeigt finderchen es nach dem nächsten Start beim Öffnen des Ordners als „Empfangene Dateien“; einen leeren entfernt es.
- ⌘Z nimmt nur zurück, was finderchen selbst getan hat, und nur, solange es sich nicht verändert hat. Ist etwas inzwischen verändert worden oder der Platz belegt, bricht finderchen ab und sagt warum, statt zu überschreiben. Der Verlauf gilt bis zum Beenden. Wiederholen gibt es nicht. ⌘Z in einem Textfeld bearbeitet nur den Text.
- Ändern ist ausgeschaltet, solange ein Ordner noch öffnet, damit nichts im falschen Ordner landet. Ausgenommen ist ⌘Z.

## Bekannte Grenzen

- Auf ExFAT und FAT32 gibt es kein Umbenennen, das nie überschreibt. Zwischen der Prüfung, ob der Name frei ist, und dem Umbenennen bleibt ein sehr kleiner Zeitraum, in dem ein anderes Programm eine Datei mit diesem Namen anlegen könnte. Auf APFS und HFS+ gibt es ihn nicht.
- ⌘Z erkennt eine verschobene Datei an ihrer Dateinummer, bei Dateien auch an einem feinen Erstelldatum. Hat ein Programm die Datei danach neu gespeichert, indem es sie durch eine neue ersetzt, lehnt finderchen das Rückgängig als „verändert“ ab, wenn Dateinummer und Erstelldatum nichts mehr sicher sagen. Das trifft ExFAT und HFS+ und Dokumente mit grobem Erstelldatum; auf APFS geht es in aller Regel.
- ⌘Z legt ein verschobenes Objekt nur in genau den Ordner zurück, aus dem es kam, wenn das Laufwerk Ordner dauerhaft unterscheiden kann; wurde dieser Ordner inzwischen ersetzt oder über ein anderes Laufwerk verschoben und zurückgeholt, bleibt das Objekt liegen und finderchen sagt es. Gibt das Laufwerk keine dauerhafte Ordnerkennung (keine Laufwerks-UUID oder keine bleibenden Dateinummern, etwa oft bei ExFAT, FAT32 und Netzlaufwerken) oder ließ sie sich beim Verschieben nicht lesen, geht ⌘Z nach dem alten Pfad und kann das Objekt in einen anderen Ordner legen, der inzwischen so heißt.
- Ersetzt finderchen einen Ordner, indem es einen anderen darauf verschiebt, verliert der alte Ordner seine gemerkte Sortierung, auch nach ⌘Z. Ein Favorit des alten Ordners zeigt dann auf den verschobenen und geht bei ⌘Z mit ihm weg. Der Ordner selbst kommt zurück. Sonst hängt die gemerkte Sortierung am Pfad: Ersetzt ein Kopieren oder ein anderes Programm einen Ordner, gilt für den neuen die Sortierung des alten.
- ⌘Z für eine Umbenennung zwischen zwei Schreibweisen desselben Namens (Unicode-Formen) tut nichts und meldet trotzdem Erfolg; beide Namen sehen gleich aus, nichts geht verloren. ⌘Z für einen neuen Ordner kann eine Datei mitnehmen, die genau zwischen Prüfung und Papierkorb hineingelegt wurde; sie liegt dann mit dem Ordner im Papierkorb.
- Beim Beenden mit einem Laufwerk, das länger als fünf Sekunden nicht antwortet, bleibt eine Datei, die gerade von einem anderen Programm angekommen ist, in einem versteckten Ordner im Zielordner liegen. Sichtbar wird sie erst nach dem nächsten Start, wenn finderchen den Ordner öffnet; dasselbe gilt, wenn sich der Empfangsordner nicht umbenennen ließ.
- Auf Netzlaufwerken erscheinen Änderungen anderer Rechner erst, wenn das Fenster nach vorn kommt oder du ⌘R drückst.
- Objekte, für die dir die Rechte fehlen (etwa ein Programm eines anderen Besitzers unter „Programme“), legt finderchen nur in den Papierkorb, indem es den Finder darum bittet. Beim ersten Mal fragt macOS, ob finderchen den Finder steuern darf; danach fragt der Finder nach deiner Freigabe (Touch ID oder Passwort). ⌘Z holt solche Objekte nicht zurück, denn dafür bräuchte es dieselben Rechte. Endgültig löschen, Ersetzen und Rückgängig gehen ohne die Rechte weiter nicht, und was macOS selbst schützt, bleibt liegen. Fehlt finderchen der Zugriff nur wegen der Datenschutz-Einstellungen, legt der Finder das Objekt womöglich ohne Rückfrage in den Papierkorb.
- ⌘Z piept nur, solange der Auftrag, zu dem der Schritt gehört, noch wartet, pausiert oder fragt.
- Meldest du dich ab, während die Frage vor dem Beenden offen ist, übergeht macOS das Abmelden.
- Auf Netzlaufwerken, die zwei Unicode-Schreibweisen eines Namens unterscheiden, kann ein Verschieben als erledigt gemeldet werden, obwohl das Original liegen bleibt.
- Beim Ablegen von Dateien aus anderen Programmen legt finderchen einen Ordner auf dem Hauptthread an; antwortet das Laufwerk in diesem Moment nicht, wartet finderchen so lange.

## Bauen

Nötig sind das vollständige Xcode (die Command Line Tools allein reichen nicht, denn `xcodebuild` baut die App und liegt nur in Xcode; `xcode-select -p` muss auf `…/Xcode.app/Contents/Developer` zeigen, sonst `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`) und [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`; das Skript installiert es bei Bedarf selbst).

```
scripts/build.sh
```

Das Skript erzeugt das Xcode-Projekt aus `project.yml` und baut ein Release nach `build/finderchen.app`. Das Xcode-Projekt selbst ist nicht im Repo.

## Signieren

finderchen braucht den Festplattenvollzugriff und erklärt das beim ersten Start. Wird ohne eigene Identität signiert, also ad hoc, gilt die Freigabe nur für genau diesen Bau, und nach jedem Neubau muss sie neu erteilt werden. Mit einer festen Identität bleibt sie erhalten.

Dafür reicht ein kostenloses „Apple Development“-Zertifikat, das Xcode einmalig anlegt (Einstellungen, Accounts, Zertifikate verwalten). Sein Name wird dem Skript mitgegeben:

```
CODE_SIGN_IDENTITY="Apple Development: Vorname Nachname (TEAMID)" scripts/build.sh
```

Die verfügbaren Namen zeigt `security find-identity -v -p codesigning`. Ohne die Variable baut das Skript ad hoc und weist darauf hin.

## Tastenkürzel

So, wie sie im Hauptmenü stehen:

| Kürzel | Wirkung |
|---|---|
| ⌘N | Neues Fenster |
| ⇧⌘N | Neuer Ordner |
| ⌘↓, Enter, Doppelklick | Auswahl öffnen |
| ⌘-Doppelklick | Ordner in neuem Fenster öffnen |
| ⇧⌘R | Umbenennen; Tab und ⇧Tab gehen darin zur nächsten und zur vorigen Zeile, Esc bricht ab |
| ⌘X, ⌘C, ⌘V | Ausschneiden, Kopieren, Einfügen |
| ⌥⌘V | Kopiertes hierher verschieben |
| ⌘⌫ | In den Papierkorb |
| ⌘Z | Rückgängig |
| ⌘Y, Leertaste | Quick Look; darin geht es mit den Pfeiltasten weiter |
| ⌥⌘C | Pfad kopieren |
| ⌘E | Laufwerk auswerfen |
| ⌘W | Fenster schließen |
| ⌘M | Fenster im Dock ablegen |
| ⌘[ und ⌘] | Zurück und Vor |
| ⌘↑ | Übergeordneter Ordner |
| ⌘L | Pfad eingeben |
| ⌘R | Ordner neu laden |
| ⇧⌘. | Versteckte Dateien zeigen oder verbergen |
| Tippen | Ordner filtern; Rücktaste kürzt, Esc löscht den Filter |
| Pos1, Ende | Erste und letzte Zeile |
| ⌘A | Alles auswählen |
| ⌘H, ⌥⌘H, ⌘Q | Ausblenden, Andere ausblenden, Beenden |

## Messwerte

`scripts/measure.sh` prüft die Geschwindigkeitsziele mit dem Release-Build in einem echten Fenster. Es legt dafür Ordner mit erfundenen, leeren Dateien in einem eigenen Ordner unter `$TMPDIR` an und räumt sie danach weg. Die Einstellungen des Nutzers bleiben unberührt. Die Fenster erscheinen kurz auf dem Bildschirm, weil sich Bildzeiten ohne sichtbares Fenster nicht messen lassen. Bei gesperrtem oder schlafendem Bildschirm meldet das Skript das und gibt keine Zahlen aus, auch wenn der Bildschirm erst mitten in der Messung sperrt. Das Skript braucht eine gesetzte `TMPDIR`. Exitcode: 0 alle Ziele erreicht, 1 ein Median verfehlt sein Ziel, 2 Bildschirm nicht nutzbar, 3 Fehler (auch ein fehlgeschlagener Bau).

Bedingungen: Alle Ordner liegen warm im Dateisystem-Cache (eben angelegt und mehrfach gelesen); ein Ordner, der seit dem Start des Macs nicht gelesen wurde, braucht länger. Typ- und Ordner-Symbole sind im Cache, die echten Symbole von Ordnern und Paketen können später nachkommen (erst ein Platzhalter) und sind in der Zeit nicht enthalten. Die Filterzeit beginnt, wenn der Text in der App ankommt, nicht beim Tastendruck. Der App-Start misst den direkten Aufruf des Programms, ohne LaunchServices, mit drei erfundenen Favoriten in der Seitenleiste.

Gemessen heißt: Zeilen angeordnet, dargestellt und an den Render-Server übergeben. Was GPU und Bildschirm danach brauchen, ist nicht enthalten.

Ziele: Ordner mit 700 Dateien unter 50 ms, mit 10.000 Dateien unter 100 ms (jeweils bis gezeichnet, Median), Tastendruck im Filter bei 10.000 Dateien unter 16 ms, Scrollen bei 10.000 Dateien mit einem mittleren Bild unter 16,7 ms, Scrollen bei 100.000 Dateien ohne Aussetzer (drei Läufe mit je 100 Seiten; der Median der längsten Bilder je Lauf unter 16,7 ms), Umbenennen bei 10.000 Dateien unter 100 ms (von der Übernahme des Textes im Feld, nicht vom Tastendruck, bis die Zeile mit dem neuen Namen gezeichnet ist; Zentrale, Watcher und Lesen im Hintergrund sind dabei, soweit die Liste darauf wartet), Start bis zum Fenster mit Liste unter 500 ms, im Leerlauf weniger als 0,1 s CPU-Zeit in 10 s. Öffnen und Filter bei 100.000 Dateien werden nur zur Information mitgemessen. Alle Ziele zählen für den Exitcode; „Bild“ meint die eigene Arbeit der App, ohne GPU und Bildschirm.

Messwerte vom 19.12.2026 auf einem M1 Ultra, ein Lauf auf einem stark ausgelasteten Rechner (Load Average 10 bis 15). Zwei Ziele sind in diesem Lauf verfehlt:

| Vorgang | Ziel | Median |
|---|---|---|
| Öffnen, 700 Dateien | < 50 ms | 24,2 ms |
| Öffnen, 10.000 Dateien | < 100 ms | 109,8 ms (verfehlt) |
| Filter, Tastendruck, 10.000 Dateien | < 16 ms | 11,7 ms |
| Scrollen, 10.000 Dateien | < 16,7 ms | 7,9 ms |
| Scrollen, 100.000 Dateien, längstes Bild | < 16,7 ms | 11,6 ms |
| Umbenennen bis neu gezeichnet, 10.000 Dateien | < 100 ms | 62,2 ms |
| App-Start bis Fenster mit Liste | < 500 ms | 436,4 ms |
| Leerlauf, CPU-Zeit in 10 s | < 0,1 s | 0,69 s (verfehlt) |

Das Öffnen mit 10.000 Dateien schwankte am selben Tag zwischen 56 und 141 ms, bei unverändertem Code der App. Die Ursache der langsamen Läufe ist nicht belegt, vermutlich ist es die Last. Der Leerlauf lag in früheren Läufen bei 0,01 bis 0,02 s; zum hohen Wert siehe unten.

Während der Messung den Mac nicht benutzen: Das Messfenster liegt vorn und nimmt Klicks an. Der Leerlauf-Wert steigt (beobachtet: bis 0,8 s), wenn ein anderes Programm die App laufend über die Bedienungshilfen abfragt. Das ist keine Arbeit der App, lässt sich in der Messung aber nicht abziehen.

## Tests

```
swift test
```

Dieselben Tests laufen bei jedem Push und jedem Pull Request auf GitHub (`.github/workflows/tests.yml`).

Die Tests legen ihre Daten in temporären Ordnern an und fassen weder Standardprogramme noch Papierkorb oder eigene Einstellungen an. Die Tests mit echten Laufwerken (Disk-Images, die sie selbst anlegen) sind abgeschaltet und laufen nur mit der Umgebungsvariable `FINDERCHEN_DISK_TESTS=1`.

## Lizenz

Copyright (c) 2026 Johannes Erchen

finderchen steht unter der [GNU General Public License, Version 3](LICENSE). Du darfst den Code nutzen, ändern und weitergeben. Wer eine Version weitergibt, auch eine geänderte, muss ihren Quellcode unter derselben Lizenz mitgeben. Es gibt keine Gewährleistung.
