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
