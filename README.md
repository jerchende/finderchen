# finderchen

Ein kleiner, schneller Dateimanager für den Mac, gebaut mit Swift und AppKit.

finderchen ist ein privates Projekt. Es gibt keinen Support und keine Zusagen, und es ist nicht für die Verteilung an andere gedacht. Es läuft nur auf Apple Silicon mit macOS 26 oder neuer.

## Was es ist und was nicht

Ziel ist ein Dateimanager, der sich sofort anfühlt: Ordner öffnen, filtern, umbenennen, kopieren, verschieben, in Unterordnern suchen und ZIP-Archive im Hintergrund packen und entpacken. Alles Übrige ohne spürbare Wartezeit, auch bei Ordnern mit 10.000 Dateien. Mehrere Fenster statt Tabs, Pfadleiste oben, Seitenleiste mit Favoriten und Laufwerken, 24-Punkt-Zeilen.

Nicht gedacht sind Tabs, Spalten- und Symbolansicht, Inhaltssuche (die Suche liest nur Namen), ein Suchindex und alles, was im Hintergrund Arbeit macht, ohne dass jemand es braucht.

## Stand

Stufe 1 (ansehen), Stufe 2 (Dateien ändern), Stufe 3 (Finden und Packen: Suche in Unterordnern, ZIP) und Stufe 4 (Einbinden: „Immer öffnen mit“, „Im Finder zeigen“ mit finderchen, Einstellungen) sind gebaut und durch Tests geprüft. Stufe 1, 2 und 3 sind in den Hauptfunktionen von Hand ausprobiert, bei Stufe 3: Pfad in der Pfadleiste kopieren, einen Ordner mit Umlauten, Emoji, leerem Ordner und Link packen, normale, beschädigte, aus dem Zielordner ausbrechende und verschlüsselte Archive entpacken und die Suche mit „Im Ordner zeigen“, Esc, Umbenennen, Löschen und ⌘Z auf Treffern. Offen ist bei Stufe 3 noch: ein mit Safari geladenes Archiv entpacken (und prüfen, dass Gatekeeper ein Programm darin wie gewohnt prüft), ein im Finder gepacktes Archiv mit `__MACOSX`, großes Packen auf einem USB-Stick mit Pause, Abbruch, Beenden und Auswerfen mittendrin, die Suche auf einem USB-Stick und einem Netzlaufwerk und die Ansage der Spalte „Ort“ mit VoiceOver. Netzlaufwerke sind gar nicht ausprobiert. Von Hand noch nicht ausprobiert sind außerdem das Empfangen aus Mail und Fotos, Laufwerke ohne Papierkorb und das Abmelden, während die Frage beim Beenden offen ist (Stufe 2). Von Stufe 4 sind „Öffnen mit“, „Immer öffnen mit“ und das Einstellungsfenster in den Hauptfunktionen von Hand ausprobiert. Das Einschalten von „Im Finder zeigen“ mit finderchen ist mit der installierten App von Hand ausprobiert, auch mit vorher beendetem finderchen; das Ausschalten ist bisher nur gegen Nachbildungen gelaufen, weil die Tests keine Einstellungen des Nutzers ändern. Als Programm für Ordner lässt macOS finderchen nicht zu (mit 27.2 und der installierten App geprüft), deshalb stellt der Schalter nur „Im Finder zeigen“ um. Die gemessene Geschwindigkeit steht unten; zwei Ziele sind im letzten Lauf verfehlt, und für die Zeilen der Stufe 3 (Suchen, Packen, Entpacken) gibt es noch keine Werte.

Das geht jetzt:

- Ordner in mehreren Fenstern ansehen. Beim Start öffnet ein Fenster im Ordner für neue Fenster (ohne eigene Wahl „Downloads“; gibt es ihn nicht, der Benutzerordner), so groß und an der Stelle des zuletzt benutzten Fensters; ohne Fenster öffnen ⌘N und das Dock-Symbol ebenfalls dort
- Seitenleiste mit Favoriten (Ordner hineinziehen, umsortieren, entfernen) und eingehängten Laufwerken, Auswerfen per Symbol oder Tastenkürzel
- Pfadleiste mit Klick auf ein Segment, oder Pfad eintippen; Rechtsklick auf ein Segment bietet „Pfad kopieren“ für dessen Ordner (auf der freien Fläche dahinter: für den angezeigten Ordner)
- Sortieren per Klick auf den Spaltenkopf, gemerkt je Ordner
- Lostippen filtert den Ordner (ist das Suchfeld offen, geht das Getippte dorthin)
- Suchen in dem Ordner und allen Unterordnern (⌘F oder das ⌕ rechts in der Titelzeile): Das Suchfeld öffnet sich dort. Solange es Text hat, zeigt das Fenster Treffer statt des Ordners. Ein Treffer ist, was die Regel des Filters trifft: ein Teil des angezeigten Namens, ohne Unterschied von Groß- und Kleinschreibung und Akzenten. Die Spalte „Ort“ rechts neben „Name“ zeigt den Ordnerpfad unter dem durchsuchten Ordner, die Teile mit „ › “ verbunden (liegt der Treffer direkt darin, dessen Namen); die Statusleiste zeigt statt der Zahlen den Stand der Suche, auf langsamen Laufwerken von Anfang an mit der Zahl der gelesenen Ordner; der Fenstertitel nennt die Suche. Gesucht wird in die Breite, erst der Ordner selbst, dann jede Ebene tiefer, damit nahe Treffer zuerst kommen; der erste erscheint sofort, danach höchstens alle 0,1 s weitere. Eine neue Suche beginnt 0,1 s nach dem letzten Tastendruck, die alten Treffer bleiben, bis die neue liefert oder endet. Die Treffer stehen sortiert wie der Ordner, Ordner oben; ein Klick auf einen Spaltenkopf (auch „Ort“) sortiert sie und wird nicht für den Ordner gemerkt. Neue Treffer werden eingefügt, ohne dass die oberste sichtbare Zeile oder die Auswahl wegspringt.
- Was die Suche nicht tut: Sie liest nur Namen und Angaben, nie Inhalte. Pakete (etwa `.app`) findet sie, durchsucht sie aber nicht. Versteckte Objekte findet sie nur, wenn sie eingeblendet sind (⇧⌘. sucht neu). Links findet sie mit ihrem eigenen Namen und betritt sie nie. Einhängepunkte (andere Laufwerke) betritt sie nie, auch `/System/Volumes/Data` nicht; eine Suche ab `/` findet also keine Benutzerdatei doppelt. Ordner, die sich nicht lesen lassen, überspringt sie und zählt sie; die Statusleiste nennt die Zahl. Bei 100.000 Treffern hört sie auf und sagt es. Solange nichts gesucht wird, läuft nichts davon.
- Suche und Filter laufen nie zusammen: Die Suche löscht den Filter. Tippen in der Liste geht ins Suchfeld, die Rücktaste kürzt den Suchtext, ↓ und Return im Feld markieren den ersten Treffer und geben der Liste den Fokus. Esc (im Feld oder in der Liste) beendet die Suche und zeigt den Ordner mit der Auswahl von vorher. Jeder Ordnerwechsel (auch das Öffnen eines Ordner-Treffers, Zurück, die Seitenleiste, die Pfadleiste) und das Schließen des Fensters beenden sie; ⌘N öffnet den Ordner ohne Suche. Die Suche steht nicht im Verlauf: ⌘[ nach dem Öffnen eines Treffer-Ordners führt zum durchsuchten Ordner ohne Suche. Jedes Fenster sucht für sich.
- Treffer bleiben aktuell wie Zeilen: Änderungen im ganzen Baum erscheinen von selbst (gesammelt alle 0,2 s), Verschwundenes geht, Neues kommt, ein umbenannter Ordner nimmt seine Treffer mit, und ein durch einen anderen gleichen Namens ersetzter Ordner wird neu durchsucht. Benennst du einen Treffer so um, dass er nicht mehr passt, verlässt er die Liste, und die Statusleiste sagt es. ⌘R sucht neu.
- Auf Treffern gehen Öffnen, „Öffnen mit“, Quick Look, Umbenennen (auch mit Tab), Kopieren, Ausschneiden, Pfad kopieren, Papierkorb, ⌘Z, Ziehen, Ablegen auf einen Ordner-Treffer, Packen (wenn alle markierten Treffer im selben Ordner liegen) und Entpacken. Aus sind Einfügen, ⌥⌘V, Neuer Ordner und das Ablegen auf freie Fläche: Eine Trefferliste ist kein Ordner.
- „Im Ordner zeigen“ (Menü „Ablage“, Kontextmenü, ⌘↑ bei genau einem markierten Treffer) öffnet den Ordner des Treffers in diesem Fenster, markiert den Treffer und beendet die Suche. Ist nicht genau ein Treffer markiert, tut ⌘↑ das, was es sonst tut: Es führt zum übergeordneten Ordner des durchsuchten Ordners (und beendet damit die Suche).
- Öffnen mit dem Standardprogramm, Quick Look, Kontextmenü
- Rückfrage vor dem Öffnen, wenn etwas ein Programm oder Skript starten würde und die Zeile das nicht zeigt: bei Links und Finder-Aliasen darauf, bei ausführbaren Dateien ohne passende Endung, bei Namen mit unsichtbaren Zeichen und bei Dokumenten, die ein Terminal öffnen würde. Was sichtbar `.app` oder `.command` heißt, öffnet ohne Rückfrage.
- „Öffnen mit“ im Kontextmenü, bei Dateien und Dokumentpaketen (nicht bei Ordnern und Programmen): zuerst das Standardprogramm mit „(Standard)“ (bei mehreren Dateitypen nur, wenn es für alle dasselbe ist), dann die übrigen passenden nach Namen und „Anderes Programm…“. Bei mehreren Typen stehen nur Programme da, die alle öffnen können. Mehr als zehn Objekte fragen vorher.
- „Immer öffnen mit“, mit gedrückter Umschalttaste an derselben Stelle: macht das Programm zum Standard für alle Dateien jedes Typs der Auswahl. finderchen stellt erst um und öffnet dann, auch wenn du in der Frage von macOS „Behalten“ wählst; solange es wartet, sagt das die Statusleiste, und danach sagt sie, womit die Dateien nun öffnen. Ein eigenes Programm, das nur an einer der markierten Dateien hängt, entfernt finderchen dabei, wenn die Umstellung gilt.
- „Im Finder zeigen“ mit finderchen (Schalter in den Einstellungen): „Im Finder zeigen“ in anderen Programmen führt dann zu finderchen. Ordner, die ein Programm oder das Dock direkt öffnet, bleiben beim Finder. Neu gestartete Programme halten sich sofort daran, laufende vielleicht erst nach ihrem Neustart. Das Ausschalten stellt den Finder ein, nicht einen Dateimanager, der vorher eingestellt war. Umschalten geht nur, wenn finderchen im Ordner „Programme“ liegt (auch dem im Benutzerordner).
- Was andere Programme zeigen lassen oder du mit finderchen öffnest: Eine Datei, ein Paket oder ein Programm wird in seinem Ordner markiert, ein Ordner geöffnet. Ein Fenster, das den Ordner schon zeigt und nicht sucht, kommt nach vorn, sonst öffnet ein neues; bei mehr als zehn Ordnern fragt finderchen. Ist das Ziel versteckt oder nicht mehr da, sagt es die Statusleiste; fehlt auch der Ordner, öffnet der nächste vorhandene darüber. Ein Filter, der das Ziel verdeckt, wird gelöscht.
- Einstellungen (⌘,): „Im Finder zeigen“ mit finderchen, „Versteckte Dateien zeigen“ und „Neue Fenster öffnen in“ (Downloads, Benutzerordner oder ein anderer Ordner). Alles gilt sofort.
- Änderungen von außen erscheinen von selbst
- Hinweis auf den Festplattenvollzugriff beim ersten Start
- Umbenennen in der Liste: Das Feld liegt über der Zeile, markiert ist der Name ohne Endung. Tab und ⇧Tab gehen zur nächsten und zur vorigen Zeile. Gibt es den Namen schon, bleibt das Feld offen und sagt es. Ein „/“ im Namen gilt wie im Finder, ein „:“ wird abgelehnt.
- Neuer Ordner mit dem Namen gleich im Bearbeiten. Versteckt der Filter den neuen Ordner, öffnet sich kein Feld; der Ordner wird markiert, sobald er zu sehen ist.
- Kopieren, Ausschneiden und Einfügen, auch zum und vom Finder und anderen Programmen. Ausgeschnittenes erscheint blass und bleibt liegen, bis es eingefügt ist. Einfügen im selben Ordner macht „Name Kopie“, ⌥⌘V verschiebt das Kopierte hierher.
- Ziehen zwischen Fenstern, in die Pfadleiste, auf Favoriten und Geräte, in andere Programme (auch in eine Mail), aus anderen Programmen und auf den Papierkorb im Dock. Auf demselben Laufwerk wird verschoben, auf ein anderes kopiert; ⌥ erzwingt Kopieren, ⌘ Verschieben. Zwischen zwei Favoriten legt das Ablegen einen Favoriten an.
- In den Papierkorb ohne Rückfrage; hat ein Laufwerk keinen, fragt finderchen vor dem endgültigen Löschen. Gesperrtes entsperrt finderchen dafür nie, und einen Ordner, in dem ein Laufwerk eingebunden ist, löscht es nicht endgültig.
- Rückgängig (⌘Z) für Umbenennen, Verschieben, Kopieren, Papierkorb, neuen Ordner, Packen und Entpacken, für alle Fenster gemeinsam, bis zum Beenden. Kopien, Archive und entpackte Ergebnisse wandern dabei in den Papierkorb, solange sie unverändert sind; das Archiv, aus dem entpackt wurde, bleibt liegen. Wird ein Schritt zweimal aus demselben Grund abgelehnt, ohne dass etwas zurückgenommen wurde, gibt ⌘Z ihn auf, sagt das und macht beim nächsten Mal mit dem davor weiter.
- Kopieren und Verschieben über Laufwerke, Packen und Entpacken laufen als Aufträge im Hintergrund, nacheinander, eine Schlange für alle Fenster: Ein kleines Packen wartet also hinter einer langen Kopie. Die Statusleiste zeigt Fortschritt (beim Packen und Entpacken in Bytes), Pause und Abbrechen. Kopieren auf demselben APFS-Laufwerk klont und startet sofort.
- „Als ZIP packen“ und „Entpacken“ (Menü „Ablage“ und Kontextmenü, ohne Tastenkürzel): Packen geht bei jeder Auswahl von mindestens einem Objekt, in der sich etwas ändern lässt (in einer Suche nur, wenn alle markierten Treffer im selben Ordner liegen). „Entpacken“ steht im Menü, wenn jedes markierte Objekt eine Datei ist, deren Name auf „.zip“ endet (Groß- und Kleinschreibung egal); das entscheidet der Name, dafür wird keine Datei gelesen. Das Archiv liegt neben den gepackten Objekten. Eine einzelne Datei ergibt ihren Namen ohne die letzte Endung mit „.zip“ („Bericht.pdf“ wird „Bericht.zip“, „x.tar.gz“ wird „x.tar.zip“); ein Ordner, ein Paket und ein Name ohne Endung behalten den ganzen Namen („v1.2“ wird „v1.2.zip“, „.config“ wird „.config.zip“); mehrere Objekte ergeben „Archiv.zip“. Ist der Name belegt, auch erst während des Auftrags, kommt der nächste freie („Bericht 2.zip“): nie eine Frage, nie ein Überschreiben.
- Das Archiv enthält Namen in der Form NFC mit dem UTF-8-Kennzeichen (Umlaute und Emoji lesen auch andere Programme richtig), Rechte, Änderungsdaten, Links als Links und leere Ordner. Links werden nie verfolgt. Weggelassen werden `.DS_Store`, halb geschriebene Dateien von finderchen selbst (etwa Reste eines Absturzes), erweiterte Attribute (dazu gehören Tags), Ressourcen und ACLs. Lässt sich beim Packen eine Quelle nicht lesen, fragt der Auftrag wie beim Kopieren (Überspringen, Nochmal, Abbrechen). Ein Schreibfehler am Archiv (etwa eine volle Platte) beendet den Auftrag mit einer Meldung und räumt auf; ein „Nochmal“ gibt es dafür nicht.
- Entpacken legt das Ergebnis neben das Archiv: Haben alle Einträge außer `__MACOSX/` denselben ersten Pfadteil, also genau eine Datei oder einen Ordner samt Inhalt, liegt er unter seinem Namen neben dem Archiv, sonst entsteht ein Ordner mit dem Namen des Archivs ohne „.zip“. Ist der Name belegt, kommt der nächste freie („Fotos 2“). `__MACOSX/` wird weggelassen und AppleDouble-Daten werden nicht angewendet. Trägt das Archiv die Markierung `com.apple.quarantine` (aus dem Netz geladen), bekommt jede entpackte Datei und jeder Ordner sie auch, damit Gatekeeper ein Programm daraus prüft. Mehrere Archive sind ein Auftrag mit einem ⌘Z, eins nach dem anderen; ein abgelehntes wird genannt, die anderen werden entpackt.
- Ein Archiv wird ganz oder gar nicht entpackt: Vor dem ersten Schreiben abgelehnt wird, mit Archiv und Grund in der Meldung, ein beschädigtes oder abgeschnittenes (oder gar kein ZIP-Archiv), eines mit unsicherem Namen (absolut, „.“ oder „..“ als Teil, leerer Teil, NUL), mit einem Pfad hinter einem Link des Archivs, mit zwei Einträgen desselben Namens (auch wenn sie sich nur in Groß-/Kleinschreibung oder Unicode-Form unterscheiden), mit demselben Namen als Datei und Ordner, ein leeres, eines mit zu langen oder zu vielen Namen, eines, dessen Namen das Laufwerk nicht annimmt, und eines, das mehr Platz braucht, als frei ist. Verschlüsselte Archive und solche, die anders als „gespeichert“ oder mit DEFLATE gepackt sind, öffnet finderchen mit dem Standardprogramm (bei vielen auf einmal fragt es vorher), und die Statusleiste sagt das.
- Bei einem Namenskonflikt fragt ein Dialog: beide behalten (der neue heißt „Name 2“), ersetzen, überspringen oder abbrechen, bei zwei Ordnern auch zusammenführen. „Für alle weiteren“ gilt je Art: Dateien, Ordner, gemischt.
- Beenden mit laufendem Auftrag fragt nach; vorgewählt ist „Weiter kopieren“, „Weiter packen“ oder „Weiter entpacken“, solange nur Aufträge dieser einen Art laufen, sonst „Weitermachen“ (so auch beim Verschieben). „Abbrechen und beenden“ legt vorher noch ab, was schon von anderen Programmen angekommen ist.
- Ein Laufwerk, das ein Auftrag noch benutzt, wird nicht ausgeworfen; die Meldung sagt, wofür es benutzt wird („zum Kopieren“, „zum Verschieben“, „zum Packen“, „zum Entpacken“ und so weiter).
- Dateien aus anderen Programmen (Mail, Fotos) landen im Zielordner, wenn alle angekommen sind oder wenn du das Empfangen mit ✕ beendest; bis dahin zeigt die Statusleiste das Empfangen. Was nicht abgelegt werden kann, bleibt im Zielordner im Ordner „Empfangene Dateien“; was du beim Ablegen abbrichst oder an einem schon belegten Namen mit „Überspringen“ auslässt, kommt in den Papierkorb; überspringst du nach einem Fehler, bleibt es in „Empfangene Dateien“.
- Eine Meldung am Ende eines Auftrags, die etwas Abgebrochenes, Übersprungenes, Verschwundenes, Liegengebliebenes oder nicht Angekommenes nennt, bleibt in der Statusleiste, bis du in diesem Fenster eine Taste drückst oder klickst, und mindestens fünf Sekunden, nachdem das Fenster vorn war. Reine Erfolgsmeldungen gehen nach fünf Sekunden.
- Kopieren, Verschieben, Packen und Entpacken bleiben bei dem Zielordner, der beim Start geprüft wurde: Wird er inzwischen umbenannt, ersetzt oder gegen einen Verweis getauscht, hört der Auftrag dort auf und sagt es.
- Lässt sich eine Einstellungsdatei nicht schreiben, sagt die Statusleiste es einmal je Datei und Start. Die Änderung gilt dann nur bis zum Beenden.

Der ganze Entwurf steht in `docs/superpowers/specs/2026-12-16-finderchen-design.md`.

## Was finderchen mit Dateien nie tut

- Es überschreibt nichts, ohne zu fragen. Umbenennen, Verschieben und Kopieren legen nie über eine vorhandene Datei. Gibt es den Namen, kommt die Frage. Packen und Entpacken überschreiben nie und fragen auch nicht: Ist der Name belegt, auch erst während des Auftrags, nehmen sie den nächsten freien („Name 2“).
- Es löscht nichts endgültig außer dreierlei: eigene vorläufige Dateien (auch die vom Packen und Entpacken), Originale, die beim Verschieben auf ein anderes Laufwerk schon vollständig kopiert sind, und was du in einem Dialog ausdrücklich endgültig löschen lässt (auch das alte Original beim Ersetzen auf einem Laufwerk ohne Papierkorb, siehe unten; ist darin etwas gesperrt, bleibt es liegen). Was von anderen Programmen angekommen ist, gehört nie dazu, auch nicht, wenn du das Ablegen abbrichst – außer du lässt es bei ⌘Z auf einem Laufwerk ohne Papierkorb ausdrücklich löschen.
- Kopiert wird unter einem vorläufigen Namen im Zielordner und erst am Ende umbenannt. Bricht etwas ab, bleibt keine halbe Datei mit dem richtigen Namen. Halbe Kopien eines Absturzes räumt finderchen nach dem nächsten Start beim Öffnen des Ordners weg.
- Packen und Entpacken schreiben ebenfalls unter einem vorläufigen Namen im Zielordner (das Archiv wie der Ordner, in den entpackt wird) und legen erst am Ende ab; Abbruch und Fehler entfernen das Vorläufige. Geschrieben wird beim Entpacken nur unter dem vorläufigen Ordner: Ein Archiv, dessen Einträge hinaus (`../`, absolute Pfade) oder durch einen Link des Archivs schreiben wollten, wird abgelehnt, bevor etwas geschrieben wird, und beim Entpacken folgt finderchen keinem Link und schreibt nie durch einen. Ein Archiv wird ganz oder gar nicht entpackt; bei mehreren bleiben die schon fertigen liegen. Das Archiv wird nur gelesen. Beim Packen wird nichts an den Quellen verändert, und das Archiv, das gerade entsteht, packt sich nicht selbst ein. Hat sich das Archiv zwischen dem Auslösen und dem Lauf verändert (andere Datei, Größe oder Datum), entpackt finderchen es nicht einfach, sondern fragt (Überspringen, Nochmal, Abbrechen).
- Wird beim Verschieben auf ein anderes Laufwerk etwas übersprungen oder schlägt es fehl, bleibt das betroffene Original liegen, und die Meldung sagt das.
- Löschen heißt Papierkorb. Ersetzen legt die alte Datei oder den alten Ordner in den Papierkorb, auf Laufwerken mit Papierkorb. Auf Laufwerken ohne Papierkorb fragt finderchen, ob das Alte endgültig gelöscht werden soll; bei „Nein“ wird übersprungen. Bei „Ja“ wartet das Alte unter einem sichtbaren, nummerierten Namen, bis das Neue an seinem Platz liegt, und wird dann endgültig gelöscht. Scheitert das Ablegen, kommt das Alte an seinen Namen zurück. Nur wenn das nicht geht oder es sich inzwischen verändert hat, bleibt es unter dem nummerierten Namen liegen, und die Meldung sagt wo.
- Was von anderen Programmen angekommen ist, löscht finderchen nie endgültig, außer du lässt es bei ⌘Z auf einem Laufwerk ohne Papierkorb ausdrücklich löschen; es kann die einzige Kopie sein. Was nicht abgelegt werden kann, bleibt im Zielordner im Ordner „Empfangene Dateien“. Brichst du das Ablegen ab oder überspringst etwas, kommt es in den Papierkorb des Laufwerks; gibt es dort keinen oder nimmt er es nicht, bleibt es ebenfalls in „Empfangene Dateien“. Liegt nach einem Absturz noch etwas in einem versteckten Empfangsordner, zeigt finderchen es nach dem nächsten Start beim Öffnen des Ordners als „Empfangene Dateien“; einen leeren entfernt es.
- ⌘Z nimmt nur zurück, was finderchen selbst getan hat (nach Packen und Entpacken legt es Archiv beziehungsweise Ergebnis in den Papierkorb), und nur, solange es sich nicht verändert hat. Ist etwas inzwischen verändert worden oder der Platz belegt, bricht finderchen ab und sagt warum, statt zu überschreiben. Der Verlauf gilt bis zum Beenden. Wiederholen gibt es nicht. ⌘Z in einem Textfeld bearbeitet nur den Text.
- Ändern ist ausgeschaltet, solange ein Ordner noch öffnet, damit nichts im falschen Ordner landet. Ausgenommen ist ⌘Z.

## Bekannte Grenzen

- Auf ExFAT und FAT32 gibt es kein Umbenennen, das nie überschreibt. Zwischen der Prüfung, ob der Name frei ist, und dem Umbenennen bleibt ein sehr kleiner Zeitraum, in dem ein anderes Programm eine Datei mit diesem Namen anlegen könnte. Auf APFS und HFS+ gibt es ihn nicht.
- ⌘Z erkennt eine verschobene Datei an ihrer Dateinummer, bei Dateien auch an einem feinen Erstelldatum. Hat ein Programm die Datei danach neu gespeichert, indem es sie durch eine neue ersetzt, lehnt finderchen das Rückgängig als „verändert“ ab, wenn Dateinummer und Erstelldatum nichts mehr sicher sagen. Das trifft ExFAT und HFS+ und Dokumente mit grobem Erstelldatum; auf APFS geht es in aller Regel.
- ⌘Z legt ein verschobenes Objekt nur in genau den Ordner zurück, aus dem es kam, wenn das Laufwerk Ordner dauerhaft unterscheiden kann; wurde dieser Ordner inzwischen ersetzt oder über ein anderes Laufwerk verschoben und zurückgeholt, bleibt das Objekt liegen und finderchen sagt es. Gibt das Laufwerk keine dauerhafte Ordnerkennung (keine Laufwerks-UUID oder keine bleibenden Dateinummern, etwa oft bei ExFAT, FAT32 und Netzlaufwerken) oder ließ sie sich beim Verschieben nicht lesen, geht ⌘Z nach dem alten Pfad und kann das Objekt in einen anderen Ordner legen, der inzwischen so heißt.
- Ersetzt finderchen einen Ordner, indem es einen anderen darauf verschiebt, verliert der alte Ordner seine gemerkte Sortierung, auch nach ⌘Z. Ein Favorit des alten Ordners zeigt dann auf den verschobenen und geht bei ⌘Z mit ihm weg. Der Ordner selbst kommt zurück. Sonst hängt die gemerkte Sortierung am Pfad: Ersetzt ein Kopieren oder ein anderes Programm einen Ordner, gilt für den neuen die Sortierung des alten.
- ⌘Z für eine Umbenennung zwischen zwei Schreibweisen desselben Namens (Unicode-Formen) tut nichts und meldet trotzdem Erfolg; beide Namen sehen gleich aus, nichts geht verloren. ⌘Z für einen neuen Ordner kann eine Datei mitnehmen, die genau zwischen Prüfung und Papierkorb hineingelegt wurde; sie liegt dann mit dem Ordner im Papierkorb.
- Beim Beenden mit einem Laufwerk, das länger als fünf Sekunden nicht antwortet, bleibt eine Datei, die gerade von einem anderen Programm angekommen ist, in einem versteckten Ordner im Zielordner liegen. Sichtbar wird sie erst nach dem nächsten Start, wenn finderchen den Ordner öffnet; dasselbe gilt, wenn sich der Empfangsordner nicht umbenennen ließ.
- Auf Netzlaufwerken sind Finder-Aliase in der Liste nicht als Alias gekennzeichnet; die Rückfrage vor dem Öffnen gilt auch dort.
- Die Rückfrage vor dem Öffnen gilt nicht für „Öffnen mit“, für den Öffnen-Knopf in Quick Look und für Archive, die das Standardprogramm entpackt. Zwischen der Prüfung und dem Öffnen bleibt ein kleiner Zeitraum, in dem jemand mit Schreibzugriff die Datei austauschen könnte.
- Auf Laufwerken ohne Dateirechte (ExFAT, FAT32) kann jede Datei als ausführbar gelten: Dateien ohne Endung heißen dort dann „Programm“, und finderchen fragt vor dem Öffnen.
- Auf Netzlaufwerken erscheinen Änderungen anderer Rechner erst, wenn das Fenster nach vorn kommt oder du ⌘R drückst.
- Objekte, für die dir die Rechte fehlen (etwa ein Programm eines anderen Besitzers unter „Programme“), legt finderchen nur in den Papierkorb, indem es den Finder darum bittet. Beim ersten Mal fragt macOS, ob finderchen den Finder steuern darf; danach fragt der Finder nach deiner Freigabe (Touch ID oder Passwort). ⌘Z holt solche Objekte nicht zurück, denn dafür bräuchte es dieselben Rechte. Endgültig löschen, Ersetzen und Rückgängig gehen ohne die Rechte weiter nicht, und was macOS selbst schützt, bleibt liegen. Fehlt finderchen der Zugriff nur wegen der Datenschutz-Einstellungen, legt der Finder das Objekt womöglich ohne Rückfrage in den Papierkorb.
- ⌘Z piept nur, solange der Auftrag, zu dem der Schritt gehört, noch wartet, pausiert oder fragt.
- Meldest du dich ab, während die Frage vor dem Beenden offen ist, übergeht macOS das Abmelden.
- Auf Netzlaufwerken, die zwei Unicode-Schreibweisen eines Namens unterscheiden, kann ein Verschieben als erledigt gemeldet werden, obwohl das Original liegen bleibt.
- Beim Ablegen von Dateien aus anderen Programmen legt finderchen einen Ordner auf dem Hauptthread an; antwortet das Laufwerk in diesem Moment nicht, wartet finderchen so lange.
- Treffer haben dieselbe Lücke wie Zeilen: Zwischen einer Änderung von außen und der nächsten Meldung der Beobachtung (höchstens etwa eine halbe Sekunde) zeigt die Liste noch den alten Stand. Ein Umbenennen auf einer Zeile ist an Namen und Dateinummer gebunden und benennt nichts anderes um; alle anderen Befehle wirken auf das, was beim Auslösen an der Adresse liegt.
- Auf Netzlaufwerken bleiben Treffer nur bei Änderungen von diesem Mac von selbst aktuell; ⌘R sucht neu. Die Suche auf Netzlaufwerken ist von Hand nicht ausprobiert.
- Die Suche hört bei 100.000 Treffern auf und sagt es; ein genauerer Suchtext zeigt weniger. Die Kosten einer Suche liegen je Ordner, nicht je Datei: Ein Wegwerf-Programm, nicht die App, brauchte vor dem Bau für 456.000 Einträge in 160.000 Ordnern 5,1 s mit warmem Cache und 9,0 s mit kaltem (rund 30 µs je Ordner); diese Zahlen stammen nicht aus `scripts/measure.sh` und sind nicht mit der fertigen App nachgemessen.
- Packen lässt `.DS_Store`, erweiterte Attribute (dazu gehören Tags), Ressourcen und ACLs weg. Was ein Archiv aus dem Finder oder von `ditto` an Zusatzdaten trägt, behält ein Archiv von finderchen also nicht.
- Entpacken kann keine verschlüsselten Archive und keine anderen Verfahren als „gespeichert“ und DEFLATE; solche Archive öffnet das Standardprogramm.
- Archive, deren Einträge mit `./` beginnen (manche Kommandozeilenwerkzeuge schreiben so), lehnt finderchen als unsicheren Pfad ab.
- Auf ExFAT- und FAT32-Laufwerken legt das System die Zusatzdaten einer Datei `Name` in einer versteckten Datei `._Name` daneben ab. Beim Entpacken lässt finderchen solche `._Name` weg, wenn ihre Datei `Name` im selben Archiv steht. Liegt dort ein eigenes `._Name` eines Nutzers, gilt der Name `Name` als belegt, weil das System die Datei sonst überschreiben würde: Packen, Entpacken, Kopieren und Verschieben nehmen den nächsten freien Namen (auch nach „Ersetzen“), Umbenennen und ⌘Z lehnen ab. Liegt ein solches `._Name` schon im Papierkorb des Laufwerks, kommt `Name` dort unter dem nächsten freien Namen hinein; „Zurücklegen“ im Finder kennt dann seinen alten Ort nicht, ⌘Z schon. Ein `._Name` mit echten Zusatzdaten geht mit seiner Datei mit, wenn Ordner zusammengeführt werden oder beide ausgewählt sind. In einem Ordner, der als Ganzes kopiert wird, zählt es noch als eigene Datei: Manchmal fragt finderchen dann, ob es den Namen schon gibt, und auf einem Mac-Laufwerk kann ein überflüssiges `._Name` neben der Datei liegen bleiben. Zusatzdaten gehen dabei nicht verloren. Liegen in einem kopierten Ordner `Name` und ein eigenes `._Name` nebeneinander, passt dort nur eines hinein, und finderchen fragt. Kommt ein eigenes `._Name` erst neben eine vorhandene Datei `Name`, wandert es beim Umbenennen, Verschieben und in den Papierkorb mit; wird `Name` auf einem Laufwerk ohne Papierkorb endgültig gelöscht, löscht das System `._Name` mit.
- Liegen mehrere Archive in verschiedenen Ordnern und lässt sich in einem davon nicht schreiben, hält das den ganzen Auftrag an, noch bevor etwas entpackt wird: Auch die Archive in den anderen Ordnern werden dann nicht entpackt.
- Von Hand ist nicht geprüft, ob das Archivierungsprogramm und Windows die Archive von finderchen lesen und ob Gatekeeper ein aus einem geladenen Archiv entpacktes Programm wie gewohnt prüft. Die Gegenprobe machen die Tests mit `unzip`, `zipinfo`, `zip` und `ditto` (siehe unten).
- Bei jeder Umstellung eines Standardprogramms fragt macOS nach, bei mehreren Dateitypen je Typ; abschalten lässt sich das nicht. Die Dateien öffnen erst nach der Antwort; wurden sie inzwischen umbenannt oder verschoben, schlägt das Öffnen fehl.
- Erscheint eine Frage von macOS nicht oder ist sie verschwunden, wartet jede weitere Umstellung eines Standardprogramms dahinter. Dann hilft es, finderchen zu beenden und neu zu öffnen.
- Ein eigenes Programm, das nur an einer einzelnen Datei hängt, überstimmt den Standard. finderchen entfernt es nur an den Dateien, die bei „Immer öffnen mit“ markiert sind; andere Dateien behalten ihres.
- Ohne Endung gibt es keine Umstellung: „Immer öffnen mit“ ist dann ausgegraut, auch wenn nur eine der markierten Dateien keine Endung hat.
- Ein gezeigter Ordner wird geöffnet, nicht in seinem übergeordneten Ordner markiert: „Ordner öffnen“ und „Ordner zeigen“ kommen bei finderchen gleich an.
- Programme, die beim Zeigen nur einen Ordner nennen und keine Datei (`selectFile(nil, …)`), bringen finderchen nur nach vorn; der Ordner kommt nicht an.
- Ordner, die ein anderes Programm oder das Dock direkt öffnet, bleiben beim Finder: macOS schützt den Typ „Ordner“ und lehnt jedes andere Programm dafür ab (geprüft mit 27.2).
- Schreibtisch, Öffnen/Sichern-Dialoge und Programme, die ausdrücklich den Finder ansprechen, bleiben beim Finder.
- Vor dem Löschen von finderchen den Schalter „‚Im Finder zeigen‘ mit finderchen“ ausschalten; das Löschen allein stellt nichts zurück.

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
| ⌘, | Einstellungen |
| ⇧ im offenen Kontextmenü | Aus „Öffnen mit“ wird „Immer öffnen mit“ |
| ⌘W | Fenster schließen |
| ⌘M | Fenster im Dock ablegen |
| ⌘[ und ⌘] | Zurück und Vor |
| ⌘↑ | Übergeordneter Ordner; in einer Suche mit genau einem markierten Treffer stattdessen der Ordner des Treffers (Treffer markiert, Suche beendet) |
| ⌘L | Pfad eingeben |
| ⌘R | Ordner neu laden; in einer Suche: neu suchen |
| ⇧⌘. | Versteckte Dateien zeigen oder verbergen |
| Tippen | Ordner filtern; Rücktaste kürzt, Esc löscht den Filter. Ist das Suchfeld offen, geht das Getippte ins Suchfeld |
| ⌘F | Suchen: öffnet das Suchfeld rechts in der Titelzeile (auch das ⌕ dort) |
| ↓, Return im Suchfeld | Ersten Treffer markieren, die Liste hat den Fokus; nichts öffnet sich |
| Esc in der Suche | Suche beenden, der Ordner erscheint mit der Auswahl von vorher (im Feld und in der Liste) |
| Pos1, Ende | Erste und letzte Zeile |
| ⌘A | Alles auswählen |
| ⌘H, ⌥⌘H, ⌘Q | Ausblenden, Andere ausblenden, Beenden |

Ohne Kürzel stehen „Als ZIP packen“, „Entpacken“ und „Im Ordner zeigen“ im Menü „Ablage“ und im Kontextmenü („Im Ordner zeigen“ dort nur in einer Suche).

## Messwerte

`scripts/measure.sh` prüft die Geschwindigkeitsziele mit dem Release-Build in einem echten Fenster. Es legt dafür Ordner mit erfundenen, leeren Dateien, einen Suchbaum und 10.000 kleine Dateien zum Packen in einem eigenen Ordner unter `$TMPDIR` an und räumt sie danach weg. Der Suchbaum hat drei Ebenen zu je zehn Ordnern, also 1.111 Ordner, und in den 1.000 Ordnern der untersten Ebene je 100 leere Dateien, zusammen 100.000; er wird einmal angelegt, das dauert einige Sekunden, und zählt nicht zur Messung. Die Einstellungen des Nutzers bleiben unberührt. Die Fenster erscheinen kurz auf dem Bildschirm, weil sich Bildzeiten ohne sichtbares Fenster nicht messen lassen. Bei gesperrtem oder schlafendem Bildschirm meldet das Skript das und gibt keine Zahlen aus, auch wenn der Bildschirm erst mitten in der Messung sperrt. Das Skript braucht eine gesetzte `TMPDIR`. Exitcode: 0 alle Ziele erreicht, 1 ein Median verfehlt sein Ziel, 2 Bildschirm nicht nutzbar, 3 Fehler (auch ein fehlgeschlagener Bau).

Bedingungen: Alle Ordner liegen warm im Dateisystem-Cache (eben angelegt und mehrfach gelesen); ein Ordner, der seit dem Start des Macs nicht gelesen wurde, braucht länger. Typ- und Ordner-Symbole sind im Cache, die echten Symbole von Ordnern und Paketen können später nachkommen (erst ein Platzhalter) und sind in der Zeit nicht enthalten. Die Filterzeit und die Zeit eines Tastendrucks im Suchfeld beginnen, wenn der Text in der App ankommt, nicht beim Tastendruck. Der App-Start misst den direkten Aufruf des Programms, ohne LaunchServices, mit drei erfundenen Favoriten in der Seitenleiste.

Gemessen heißt: Zeilen angeordnet, dargestellt und an den Render-Server übergeben. Was GPU und Bildschirm danach brauchen, ist nicht enthalten.

Ziele: Ordner mit 700 Dateien unter 50 ms, mit 10.000 Dateien unter 100 ms (jeweils bis gezeichnet, Median), Tastendruck im Filter bei 10.000 Dateien unter 16 ms, Scrollen bei 10.000 Dateien mit einem mittleren Bild unter 16,7 ms, Scrollen bei 100.000 Dateien ohne Aussetzer (drei Läufe mit je 100 Seiten; der Median der längsten Bilder je Lauf unter 16,7 ms), Umbenennen bei 10.000 Dateien unter 100 ms (von der Übernahme des Textes im Feld, nicht vom Tastendruck, bis die Zeile mit dem neuen Namen gezeichnet ist; Zentrale, Watcher und Lesen im Hintergrund sind dabei, soweit die Liste darauf wartet), Start bis zum Fenster mit Liste unter 500 ms, im Leerlauf weniger als 0,1 s CPU-Zeit in 10 s. Öffnen und Filter bei 100.000 Dateien werden nur zur Information mitgemessen. Dazu kommen die Ziele der Stufe 3: Suche bis zum ersten Treffer unter 250 ms (vom Text im Feld bis die erste Trefferzeile gezeichnet ist, die 0,1 s Wartezeit vor dem Suchlauf eingeschlossen; im Suchbaum liegt der Treffer im zuerst gelesenen Ordner der untersten Ebene), Suche bis fertig unter 500 ms (vom Text bis die Liste den Treffer zeigt und gezeichnet hat; der einzige Treffer liegt im zuletzt gelesenen Ordner, also nach allen anderen Ordnern), Tastendruck im Suchfeld während einer Suche unter 16 ms (die Taste kommt, während die Suche laut Anzeige noch läuft; Läufe, in denen sie schon fertig war, zählen nicht. Gemessen wird bis die bisherigen Treffer mit dem neuen Text im Feld gezeichnet sind, nicht bis zu den Treffern des neuen Textes) und im Leerlauf mit 99.998 Suchergebnissen weniger als 0,1 s CPU-Zeit des Messprozesses in 10 s (3 s nach dem Ende der Suche; in der Zeit läuft sonst nichts im Messwerkzeug). Packen und Entpacken von 10.000 kleinen Dateien (100 Ordner zu je 100 Dateien von etwa 1 KB) werden nur zur Information gemessen, mit den echten Aufträgen der App, vom Aufruf bis zur Meldung des Endes, je fünf Läufe nach einem Vorlauf; Archiv und entpackter Ordner werden nach jedem Lauf entfernt. Jedes Ziel zählt für den Exitcode, ausgenommen die Zeilen, die nur zur Information mitgemessen werden; „Bild“ meint die eigene Arbeit der App, ohne GPU und Bildschirm. Schlägt eine Zeile der Stufe 3 fehl, geht der Lauf weiter: Sie steht in der Tabelle als „keine Messung“ (oder mit „n von m“ Läufen, wenn nur ein Teil zählt), der Grund steht darunter, und nur eine Zeile mit Ziel ohne jeden Wert macht den Exitcode 3.

Messwerte vom 19.12.2026 (Stand vor Stufe 3) auf einem M1 Ultra, ein Lauf auf einem stark ausgelasteten Rechner (Load Average 10 bis 15). Zwei Ziele sind in diesem Lauf verfehlt:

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

Messwerte der Stufe 3 (Suchen, Packen, Entpacken) vom 21.12.2026 auf demselben Rechner, ein Lauf, während andere Programme ihn stark auslasteten (Load Average 6 bis 7):

| Vorgang | Ziel | Median |
|---|---|---|
| Suche, erster Treffer, 100.000 Dateien in 1.111 Ordnern | < 250 ms | 129,9 ms |
| Suche bis fertig, 100.000 Dateien | < 500 ms | 319,2 ms |
| Tastendruck im Suchfeld während einer Suche | < 16 ms | 3,8 ms |
| Leerlauf mit Suchergebnissen, CPU-Zeit in 10 s | < 0,1 s | 11,13 s (verfehlt) |
| Packen, 10.000 kleine Dateien | Information | 586,2 ms |
| Entpacken, dieselben | Information | 1.654,6 ms |

Im selben Lauf lagen Öffnen, Scrollen, Umbenennen und App-Start im Ziel; der Filter brauchte 23,9 ms je Tastendruck (verfehlt, am 19.12. 11,7 ms) und der Leerlauf 0,53 s. Der Leerlauf mit Suchergebnissen ließ sich ohne Fenster nicht nachstellen: Dort braucht die App nach der Suche 0,005 s in 5 s, ohne Dateiereignisse, neuen Suchlauf oder neues Anordnen der Liste. Die wahrscheinlichste, nicht belegte Ursache ist ein anderes Programm, das das Fenster über die Bedienungshilfen abfragt: Ein vollständiger Gang durch die Bedienungshilfen-Elemente einer sichtbaren Liste mit 100.000 Treffern dauert über eine Minute.

Während der Messung den Mac nicht benutzen: Das Messfenster liegt vorn und nimmt Klicks an. Der Leerlauf-Wert steigt (beobachtet: bis 0,8 s), wenn ein anderes Programm die App laufend über die Bedienungshilfen abfragt. Das ist keine Arbeit der App, lässt sich in der Messung aber nicht abziehen.

## Tests

```
swift test
```

Dieselben Tests laufen bei jedem Push und jedem Pull Request auf GitHub (`.github/workflows/tests.yml`).

Packen und Entpacken werden mit den Systemwerkzeugen `unzip`, `zipinfo`, `zip` und `ditto` gegengeprüft, nur auf eigenen Testdateien. Der Test mit einer dünn besetzten Datei von 5 GB (ZIP64) läuft nur mit der Umgebungsvariable `FINDERCHEN_LARGE_TESTS=1`.

Die Tests legen ihre Daten in temporären Ordnern an und fassen weder Standardprogramme noch Papierkorb oder eigene Einstellungen an. Die Tests mit echten Laufwerken (Disk-Images, die sie selbst anlegen) sind abgeschaltet und laufen nur mit der Umgebungsvariable `FINDERCHEN_DISK_TESTS=1`.

## Releases

Ein gepushtes Tag `v1.2.3` legt auf GitHub ein Release an (`.github/workflows/release.yml`). Den Text baut `scripts/release-text.sh` aus den Commits seit dem letzten Release: `feat` als „New“, `fix` als „Fixed“. Eine gebaute App hängt nicht daran.

## Lizenz

Copyright (c) 2026 Johannes Erchen

finderchen steht unter der [GNU General Public License, Version 3](LICENSE). Du darfst den Code nutzen, ändern und weitergeben. Wer eine Version weitergibt, auch eine geänderte, muss ihren Quellcode unter derselben Lizenz mitgeben. Es gibt keine Gewährleistung.
