import Darwin
import XCTest

@testable import FinderchenKit

/// Answers conflicts from a script and records every question. Thread-safe: the transfer asks from its own thread.
final class ScriptedDecider: TransferDecider, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [(ConflictChoice, Bool)?]
    private var asked: [Conflict] = []
    private var failuresSeen: [FileFailure] = []
    private var deletions: [[URL]] = []
    private let onConflict: (Conflict) -> Void
    private let onFailure: (FileFailure) -> FailureChoice
    private let allowsDeletion: Bool
    private let onDeletion: ([URL]) -> Void

    /// `nil` in the script cancels. When the script runs out, the transfer is cancelled and the test fails.
    init(
        _ script: [(ConflictChoice, Bool)?] = [], allowsDeletion: Bool = false,
        onConflict: @escaping (Conflict) -> Void = { _ in },
        onFailure: @escaping (FileFailure) -> FailureChoice = { _ in .skip },
        onDeletion: @escaping ([URL]) -> Void = { _ in }
    ) {
        self.onDeletion = onDeletion
        self.script = script
        self.allowsDeletion = allowsDeletion
        self.onConflict = onConflict
        self.onFailure = onFailure
    }

    var conflicts: [Conflict] { locked { asked } }
    var failures: [FileFailure] { locked { failuresSeen } }
    var deletionRequests: [[URL]] { locked { deletions } }

    func resolve(_ conflict: Conflict) -> (choice: ConflictChoice, forAll: Bool)? {
        onConflict(conflict)
        return locked {
            asked.append(conflict)
            guard !script.isEmpty else {
                XCTFail("unexpected conflict for \(conflict.source.url.lastPathComponent)")
                return nil
            }
            return script.removeFirst().map { (choice: $0.0, forAll: $0.1) }
        }
    }

    func handle(_ failure: FileFailure) -> FailureChoice {
        locked { failuresSeen.append(failure) }
        return onFailure(failure)
    }

    func confirmPermanentDeletion(of urls: [URL]) -> Bool {
        locked { deletions.append(urls) }
        onDeletion(urls)
        return allowsDeletion
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// Everything below a folder: kind, inode, flags, and for files and links size, date and contents, by relative
/// path. Folder dates are left out: they change when something is added and taken away again.
func treeSnapshot(_ root: URL) -> [String: String] {
    var result: [String: String] = [:]
    var pending: [(String, String)] = [(root.path, "")]
    while let (path, relative) = pending.popLast() {
        var info = stat()
        guard lstat(path, &info) == 0 else { continue }
        var line = "\(info.st_mode) \(info.st_ino) \(info.st_flags)"
        if info.st_mode & S_IFMT != S_IFDIR { line += " \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)" }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                pending.append((path + "/" + name, relative + "/" + name))
            }
        case S_IFREG:
            line += " \(info.st_size) " + ((FileManager.default.contents(atPath: path)?.base64EncodedString()) ?? "unreadable")
        default:
            line += " \(info.st_size)"
        }
        result[relative.isEmpty ? "." : relative] = line
    }
    return result
}

/// A temporary folder with a fake Trash and a transfer environment around it.
final class TransferFixture {
    let temp: TempFolder
    let trash: URL
    let partials = PartialNames(installation: "0badc0de")
    var isSameVolume: @Sendable (URL, URL) -> Bool = { OperationEnvironment.sameDevice($0, $1) }
    var folderIdentity: @Sendable (String) -> FolderIdentity? = { FolderIdentity.read(folder: $0) }
    /// Whether the volume of a folder keeps attributes in "._" files.
    var keepsAttributesInFiles: @Sendable (String) -> Bool = { OperationEnvironment.filesHoldAttributes(in: $0) }
    /// No test sleeps: a refused own step is tried again at once, unless a test counts or holds the tries.
    var retryWait: @Sendable (TimeInterval, OperationControl) throws -> Void = { _, control in try control.checkpoint() }
    var trasher: (any Trasher)?
    var finder: (any FinderTrasher)?
    let control = OperationControl()
    private(set) var progress: [TransferProgress] = []
    var onProgress: (TransferProgress) -> Void = { _ in }

    init() throws {
        temp = try TempFolder()
        trash = try temp.folder("Trash")
    }

    var root: URL { temp.url }

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative, isDirectory: false) }

    func write(_ text: String, _ relative: String) throws {
        let file = url(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func text(_ relative: String) -> String? {
        FileManager.default.contents(atPath: url(relative).path).flatMap { String(data: $0, encoding: .utf8) }
    }

    func exists(_ relative: String) -> Bool { FileChecks.info(url(relative)) != nil }

    var environment: OperationEnvironment {
        OperationEnvironment(
            trasher: trasher ?? FakeTrasher(folder: trash), partials: partials, isSameVolume: isSameVolume,
            folderIdentity: folderIdentity, keepsAttributesInFiles: keepsAttributesInFiles, retryWait: retryWait, finder: finder)
    }

    func transfer(_ kind: TransferRequest.Kind, _ sources: [String], to folder: String, decider: ScriptedDecider) -> Transfer {
        let request = TransferRequest(kind: kind, sources: sources.map(url), folder: url(folder))
        return Transfer(request, environment: environment, control: control, decider: decider) { [unowned self] in
            note($0)
        }
    }

    func note(_ value: TransferProgress) {
        progress.append(value)
        onProgress(value)
    }

    /// Prepares and runs.
    @discardableResult
    func run(
        _ kind: TransferRequest.Kind, _ sources: [String], to folder: String, decider: ScriptedDecider = ScriptedDecider()
    ) throws -> OperationOutcome {
        let transfer = transfer(kind, sources, to: folder, decider: decider)
        try transfer.prepare()
        return transfer.run()
    }

    /// Partial names anywhere below the root.
    var partialLeftovers: [String] {
        treeSnapshot(root).keys.filter { PartialNames.matches(($0 as NSString).lastPathComponent) }.sorted()
    }

    /// Takes away locks and read-only modes so the temporary folder can delete itself.
    func unlockAll() {
        var pending = [root.path]
        while let path = pending.popLast() {
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            lchflags(path, 0)
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            chmod(path, 0o700)
            pending += ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).map { path + "/" + $0 }
        }
    }

    deinit { unlockAll() }
}

func assertFailure<T>(
    _ expression: @autoclosure () throws -> T, _ reason: FileFailure.Reason, file: StaticString = #filePath, line: UInt = #line
) {
    XCTAssertThrowsError(try expression(), file: file, line: line) {
        XCTAssertEqual(($0 as? FileFailure)?.reason, reason, "\($0)", file: file, line: line)
    }
}
