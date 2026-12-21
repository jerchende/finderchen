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

/// The rows measured so far, so that a run that has to stop (screen locked, window covered) still shows them.
var rows: [Row] = []

/// The table and the notes about rows that did not run through. `invalid`: why the numbers cannot be trusted.
func printResults(_ shown: [Row], invalid: String? = nil) {
    say("")
    if let invalid { say("UNGÜLTIG: \(invalid)") }
    say(Row.header)
    for row in shown { say(row.tableLine) }
    let problems = Row.problemLines(shown)
    if !problems.isEmpty {
        say("")
        say("Nicht durchgelaufen:")
        for line in problems { say("  " + line) }
    }
}

/// Called between the individual measurements: a screen that locks or sleeps in the middle of a
/// run makes everything measured so far meaningless, so no numbers are reported then.
func ensureScreen() {
    if let problem = screenProblem() {
        say("Keine Messung: \(problem) Der Bildschirm war während der Messung nicht nutzbar, die Zahlen sind nicht gültig.")
        if !rows.isEmpty { printResults(rows, invalid: "Der Bildschirm war nicht nutzbar; was bis dahin gemessen war, steht hier nur zur Ansicht.") }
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

    /// A failure in one of the rows of stage 3 ends that row, not the run: the row keeps the values it has and says why,
    /// and the next row starts clean.
    struct RowFailure: Error { var text: String }

    var tree: URL?
    var treeProblem = "Suchbaum nicht angelegt"
    do { tree = try Fixtures.tree(base) } catch { treeProblem = "Suchbaum nicht angelegt: \(error)" }

    /// The window shows the tree's start folder again, with no search.
    func openTree() throws {
        guard let tree else { throw RowFailure(text: treeProblem) }
        if !browser.endSearch(timeout: 5) { throw RowFailure(text: "Die Suche endet nicht") }
        guard browser.open(tree) != nil else { throw RowFailure(text: "Suchbaum öffnet nicht") }
    }

    /// Runs `body` into the series of `specs`; a failure is noted in their rows, and the window is made ready for the next.
    func guarded(_ specs: [(RowSpec, Int)], _ body: (inout [Series]) throws -> Void) {
        var series = specs.map { _ in Series() }
        var problem: String?
        do { try openTree(); try body(&series) } catch let failure as RowFailure { problem = failure.text } catch {
            problem = "\(error)"
        }
        for (index, (spec, planned)) in specs.enumerated() {
            rows.append(spec.row(series[index], runs: planned, problem: problem))
        }
        if problem != nil {
            _ = browser.endSearch(timeout: 5)
            if let tree { _ = browser.open(tree) }
        }
    }

    /// Searches in the tree of 100.000 files in 1.111 folders, each from the text in the field to the drawn hit(s), the
    /// pause before the scan included. Every run ends its search.
    func searchSeries(_ spec: RowSpec, text: String, value: @escaping ((first: Double, finished: Double)) -> Double) {
        guarded([(spec, runs)]) { all in
            for index in 0..<(3 + runs) {
                ensureScreen()
                browser.settle(0.1)
                guard let times = browser.search(text) else { throw RowFailure(text: "Suche nach „\(text)“ liefert nichts oder wird nicht fertig") }
                if browser.hitCount != 1 { throw RowFailure(text: "Suche nach „\(text)“: \(browser.hitCount) Treffer statt einem") }
                if index >= 3 { all[0].add(value(times)) }
                if !browser.endSearch() { throw RowFailure(text: "Die Suche endet nicht") }
            }
        }
    }

    /// One character typed while the scan of all 100.000 files still reads (as far as the display says so). The time runs
    /// until the hits of the text before are drawn with the new text in the field. A run in which the scan was over
    /// before the key came is not counted and made again; past `runs` such runs the row stops with the values it has.
    func searchKeySeries() {
        guarded([(SearchRows.key, runs)]) { all in
            var index = 0
            var tooLate = 0
            while all[0].values.count < runs {
                ensureScreen()
                browser.settle(0.05)
                guard browser.beginSearch(Fixtures.commonName) != nil else { throw RowFailure(text: "Suche nach „\(Fixtures.commonName)“ liefert nichts") }
                if browser.isSearchRunning {
                    let time = browser.typeInSearch(" ")
                    // The first three runs are a warm-up.
                    if index >= 3 { all[0].add(time) }
                    index += 1
                } else {
                    tooLate += 1
                    if tooLate > runs { throw RowFailure(text: "Der Suchlauf war bei \(tooLate) Tastendrücken schon fertig; der Wert beruht auf den Läufen, die zählten") }
                }
                if !browser.endSearch() { throw RowFailure(text: "Die Suche endet nicht") }
            }
        }
    }

    /// The window shows all hits of the search; after it settles, the CPU time of this process over ten seconds. Nothing
    /// else of the tool runs then.
    func searchIdleRow() {
        guarded([(SearchRows.idle, 1)]) { all in
            ensureScreen()
            guard browser.search(Fixtures.commonName) != nil, browser.hitCount > 99_000 else { throw RowFailure(text: "die Suche zeigt nicht alle Treffer") }
            browser.settle(3)
            guard let used = browser.idleCPU(seconds: 10) else { throw RowFailure(text: "kein CPU-Wert") }
            all[0].add(used)
            if !browser.endSearch() { throw RowFailure(text: "Die Suche endet nicht") }
        }
    }

    /// Packs the folder of 10.000 small files with the real job of the queue and unpacks the archive again, both from the
    /// call until the center reports the end. Only information. Each run removes what it made; the first is a warm-up.
    func archiveSeries(archiveRuns: Int) {
        let manager = FileManager.default
        guarded([(SearchRows.pack, archiveRuns), (SearchRows.unpack, archiveRuns)]) { all in
            let source: URL
            do { source = try Fixtures.archiveSource(base) } catch { throw RowFailure(text: "Ordner nicht angelegt: \(error)") }
            for index in 0..<(1 + archiveRuns) {
                ensureScreen()
                browser.settle(0.1)
                guard let packed = browser.pack(source) else { throw RowFailure(text: "Packen schlägt fehl") }
                guard let unpacked = browser.unpack(packed.archive) else {
                    try? manager.removeItem(at: packed.archive)
                    throw RowFailure(text: "Entpacken schlägt fehl")
                }
                defer {
                    try? manager.removeItem(at: unpacked.result)
                    try? manager.removeItem(at: packed.archive)
                }
                if index == 0 {
                    let count = manager.enumerator(at: unpacked.result, includingPropertiesForKeys: [.isRegularFileKey])?
                        .compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile } }
                        .filter { $0 }.count
                    if count != 10_000 { throw RowFailure(text: "Entpacken: \(count ?? 0) Dateien statt 10.000") }
                }
                if index >= 1 {
                    all[0].add(packed.milliseconds)
                    all[1].add(unpacked.milliseconds)
                }
            }
        }
    }

    openSeries(count: 700, target: 50, targetText: "< 50 ms")
    openSeries(count: 10_000, target: 100, targetText: "< 100 ms")
    filterSeries(count: 10_000, target: 16, targetText: "< 16 ms")
    scrollSeries(count: 10_000, runs: runs, longestPerRun: false, target: 16.7, targetText: "< 16,7 ms")
    renameSeries(count: 10_000, target: 100, targetText: "< 100 ms")
    openSeries(count: 100_000, target: nil, targetText: "Information")
    filterSeries(count: 100_000, target: nil, targetText: "Information")
    scrollSeries(count: 100_000, runs: 3, longestPerRun: true, target: 16.7, targetText: "< 16,7 ms")
    searchSeries(SearchRows.first, text: Fixtures.firstHit, value: { $0.first })
    searchSeries(SearchRows.finished, text: Fixtures.lastHit, value: { $0.finished })
    searchKeySeries()
    searchIdleRow()
    archiveSeries(archiveRuns: 5)
    if !browser.isVisibleOnScreen && !ignoresLock {
        say("Keine Messung: Das Fenster war während der Messung verdeckt.")
        printResults(rows, invalid: "Das Fenster war verdeckt; die Zeiten stehen hier nur zur Ansicht.")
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
    var startProblem: String?
    // The first start is a warm-up for the system's caches and is dropped below.
    for _ in 0..<(1 + startRuns) {
        ensureScreen()
        guard let run = AppRun(app: appURL, supportDirectory: support), let result = run.result else {
            startProblem = "Die App startet nicht oder meldet kein gezeichnetes Fenster."
            break
        }
        run.stop()
        start.add(result.untilDrawn)
        beforeMain.add(result.beforeMain)
    }
    if !start.values.isEmpty {
        start.values.removeFirst()
        beforeMain.values.removeFirst()
    }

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
    let idleProblem = idle.values.isEmpty ? "kein CPU-Wert (die App startet nicht oder der Prozess ist nicht lesbar)." : nil
    let startShort = startProblem ?? (start.values.count < startRuns ? "weniger Läufe als geplant." : nil)
    return [
        Row(name: "App-Start bis Fenster mit Liste", target: 500, targetText: "< 500 ms", unit: "ms", series: start, runs: startRuns, problem: startShort),
        Row(name: "  davon bis main (vor dem Code der App)", target: nil, targetText: "Information", unit: "ms", series: beforeMain, runs: startRuns, problem: startShort),
        Row(name: "Leerlauf, CPU-Zeit in 10 s", target: 0.1, targetText: "< 0,1 s", unit: "s", series: idle, runs: 1, problem: idleProblem),
    ]
}

let allRows = MainActor.assumeIsolated { measureWindow() + measureApp() }

ensureScreen()

printResults(allRows, invalid: lockWasIgnored ? "Messung ohne Prüfung des Bildschirms (nur ein Test des Werkzeugs)." : nil)
say("")
say("Bedingungen: Alle Ordner liegen warm im Dateisystem-Cache (eben angelegt und mehrfach gelesen); ein Ordner, der seit dem Start des Macs nicht gelesen wurde, braucht länger.")
say("Typ- und Ordner-Symbole sind im Cache; echte Symbole von Ordnern und Paketen können später nachkommen. Die Filterzeit beginnt, wenn der Text in der App ankommt, nicht beim Tastendruck.")
say("Umbenennen läuft von der Übernahme des Textes im Feld (nicht vom Tastendruck) bis die Zeile mit dem neuen Namen in der Liste gezeichnet ist, mit Zentrale, Watcher und Lesen im Hintergrund, soweit die Liste darauf wartet; das Feld öffnen und tippen zählt nicht.")
say("Suchen: Der Baum hat 1.111 Ordner und 100.000 leere Dateien; er wird einmal angelegt und zählt nicht. „Erster Treffer“ und „bis fertig“ laufen vom Text im Feld (die 0,1 s Wartezeit vor dem Suchlauf sind enthalten) bis die Zeile des Treffers beziehungsweise die letzte Trefferzeile gezeichnet ist; die Datei des ersten Treffers liegt im zuerst gelesenen Ordner der dritten Ebene, die des letzten im zuletzt gelesenen.")
say("Der Tastendruck im Suchfeld kommt, während die Suche laut Anzeige noch läuft; Läufe, in denen sie schon fertig war, zählen nicht. Gemessen wird, bis die bisherigen Treffer mit dem neuen Text im Feld gezeichnet sind, nicht bis zu den Treffern des neuen Textes. Der Leerlauf mit Suchergebnissen ist die CPU-Zeit dieses Prozesses in 10 s, 3 s nachdem die 99.998 Treffer stehen; in der Zeit läuft sonst nichts im Werkzeug.")
say("Packen und Entpacken: die Aufträge der App (eine Warteschlange), 10.000 Dateien zu etwa 1 KB in 100 Ordnern; vom Aufruf bis zur Meldung des Endes, je 5 Läufe nach einem Vorlauf; nur Information. Archiv und entpackter Ordner werden nach jedem Lauf entfernt.")
say("Der App-Start misst den direkten Aufruf des Programms, ohne LaunchServices, mit drei erfundenen Favoriten in der Seitenleiste.")
say("Gezeichnet heißt: Zeilen angeordnet, dargestellt und die Transaktion abgeschickt. Nicht enthalten: GPU und Bildschirm.")
say("Beim Scrollen mit 10.000 Dateien gilt das Ziel dem mittleren Bild; das längste Bild steht unter Maximum, ohne Grenze.")
say("Beim Scrollen mit 100.000 Dateien zählt je Lauf (100 Seiten) das längste Bild; das Ziel gilt dem Median dieser drei Werte, Maximum ist der schlechteste Lauf. Öffnen und Filter bei 100.000 Dateien sind nur Information.")
exit(ExitCode.of(rows: allRows, screenWasUnusable: lockWasIgnored))
