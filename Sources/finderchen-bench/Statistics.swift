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
        return !(series.median <= target)
    }
}
