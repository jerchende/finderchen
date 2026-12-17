import XCTest
@testable import finderchen_bench

final class StatisticsTests: XCTestCase {
    private func row(_ values: [Double], target: Double?) -> Row {
        Row(name: "x", target: target, targetText: "", unit: "ms", series: Series(values: values), runs: values.count)
    }

    func testMedianOfOddAndEvenCounts() {
        XCTAssertEqual(Series(values: [3, 1, 2]).median, 2)
        XCTAssertEqual(Series(values: [4, 1, 3, 2]).median, 2.5)
        XCTAssertEqual(Series(values: [5, 9]).maximum, 9)
    }

    func testEmptySeriesHasNoMedian() {
        XCTAssertTrue(Series().median.isNaN)
        XCTAssertTrue(Series().maximum.isNaN)
    }

    func testMedianExactlyAtTargetMisses() {
        XCTAssertTrue(row([16, 16, 16], target: 16).missed)
        XCTAssertFalse(row([15.9, 15.9, 15.9], target: 16).missed)
        XCTAssertTrue(row([16.1], target: 16).missed)
    }

    func testRowWithoutTargetNeverMisses() {
        XCTAssertFalse(row([1000], target: nil).missed)
    }

    func testExitCodes() {
        let met = row([1], target: 2)
        let missed = row([3], target: 2)
        XCTAssertEqual(ExitCode.of(rows: [met], screenWasUnusable: false), 0)
        XCTAssertEqual(ExitCode.of(rows: [met, missed], screenWasUnusable: false), 1)
        XCTAssertEqual(ExitCode.of(rows: [met], screenWasUnusable: true), 2)
    }

    func testMissingValuesAreAnErrorNotAMissedTarget() {
        XCTAssertEqual(ExitCode.of(rows: [row([], target: 0.1)], screenWasUnusable: false), 3)
        // Information rows may be empty.
        XCTAssertEqual(ExitCode.of(rows: [row([], target: nil)], screenWasUnusable: false), 0)
    }

    func testLongestFramePerRunDecidesTheScrollTarget() {
        let runs: [[Double]] = [[1, 2, 30, 3], [4, 5, 6, 7], [9, 8, 2, 1]]
        let series = Series.longestFrames(ofRuns: runs)
        XCTAssertEqual(series.values, [30, 7, 9])
        XCTAssertEqual(series.median, 9)
        XCTAssertEqual(series.maximum, 30)
        // One bad run among three does not miss the target; two do.
        XCTAssertFalse(row(series.values, target: 16.7).missed)
        let twoBad = Series.longestFrames(ofRuns: [[1, 40], [2, 3], [1, 20]])
        XCTAssertTrue(row(twoBad.values, target: 16.7).missed)
        // A run without frames adds nothing, so a series without runs has no value (an error).
        XCTAssertTrue(Series.longestFrames(ofRuns: []).values.isEmpty)
        XCTAssertEqual(ExitCode.of(rows: [row(Series.longestFrames(ofRuns: []).values, target: 16.7)], screenWasUnusable: false), 3)
    }
}
