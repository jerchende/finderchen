import AppKit
import CoreGraphics
import Foundation
@_spi(Measure) import FinderchenUI

// finderchen-bench: measures the speed targets in a real window. Started by scripts/measure.sh.
//
//   finderchen-bench prepare <dir>           makes the folders and settings in <dir>
//   finderchen-bench run <dir> <app> [runs]  measures and prints the table
//
// <dir> must be a directory called finderchen-measure-* below the temporary folder; the script
// that made it removes it. Exit code: 0 all targets met, 1 a median misses its target, 2 the
// screen could not be measured (locked, asleep, window covered), 3 error.

func say(_ text: String) { print(text); fflush(stdout) }

func fail(_ text: String, code: Int32 = 3) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(code)
}

/// Only for trying out the tool itself while the screen is locked: the numbers are marked invalid
/// and the exit code stays 2.
let ignoresLock = ProcessInfo.processInfo.environment["FINDERCHEN_BENCH_IGNORE_LOCK"] == "1"
var lockWasIgnored = false

/// Frame times mean nothing when the screen is locked or asleep: nothing is drawn then.
func screenProblem() -> String? {
    if ignoresLock {
        lockWasIgnored = true
        return nil
    }
    if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
        if (session["CGSSessionScreenIsLocked"] as? Bool) == true { return "Der Bildschirm ist gesperrt." }
        if (session["kCGSSessionOnConsoleKey"] as? Bool) == false { return "Die Sitzung ist nicht aktiv." }
    }
    if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return "Der Bildschirm schläft." }
    return nil
}

/// Called between the individual measurements: a screen that locks or sleeps in the middle of a
/// run makes everything measured so far meaningless, so no numbers are reported then.
func ensureScreen() {
    if let problem = screenProblem() {
        say("Keine Messung: \(problem) Der Bildschirm war während der Messung nicht nutzbar, die Zahlen sind nicht gültig.")
        exit(ExitCode.screenUnusable)
    }
}

func format(_ value: Double) -> String {
    String(format: "%.1f", value).replacingOccurrences(of: ".", with: ",")
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else { fail("Aufruf: finderchen-bench prepare <dir> | run <dir> <app> [runs]") }
let base = URL(fileURLWithPath: arguments[2], isDirectory: true)
if let problem = Fixtures.validate(base) { fail(problem) }

if arguments[1] == "prepare" {
    do { try Fixtures.prepare(base) } catch { fail("Vorbereiten fehlgeschlagen: \(error)") }
    exit(0)
}
guard arguments[1] == "run", arguments.count >= 4 else { fail("Unbekannter Befehl") }
let appURL = URL(fileURLWithPath: arguments[3])
let runs = max(arguments.count > 4 ? Int(arguments[4]) ?? 20 : 20, 20)
let startRuns = max(runs / 2, 10)

if let problem = screenProblem() {
    say("Keine Messung: \(problem) Frame-Zeiten wären bedeutungslos. Bildschirm entsperren und noch einmal starten.")
    exit(2)
}

// Ctrl-C or kill: the app we started must not stay behind.
signal(SIGINT) { _ in
    if AppRun.launching { AppRun.signalled = SIGINT; return }
    if AppRun.current > 0 { kill(AppRun.current, SIGTERM) }
    _exit(130)
}
signal(SIGTERM) { _ in
    if AppRun.launching { AppRun.signalled = SIGTERM; return }
    if AppRun.current > 0 { kill(AppRun.current, SIGTERM) }
    _exit(143)
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
application.finishLaunching()
// A window that is not in front must not be slowed down by App Nap, and the display stays awake.
let activity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "finderchen speed measurement")
_ = activity

@MainActor
func measureWindow() -> [Row] {
    let browser = MeasuredBrowser(
        supportDirectory: Fixtures.supportDirectory(base, name: "support-ui"),
        folder: Fixtures.folder(base, count: 700, second: true))
    browser.show()
    browser.settle(0.5)
    guard browser.isVisibleOnScreen || ignoresLock else {
        say("Keine Messung: Das Fenster ist nicht sichtbar (verdeckt oder Bildschirm aus).")
        exit(2)
    }
    var rows: [Row] = []

    func openSeries(count: Int, target: Double?, targetText: String) {
        let first = Fixtures.folder(base, count: count, second: false)
        let second = Fixtures.folder(base, count: count, second: true)
        var series = Series()
        for index in 0..<(3 + runs) {
            ensureScreen()
            browser.settle(0.1)
            // Alternating between two folders of the same size: every open shows new rows.
            guard let time = browser.open(index % 2 == 0 ? first : second) else { fail("Ordner öffnet nicht") }
            if index >= 3 { series.add(time) }
        }
        let name = "Öffnen, \(count.formatted(.number.grouping(.automatic).locale(Locale(identifier: "de_DE")))) Dateien"
        rows.append(Row(name: name, target: target, targetText: targetText, unit: "ms", series: series, runs: runs))
    }

    func filterSeries(count: Int, target: Double?, targetText: String) {
        _ = browser.open(Fixtures.folder(base, count: count, second: false))
        let characters = ["7", "3", "9", "1"]
        var series = Series()
        for index in 0..<(3 + runs) {
            ensureScreen()
            browser.settle(0.05)
            let time = browser.type(characters[index % characters.count])
            if index >= 3 { series.add(time) }
            browser.clearFilter()
        }
        rows.append(Row(
            name: "Filter, Tastendruck, \(count.formatted(.number.grouping(.automatic).locale(Locale(identifier: "de_DE")))) Dateien",
            target: target, targetText: targetText, unit: "ms", series: series, runs: runs))
    }

    /// 100 pages of Page Down per run, from the top; every page is one frame.
    /// `longestPerRun` false: all frames form one series, the target is held against its median.
    /// `longestPerRun` true: each run counts with its longest frame, the target is held against
    /// the median of those (no hiccups in most runs).
    func scrollSeries(count: Int, runs scrollRuns: Int, longestPerRun: Bool, target: Double?, targetText: String) {
        _ = browser.open(Fixtures.folder(base, count: count, second: false))
        var frames = Series()
        var perRun: [[Double]] = []
        for index in 0..<(1 + scrollRuns) {
            browser.scrollToTop()
            browser.settle(0.05)
            var run: [Double] = []
            for _ in 0..<100 {
                ensureScreen()
                run.append(browser.pageDown())
            }
            if browser.scrollOffset < 2_000 { fail("Page Down bewegt die Liste nicht: nichts gemessen") }
            // The first run is a warm-up.
            if index >= 1 {
                perRun.append(run)
                for time in run { frames.add(time) }
            }
        }
        let size = count.formatted(.number.grouping(.automatic).locale(Locale(identifier: "de_DE")))
        rows.append(Row(
            name: longestPerRun ? "Scrollen, 100 Seiten, \(size) Dateien, längstes Bild" : "Scrollen, 100 Seiten, \(size) Dateien",
            target: target, targetText: targetText, unit: "ms",
            series: longestPerRun ? Series.longestFrames(ofRuns: perRun) : frames, runs: scrollRuns))
    }

    /// One file of the folder gets a new name and then its old one again, each time from Return in the field until the
    /// row with the new name is drawn in place.
    func renameSeries(count: Int, target: Double?, targetText: String) {
        _ = browser.open(Fixtures.renameFolder(base, count: count))
        browser.settle(0.1)
        guard let original = browser.rowName(at: count / 2) else { fail("Umbenennen: die Zeile fehlt") }
        let dot = original.lastIndex(of: ".") ?? original.endIndex
        let renamed = String(original[..<dot]) + " neu" + String(original[dot...])
        var series = Series()
        for index in 0..<(3 + runs) {
            ensureScreen()
            browser.settle(0.1)
            let (old, new) = index % 2 == 0 ? (original, renamed) : (renamed, original)
            guard let time = browser.rename(old, to: new) else { fail("Umbenennen: der neue Name erscheint nicht in der Liste") }
            if index >= 3 { series.add(time) }
        }
        rows.append(Row(
            name: "Umbenennen bis neu gezeichnet, \(count.formatted(.number.grouping(.automatic).locale(Locale(identifier: "de_DE")))) Dateien",
            target: target, targetText: targetText, unit: "ms", series: series, runs: runs))
    }

    /// Searches in the tree of 100.000 files in 1.111 folders, each from the text in the field to the drawn hit(s), the
    /// pause before the scan included. The window is in the tree's start folder; every run ends its search.
    func searchSeries(_ spec: RowSpec, text: String, value: ((first: Double, finished: Double)) -> Double) {
        var series = Series()
        for index in 0..<(3 + runs) {
            ensureScreen()
            browser.settle(0.1)
            guard let times = browser.search(text) else { fail("Suche nach „\(text)“ liefert nichts oder wird nicht fertig") }
            if browser.hitCount != 1 { fail("Suche nach „\(text)“: \(browser.hitCount) Treffer statt einem") }
            if index >= 3 { series.add(value(times)) }
            if !browser.endSearch() { fail("Die Suche endet nicht") }
        }
        rows.append(spec.row(series, runs: runs))
    }

    /// One character typed while the scan of all 100.000 files still reads. A run in which the scan was over before the
    /// key came is not counted and made again; if that happens too often the tool stops, since nothing was measured.
    func searchKeySeries() {
        var series = Series()
        var index = 0
        var tooLate = 0
        while series.values.count < runs {
            ensureScreen()
            browser.settle(0.05)
            guard browser.beginSearch(Fixtures.commonName) != nil else { fail("Suche nach „\(Fixtures.commonName)“ liefert nichts") }
            if browser.isSearchRunning {
                let time = browser.typeInSearch(" ")
                // The first three runs are a warm-up.
                if index >= 3 { series.add(time) }
                index += 1
            } else {
                tooLate += 1
                if tooLate > runs { fail("Die Suche war bei jedem Tastendruck schon fertig: nichts gemessen") }
            }
            if !browser.endSearch() { fail("Die Suche endet nicht") }
        }
        rows.append(SearchRows.key.row(series, runs: runs))
    }

    /// The window shows all hits of the search; after it settles, the CPU time of this process over ten seconds. Nothing
    /// else of the tool runs then.
    func searchIdleRow() {
        ensureScreen()
        guard browser.search(Fixtures.commonName) != nil, browser.hitCount > 99_000 else { fail("Leerlauf: die Suche zeigt nicht alle Treffer") }
        browser.settle(3)
        guard let used = browser.idleCPU(seconds: 10) else { fail("Leerlauf mit Suchergebnissen: kein CPU-Wert") }
        var series = Series()
        series.add(used)
        if !browser.endSearch() { fail("Die Suche endet nicht") }
        rows.append(SearchRows.idle.row(series, runs: 1))
    }

    /// Packs the folder of 10.000 small files with the real job of the queue and unpacks the archive again, both from the
    /// call until the center reports the end. Only information. Each run removes what it made; the first is a warm-up.
    func archiveSeries(archiveRuns: Int) {
        let manager = FileManager.default
        let source: URL
        do { source = try Fixtures.archiveSource(base) } catch { fail("Packen: Ordner nicht angelegt: \(error)") }
        var packing = Series()
        var unpacking = Series()
        for index in 0..<(1 + archiveRuns) {
            ensureScreen()
            browser.settle(0.1)
            guard let packed = browser.pack(source) else { fail("Packen schlägt fehl") }
            guard let unpacked = browser.unpack(packed.archive) else { fail("Entpacken schlägt fehl") }
            if index == 0 {
                let count = manager.enumerator(at: unpacked.result, includingPropertiesForKeys: [.isRegularFileKey])?
                    .compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile } }
                    .filter { $0 }.count
                if count != 10_000 { fail("Entpacken: \(count ?? 0) Dateien statt 10.000") }
            }
            do {
                try manager.removeItem(at: unpacked.result)
                try manager.removeItem(at: packed.archive)
            } catch { fail("Aufräumen nach dem Packen schlägt fehl: \(error)") }
            if index >= 1 {
                packing.add(packed.milliseconds)
                unpacking.add(unpacked.milliseconds)
            }
        }
        rows.append(SearchRows.pack.row(packing, runs: archiveRuns))
        rows.append(SearchRows.unpack.row(unpacking, runs: archiveRuns))
    }

    openSeries(count: 700, target: 50, targetText: "< 50 ms")
    openSeries(count: 10_000, target: 100, targetText: "< 100 ms")
    filterSeries(count: 10_000, target: 16, targetText: "< 16 ms")
    scrollSeries(count: 10_000, runs: runs, longestPerRun: false, target: 16.7, targetText: "< 16,7 ms")
    renameSeries(count: 10_000, target: 100, targetText: "< 100 ms")
    openSeries(count: 100_000, target: nil, targetText: "Information")
    filterSeries(count: 100_000, target: nil, targetText: "Information")
    scrollSeries(count: 100_000, runs: 3, longestPerRun: true, target: 16.7, targetText: "< 16,7 ms")
    let tree: URL
    do { tree = try Fixtures.tree(base) } catch { fail("Suchbaum nicht angelegt: \(error)") }
    _ = browser.open(tree)
    searchSeries(SearchRows.first, text: Fixtures.firstHit, value: { $0.first })
    searchSeries(SearchRows.finished, text: Fixtures.lastHit, value: { $0.finished })
    searchKeySeries()
    searchIdleRow()
    archiveSeries(archiveRuns: 5)
    if !browser.isVisibleOnScreen && !ignoresLock {
        say("Keine Messung: Das Fenster war während der Messung verdeckt.")
        exit(2)
    }
    browser.close()
    return rows
}

@MainActor
func measureApp() -> [Row] {
    let support = Fixtures.supportDirectory(base, name: "support-app")
    var start = Series()
    var beforeMain = Series()
    // The first start is a warm-up for the system's caches and is dropped below.
    for _ in 0..<(1 + startRuns) {
        ensureScreen()
        guard let run = AppRun(app: appURL, supportDirectory: support), let result = run.result else {
            fail("Die App startet nicht oder meldet kein gezeichnetes Fenster.")
        }
        run.stop()
        start.add(result.untilDrawn)
        beforeMain.add(result.beforeMain)
    }
    start.values.removeFirst()
    beforeMain.values.removeFirst()

    // Idle: after the start settles, the CPU time the process uses over ten seconds.
    var idle = Series()
    ensureScreen()
    if let run = AppRun(app: appURL, supportDirectory: support) {
        let settled = Date().addingTimeInterval(3)
        while Date() < settled { RunLoop.current.run(mode: .default, before: settled) }
        let before = run.cpuSeconds
        let end = Date().addingTimeInterval(10)
        while Date() < end { RunLoop.current.run(mode: .default, before: end) }
        if let before, let after = run.cpuSeconds { idle.add(after - before) }
        run.stop()
    }
    if idle.values.isEmpty { fail("Leerlauf: kein CPU-Wert (App startet nicht oder Prozess nicht lesbar).") }
    return [
        Row(name: "App-Start bis Fenster mit Liste", target: 500, targetText: "< 500 ms", unit: "ms", series: start, runs: startRuns),
        Row(name: "  davon bis main (vor dem Code der App)", target: nil, targetText: "Information", unit: "ms", series: beforeMain, runs: startRuns),
        Row(name: "Leerlauf, CPU-Zeit in 10 s", target: 0.1, targetText: "< 0,1 s", unit: "s", series: idle, runs: 1),
    ]
}

let rows = MainActor.assumeIsolated { measureWindow() + measureApp() }

ensureScreen()

func pad(_ text: String, _ width: Int, right: Bool = false) -> String {
    let fill = String(repeating: " ", count: max(width - text.count, 0))
    return right ? fill + text : text + fill
}

say("")
if lockWasIgnored { say("UNGÜLTIG: Messung ohne Prüfung des Bildschirms (nur ein Test des Werkzeugs).") }
say(pad("Vorgang", 58) + pad("Ziel", 14) + pad("Median", 12, right: true) + pad("Maximum", 12, right: true) + pad("Läufe", 10, right: true))
for row in rows {
    let digits = row.unit == "s" ? 2 : 1
    func value(_ number: Double) -> String {
        String(format: "%.\(digits)f", number).replacingOccurrences(of: ".", with: ",") + " " + row.unit
    }
    let runsText = row.name.hasPrefix("Scrollen") ? "\(row.runs) x 100" : "\(row.runs)"
    say(pad(row.name, 58) + pad(row.targetText, 14) + pad(value(row.series.median), 12, right: true)
        + pad(value(row.series.maximum), 12, right: true) + pad(runsText, 10, right: true)
        + (row.missed ? "  VERFEHLT" : ""))
}
say("")
say("Bedingungen: Alle Ordner liegen warm im Dateisystem-Cache (eben angelegt und mehrfach gelesen); ein Ordner, der seit dem Start des Macs nicht gelesen wurde, braucht länger.")
say("Typ- und Ordner-Symbole sind im Cache; echte Symbole von Ordnern und Paketen können später nachkommen. Die Filterzeit beginnt, wenn der Text in der App ankommt, nicht beim Tastendruck.")
say("Umbenennen läuft von der Übernahme des Textes im Feld (nicht vom Tastendruck) bis die Zeile mit dem neuen Namen in der Liste gezeichnet ist, mit Zentrale, Watcher und Lesen im Hintergrund, soweit die Liste darauf wartet; das Feld öffnen und tippen zählt nicht.")
say("Suchen: Der Baum hat 1.111 Ordner und 100.000 leere Dateien; er wird einmal angelegt und zählt nicht. „Erster Treffer“ und „bis fertig“ laufen vom Text im Feld (die 0,1 s Wartezeit vor dem Suchlauf sind enthalten) bis die Zeile des Treffers beziehungsweise die letzte Trefferzeile gezeichnet ist; die Datei des ersten Treffers liegt im zuerst gelesenen Ordner der dritten Ebene, die des letzten im zuletzt gelesenen.")
say("Der Tastendruck im Suchfeld kommt, während der Suchlauf über alle 100.000 Dateien noch liest; Läufe, in denen er schon fertig war, zählen nicht. Der Leerlauf mit Suchergebnissen ist die CPU-Zeit dieses Prozesses in 10 s, 3 s nachdem die 99.998 Treffer stehen; in der Zeit läuft sonst nichts im Werkzeug.")
say("Packen und Entpacken: die Aufträge der App (eine Warteschlange), 10.000 Dateien zu etwa 1 KB in 100 Ordnern; vom Aufruf bis zur Meldung des Endes, je 5 Läufe nach einem Vorlauf; nur Information. Archiv und entpackter Ordner werden nach jedem Lauf entfernt.")
say("Der App-Start misst den direkten Aufruf des Programms, ohne LaunchServices, mit drei erfundenen Favoriten in der Seitenleiste.")
say("Gezeichnet heißt: Zeilen angeordnet, dargestellt und die Transaktion abgeschickt. Nicht enthalten: GPU und Bildschirm.")
say("Beim Scrollen mit 10.000 Dateien gilt das Ziel dem mittleren Bild; das längste Bild steht unter Maximum, ohne Grenze.")
say("Beim Scrollen mit 100.000 Dateien zählt je Lauf (100 Seiten) das längste Bild; das Ziel gilt dem Median dieser drei Werte, Maximum ist der schlechteste Lauf. Öffnen und Filter bei 100.000 Dateien sind nur Information.")
exit(ExitCode.of(rows: rows, screenWasUnusable: lockWasIgnored))
