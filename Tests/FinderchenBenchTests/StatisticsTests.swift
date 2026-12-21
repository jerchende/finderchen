import FinderchenKit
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

    // MARK: - Rows of the search, packing and unpacking

    func testSearchRowsHaveTheirNamesAndTargets() {
        let table = SearchRows.all.map { [$0.name, $0.targetText, $0.unit] }
        XCTAssertEqual(table, [
            ["Suche, erster Treffer, 100.000 Dateien in 1.111 Ordnern", "< 250 ms", "ms"],
            ["Suche bis fertig, 100.000 Dateien", "< 500 ms", "ms"],
            ["Tastendruck im Suchfeld während einer Suche", "< 16 ms", "ms"],
            ["Leerlauf mit Suchergebnissen, CPU-Zeit in 10 s", "< 0,1 s", "s"],
            ["Packen, 10.000 kleine Dateien", "Information", "ms"],
            ["Entpacken, dieselben", "Information", "ms"],
        ])
        XCTAssertEqual(SearchRows.all.map(\.target), [250, 500, 16, 0.1, nil, nil])
    }

    func testEachSearchTargetCountsForTheExitCode() {
        func code(_ spec: RowSpec, _ value: Double) -> Int32 {
            ExitCode.of(rows: [spec.row(Series(values: [value]), runs: 1)], screenWasUnusable: false)
        }
        XCTAssertEqual(code(SearchRows.first, 249), 0)
        XCTAssertEqual(code(SearchRows.first, 250), 1)
        XCTAssertEqual(code(SearchRows.finished, 500), 1)
        XCTAssertEqual(code(SearchRows.key, 16.5), 1)
        XCTAssertEqual(code(SearchRows.idle, 0.09), 0)
        XCTAssertEqual(code(SearchRows.idle, 0.1), 1)
        // Packing and unpacking are for information: however long, they miss nothing, and without a value no error.
        XCTAssertEqual(code(SearchRows.pack, 60_000), 0)
        XCTAssertEqual(code(SearchRows.unpack, 60_000), 0)
        XCTAssertEqual(ExitCode.of(rows: [SearchRows.pack.row(Series(), runs: 5)], screenWasUnusable: false), 0)
        // A search row without a value is an error, not a missed target.
        XCTAssertEqual(ExitCode.of(rows: [SearchRows.key.row(Series(), runs: 20)], screenWasUnusable: false), 3)
    }

    // MARK: - A row that failed does not end the run

    func testRowWithoutValuesIsSaidInTheTableAndNeverPrintsNaN() {
        let failed = SearchRows.first.row(Series(), runs: 20, problem: "Suchbaum öffnet nicht")
        XCTAssertTrue(failed.tableLine.contains("keine Messung"))
        XCTAssertFalse(failed.tableLine.lowercased().contains("nan"))
        XCTAssertTrue(failed.tableLine.contains("FEHLER"))
        let info = SearchRows.pack.row(Series(), runs: 5, problem: "Packen schlägt fehl")
        XCTAssertTrue(info.tableLine.contains("keine Messung"))
        XCTAssertFalse(info.tableLine.contains("FEHLER"), "an information row is never an error")
        XCTAssertEqual(Row.problemLines([failed, info]), [
            "Suche, erster Treffer, 100.000 Dateien in 1.111 Ordnern: Suchbaum öffnet nicht",
            "Packen, 10.000 kleine Dateien: Packen schlägt fehl",
        ])
        XCTAssertEqual(Row.problemLines([SearchRows.key.row(Series(values: [1]), runs: 1)]), [])
    }

    func testRowWithFewerValuesShowsHowManyItRestsOn() {
        let partial = SearchRows.key.row(Series(values: [5, 7, 9]), runs: 20, problem: "zu oft schon fertig")
        XCTAssertTrue(partial.tableLine.contains("3 von 20"), partial.tableLine)
        XCTAssertTrue(partial.tableLine.contains("7,0 ms"))
        let whole = SearchRows.key.row(Series(values: [5, 7, 9]), runs: 3)
        XCTAssertFalse(whole.tableLine.contains(" von "))
    }

    func testExitCodeAfterFailedRows() {
        let failedInfo = SearchRows.unpack.row(Series(), runs: 5, problem: "x")
        let met = SearchRows.finished.row(Series(values: [100]), runs: 20)
        XCTAssertEqual(ExitCode.of(rows: [met, failedInfo], screenWasUnusable: false), 0, "information rows never count")
        let failedTarget = SearchRows.idle.row(Series(), runs: 1, problem: "x")
        XCTAssertEqual(ExitCode.of(rows: [met, failedTarget], screenWasUnusable: false), 3)
        // Fewer values than planned: their median counts, against the target as always.
        let fewGood = SearchRows.key.row(Series(values: [5, 6]), runs: 20, problem: "x")
        let fewBad = SearchRows.key.row(Series(values: [20, 30]), runs: 20, problem: "x")
        XCTAssertEqual(ExitCode.of(rows: [met, fewGood], screenWasUnusable: false), 0)
        XCTAssertEqual(ExitCode.of(rows: [met, fewBad], screenWasUnusable: false), 1)
        XCTAssertEqual(ExitCode.of(rows: [failedTarget, fewBad], screenWasUnusable: false), 3, "an error outranks a miss")
    }

    // MARK: - Fixtures

    private func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("finderchen-bench-test-\(UUID().uuidString)", isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private final class Collected: @unchecked Sendable {
        var hits: [FileItem] = []
        var folders: [String] = []
    }

    private func hits(_ text: String, in root: URL) -> (hits: [FileItem], folders: [String]) {
        let collected = Collected()
        let scan = NameScan(root: root, query: NameQuery(text), showHidden: false) { batch in
            collected.hits += batch.hits
            collected.folders += batch.readFolders
        }
        scan.run()
        return (collected.hits, collected.folders)
    }

    /// The tree has the shape of the measured one in small: folders in three levels, files in the last, the common name
    /// in all but two, and the first hit in the folder the search reads first, the last in the folder it reads last.
    func testTreeHasItsShapeAndTheHitsAtTheEnds() throws {
        let base = try scratch()
        let root = try Fixtures.tree(base, fanout: 4, files: 6)

        var folders = 0
        var files = 0
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])) {
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { folders += 1 } else { files += 1 }
        }
        XCTAssertEqual(folders, 4 + 16 + 64)
        XCTAssertEqual(files, 64 * 6)
        XCTAssertEqual(hits(Fixtures.commonName, in: root).hits.count, 64 * 6 - 2)

        let first = hits(Fixtures.firstHit, in: root)
        XCTAssertEqual(first.hits.count, 1)
        let leaves = first.folders.filter { $0.split(separator: "/").count == 3 }
        XCTAssertEqual(leaves.count, 64)
        XCTAssertEqual(first.hits.first?.location, leaves.first)

        let last = hits(Fixtures.lastHit, in: root)
        XCTAssertEqual(last.hits.count, 1)
        XCTAssertEqual(last.hits.first?.location, last.folders.last)
        XCTAssertNotEqual(first.hits.first?.location, last.hits.first?.location)
    }

    func testTreeIsMadeOnceAndUsedAgain() throws {
        let base = try scratch()
        let root = try Fixtures.tree(base, fanout: 2, files: 3)
        let marker = root.appendingPathComponent("Ordner 0/Ordner 0/Ordner 0/Spur.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: marker.path, contents: nil))

        XCTAssertEqual(try Fixtures.tree(base, fanout: 2, files: 3), root)

        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "the second call made nothing new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("folders/tree-partial").path))
    }

    func testArchiveSourceHoldsSmallFilesWithContent() throws {
        let base = try scratch()
        let source = try Fixtures.archiveSource(base, folders: 3, files: 4)
        let file = source.appendingPathComponent("Ordner 2/Datei 3.txt")
        XCTAssertEqual(source.lastPathComponent, "Beispielordner")
        XCTAssertGreaterThanOrEqual(try Data(contentsOf: file).count, 1_000)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path).count, 3)
    }
}
