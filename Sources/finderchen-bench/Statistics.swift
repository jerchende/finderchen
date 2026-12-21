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

    var missed: Bool {
        guard let target else { return false }
        // Targets read "under": a median exactly at the target misses it. No values never pass.
        return !(series.median < target)
    }
}

/// Name, target and unit of the rows of stage 3, in one place so that the table and its tests agree. `target` nil:
/// information only, never counted for the exit code.
struct RowSpec {
    var name: String
    var target: Double?
    var targetText: String
    var unit: String

    func row(_ series: Series, runs: Int) -> Row {
        Row(name: name, target: target, targetText: targetText, unit: unit, series: series, runs: runs)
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
