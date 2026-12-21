/// Median and maximum of one series of measured values (milliseconds, or seconds for the idle row).
struct Series {
    var values: [Double] = []

    mutating func add(_ value: Double) { values.append(value) }

    var median: Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    var maximum: Double { values.max() ?? .nan }

    /// One value per run: the longest frame of that run. Their median is what a scroll target
    /// without hiccups is held against; a single long frame in most runs shows there.
    static func longestFrames(ofRuns runs: [[Double]]) -> Series {
        Series(values: runs.compactMap { $0.max() })
    }
}

/// One line of the result table. `target` nil: shown as information only.
struct Row {
    var name: String
    var target: Double?
    var targetText: String
    var unit: String
    var series: Series
    /// Runs shown in the table; frames of the scroll test are many more than the runs.
    var runs: Int
    /// Why the row has fewer values than planned (or none): the run goes on, the table says it.
    var problem: String?

    var missed: Bool {
        guard let target else { return false }
        // Targets read "under": a median exactly at the target misses it. No values never pass.
        return !(series.median < target)
    }
}

extension Row {
    private static func pad(_ text: String, _ width: Int, right: Bool = false) -> String {
        let fill = String(repeating: " ", count: max(width - text.count, 0))
        return right ? fill + text : text + fill
    }

    static var header: String {
        pad("Vorgang", 58) + pad("Ziel", 14) + pad("Median", 12, right: true) + pad("Maximum", 12, right: true)
            + pad("Läufe", 10, right: true)
    }

    /// One line of the table. A row without values says so instead of a number; one with fewer values than planned
    /// shows how many its median rests on.
    var tableLine: String {
        let digits = unit == "s" ? 2 : 1
        func value(_ number: Double) -> String {
            String(format: "%.\(digits)f", number).replacingOccurrences(of: ".", with: ",") + " " + unit
        }
        let count = series.values.count
        let runsText: String
        if count == 0 {
            runsText = "0"
        } else if problem != nil {
            runsText = "\(count) von \(runs)"
        } else {
            runsText = name.hasPrefix("Scrollen") ? "\(runs) x 100" : "\(runs)"
        }
        let median = count == 0 ? "keine Messung" : value(series.median)
        let maximum = count == 0 ? "-" : value(series.maximum)
        return Self.pad(name, 58) + Self.pad(targetText, 14) + Self.pad(median, 12, right: true)
            + Self.pad(maximum, 12, right: true) + Self.pad(runsText, 10, right: true)
            + (count > 0 && missed ? "  VERFEHLT" : "") + (count == 0 && target != nil ? "  FEHLER" : "")
    }

    /// The lines under the table about rows that did not run through.
    static func problemLines(_ rows: [Row]) -> [String] {
        rows.compactMap { row in row.problem.map { "\(row.name): \($0)" } }
    }
}

/// Name, target and unit of the rows of stage 3, in one place so that the table and its tests agree. `target` nil:
/// information only, never counted for the exit code.
struct RowSpec {
    var name: String
    var target: Double?
    var targetText: String
    var unit: String

    func row(_ series: Series, runs: Int, problem: String? = nil) -> Row {
        Row(name: name, target: target, targetText: targetText, unit: unit, series: series, runs: runs, problem: problem)
    }
}

enum SearchRows {
    static let first = RowSpec(
        name: "Suche, erster Treffer, 100.000 Dateien in 1.111 Ordnern", target: 250, targetText: "< 250 ms", unit: "ms")
    static let finished = RowSpec(name: "Suche bis fertig, 100.000 Dateien", target: 500, targetText: "< 500 ms", unit: "ms")
    static let key = RowSpec(name: "Tastendruck im Suchfeld während einer Suche", target: 16, targetText: "< 16 ms", unit: "ms")
    static let idle = RowSpec(
        name: "Leerlauf mit Suchergebnissen, CPU-Zeit in 10 s", target: 0.1, targetText: "< 0,1 s", unit: "s")
    static let pack = RowSpec(name: "Packen, 10.000 kleine Dateien", target: nil, targetText: "Information", unit: "ms")
    static let unpack = RowSpec(name: "Entpacken, dieselben", target: nil, targetText: "Information", unit: "ms")
    static let all = [first, finished, key, idle, pack, unpack]
}

/// Exit codes of the tool, kept apart so that an error is never taken for a missed target.
enum ExitCode {
    static let allMet: Int32 = 0
    static let missedTarget: Int32 = 1
    static let screenUnusable: Int32 = 2
    static let failure: Int32 = 3

    /// A row with a target but without any value is an error (3), not a missed target.
    static func of(rows: [Row], screenWasUnusable: Bool) -> Int32 {
        if screenWasUnusable { return screenUnusable }
        if rows.contains(where: { $0.target != nil && $0.series.values.isEmpty }) { return failure }
        return rows.contains(where: \.missed) ? missedTarget : allMet
    }
}
