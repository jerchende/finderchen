import Darwin
import XCTest

@testable import FinderchenKit

extension TransferFixture {
    /// Undoes an entry in this fixture's environment; `configure` sets test hooks of the runner.
    func undo(
        _ entry: UndoEntry, decider: ScriptedDecider = ScriptedDecider(), control: OperationControl = OperationControl(),
        configure: (inout UndoRunner) -> Void = { _ in }
    ) -> (remaining: UndoEntry?, outcome: OperationOutcome) {
        var runner = UndoRunner(environment: environment, control: control, decider: decider, progress: { _ in })
        configure(&runner)
        return runner.run(entry)
    }

    /// Runs a transfer and makes its undo entry.
    func entry(
        _ kind: TransferRequest.Kind, _ sources: [String], to folder: String, decider: ScriptedDecider = ScriptedDecider()
    ) throws -> UndoEntry {
        let outcome = try run(kind, sources, to: folder, decider: decider)
        XCTAssertNil(outcome.failure)
        let action: UndoEntry.Action = kind == .copy ? .copy(sources.count) : .move(sources.count)
        return UndoEntry(action: action, steps: outcome.undo)
    }

    /// A file written with exactly the bytes of its path.
    func rawFile(_ path: String, _ text: String) {
        let fd = open(path, O_CREAT | O_WRONLY | O_EXCL, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0, path)
        _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }
        close(fd)
    }
}

/// Like `treeSnapshot`, but without inode numbers: a recreated folder or an item copied back is a new item.
func contentSnapshot(_ root: URL) -> [String: String] {
    treeSnapshot(root).mapValues { line in
        var parts = line.split(separator: " ", omittingEmptySubsequences: false)
        parts.remove(at: 1)
        return parts.joined(separator: " ")
    }
}

/// Everything outside the fake Trash.
func withoutTrash(_ snapshot: [String: String]) -> [String: String] {
    snapshot.filter { !$0.key.hasPrefix("/Trash/") }
}

/// Answers conflicts by the source's name, so the order of the questions does not matter.
final class NamedDecider: TransferDecider, @unchecked Sendable {
    private let answers: [String: ConflictChoice]

    init(_ answers: [String: ConflictChoice]) {
        self.answers = answers
    }

    func resolve(_ conflict: Conflict) -> (choice: ConflictChoice, forAll: Bool)? {
        guard let choice = answers[conflict.source.url.lastPathComponent] else {
            XCTFail("unexpected conflict for \(conflict.source.url.lastPathComponent)")
            return nil
        }
        return (choice, false)
    }

    func handle(_ failure: FileFailure) -> FailureChoice {
        XCTFail("unexpected failure \(failure)")
        return .cancel
    }

    func confirmPermanentDeletion(of urls: [URL]) -> Bool { false }
}

/// The creation date as `lstat` reports it.
func birthTime(_ url: URL) -> timespec {
    var info = stat()
    XCTAssertEqual(lstat(url.path, &info), 0, url.path)
    return info.st_birthtimespec
}

/// Sets the creation date exactly, without following a link.
func setBirthTime(_ url: URL, _ time: timespec) {
    var list = attrlist()
    list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    list.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
    var value = time
    XCTAssertEqual(setattrlist(url.path, &list, &value, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)), 0, url.path)
}
