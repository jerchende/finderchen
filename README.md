# finderchen

Ein kleiner, schneller Dateimanager für den Mac, gebaut mit Swift und AppKit.

finderchen ist ein privates Projekt. Es gibt keinen Support und keine Zusagen, und es ist nicht für die Verteilung an andere gedacht. Es läuft nur auf Apple Silicon mit macOS 26 oder neuer.

## Was es ist und was nicht

Ziel ist ein Dateimanager, der sich sofort anfühlt: Ordner öffnen, filtern und später umbenennen, kopieren und verschieben ohne spürbare Wartezeit, auch bei Ordnern mit 10.000 Dateien. Mehrere Fenster statt Tabs, Pfadleiste oben, Seitenleiste mit Favoriten und Laufwerken, 24-Punkt-Zeilen.

Nicht gedacht sind Tabs, Spalten- und Symbolansicht, Inhaltssuche, ein Suchindex und alles, was im Hintergrund Arbeit macht, ohne dass jemand es braucht.

## Stand

Stufe 1 ist fertig, finderchen kann bisher nur ansehen. Es verändert keine Dateien.

Das geht jetzt:

- Ordner in mehreren Fenstern ansehen, die Fenster kommen beim nächsten Start zurück
- Seitenleiste mit Favoriten (Ordner hineinziehen, umsortieren, entfernen) und eingehängten Laufwerken, Auswerfen per Symbol oder Tastenkürzel
- Pfadleiste mit Klick auf ein Segment, oder Pfad eintippen
- Sortieren per Klick auf den Spaltenkopf, gemerkt je Ordner
- Lostippen filtert den Ordner
- Öffnen mit dem Standardprogramm, Quick Look, Kontextmenü
- Änderungen von außen erscheinen von selbst
- Hinweis auf den Festplattenvollzugriff beim ersten Start

Das ist geplant:

- Stufe 2: Umbenennen, Kopieren, Verschieben, Einfügen, Papierkorb, Rückgängig
- Stufe 3: Suche in Unterordnern, ZIP
- Stufe 4: „Immer öffnen mit“, finderchen als Standard-Dateimanager, Einstellungen

Der ganze Entwurf steht in `docs/superpowers/specs/2026-12-16-finderchen-design.md`.

## Bauen

Nötig sind die Xcode Command Line Tools (`xcode-select --install`) und [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`; das Skript installiert es bei Bedarf selbst).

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

Diese Kürzel gelten in Stufe 1, so wie sie im Hauptmenü stehen:

| Kürzel | Wirkung |
|---|---|
| ⌘N | Neues Fenster |
| ⌘↓, Enter, Doppelklick | Auswahl öffnen |
| ⌘-Doppelklick | Ordner in neuem Fenster öffnen |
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
| ⌘H, ⌥⌘H, ⌘Q | Ausblenden, Andere ausblenden, Beenden |

## Messwerte

`scripts/measure.sh` prüft die Geschwindigkeitsziele mit dem Release-Build in einem echten Fenster. Es legt dafür Ordner mit erfundenen, leeren Dateien in einem eigenen Ordner unter `$TMPDIR` an und räumt sie danach weg. Die Einstellungen des Nutzers bleiben unberührt. Die Fenster erscheinen kurz auf dem Bildschirm, weil sich Bildzeiten ohne sichtbares Fenster nicht messen lassen. Bei gesperrtem oder schlafendem Bildschirm meldet das Skript das und gibt keine Zahlen aus.

Gemessen heißt: Zeilen angeordnet, dargestellt und an den Render-Server übergeben. Was GPU und Bildschirm danach brauchen, ist nicht enthalten.

Ziele: Ordner mit 700 Dateien unter 50 ms, mit 10.000 Dateien unter 100 ms (jeweils bis gezeichnet, Median), Tastendruck im Filter bei 10.000 Dateien unter 16 ms, Scrollen bei 10.000 Dateien mit einem mittleren Bild unter 16,7 ms, Start bis zum Fenster mit Liste unter 500 ms, im Leerlauf weniger als 0,1 s CPU-Zeit in 10 s. Der Ordner mit 100.000 Dateien wird zur Information mitgemessen.

Messwerte (Datum, Chipklasse): noch einzutragen. Der erste Lauf fand bei gesperrtem Bildschirm statt und lieferte deshalb keine gültigen Zahlen.

## Tests

```
swift test
```

Die Tests legen ihre Daten in temporären Ordnern an und fassen weder Standardprogramme noch Papierkorb oder eigene Einstellungen an. Die Tests mit echten Laufwerken (Disk-Images) sind abgeschaltet und laufen nur mit der Umgebungsvariable `FINDERCHEN_DISK_TESTS=1`.
