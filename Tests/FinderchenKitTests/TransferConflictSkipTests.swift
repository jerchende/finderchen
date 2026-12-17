import Darwin
import XCTest

@testable import FinderchenKit

/// What a transfer skipped because of an answer to a question about a taken name, apart from what it skipped
/// after a failure: a receiving window lets go only of these.
final class TransferConflictSkipTests: XCTestCase {
    func testSkipsByAnAnswerAndByAnEarlierForAllAreListedInOrder() throws {
        let f = try TransferFixture()
        for name in ["a", "b", "c", "d"] {
            try f.write("neu", "src/\(name).txt")
            try f.write("alt", "dst/\(name).txt")
        }
        let decider = ScriptedDecider([(.skip, false), (.keepBoth, false), (.skip, true)])
        let outcome = try f.run(.move, ["src/a.txt", "src/b.txt", "src/c.txt", "src/d.txt"], to: "dst", decider: decider)
        XCTAssertEqual(
            outcome.skippedByConflict,
            [
                ConflictSkip(source: f.url("src/a.txt"), pair: .files, byEarlierAnswer: false),
                ConflictSkip(source: f.url("src/c.txt"), pair: .files, byEarlierAnswer: false),
                ConflictSkip(source: f.url("src/d.txt"), pair: .files, byEarlierAnswer: true),
            ])
        XCTAssertEqual(Set(outcome.skipped.map(\.path)), Set(["a", "c", "d"].map { f.url("src/\($0).txt").path }))
    }

    func testASkipAfterAFailureIsNotListed() throws {
        let f = try TransferFixture()
        try f.write("neu", "src/a.txt")
        try f.write("alt", "dst/a.txt")
        try f.write("neu", "src/locked.txt")
        lchflags(f.url("src/locked.txt").path, UInt32(UF_IMMUTABLE))
        let decider = ScriptedDecider([(.keepBoth, false)], onFailure: { _ in .skip })
        let outcome = try f.run(.move, ["src/a.txt", "src/locked.txt"], to: "dst", decider: decider)
        XCTAssertEqual(outcome.skipped.map(\.lastPathComponent), ["locked.txt"])
        XCTAssertEqual(outcome.skippedByConflict, [])
    }

    func testAMergedFolderIsNotListedOnlyAnInnerItemSkippedByAnAnswer() throws {
        let f = try TransferFixture()
        try f.write("neu", "src/d/x.txt")
        try f.write("neu", "src/d/y.txt")
        try f.write("alt", "dst/d/x.txt")
        let decider = ScriptedDecider([(.merge, false), (.skip, false)])
        let outcome = try f.run(.move, ["src/d"], to: "dst", decider: decider)
        XCTAssertEqual(outcome.skippedByConflict.map(\.source.path), [f.url("src/d/x.txt").path])
        XCTAssertEqual(outcome.skippedByConflict.map(\.byEarlierAnswer), [false])
    }

    func testPlacedSourcesAreThoseMovedWholeNotAMergedFolder() throws {
        let f = try TransferFixture()
        try f.write("neu", "src/a.txt")
        try f.write("neu", "src/b.txt")
        try f.write("alt", "dst/b.txt")
        try f.write("neu", "src/d/y.txt")
        try f.write("alt", "dst/d/x.txt")
        let decider = ScriptedDecider([(.keepBoth, false), (.merge, false)])
        let outcome = try f.run(.move, ["src/a.txt", "src/b.txt", "src/d"], to: "dst", decider: decider)
        XCTAssertEqual(outcome.placedSources.map(\.path), [f.url("src/a.txt").path, f.url("src/b.txt").path])
        XCTAssertEqual(outcome.placed.map(\.lastPathComponent), ["a.txt", "b 2.txt", "d"])
    }
}
