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
}
