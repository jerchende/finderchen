import Darwin
import XCTest

@testable import FinderchenKit

/// A center on a temporary folder with a fake Trash. Sources whose name starts with "slow" cannot be cloned, so
/// copying them waits in the queue like a copy to another volume.
@MainActor
final class CenterFixture {
    let files: TransferFixture
    let center: OperationCenter
    private var checks: [() -> Bool] = []
    private(set) var moves: [(from: URL, to: URL)] = []
    private(set) var folderReports: [[URL]] = []
    /// "moved" and "folders" in the order the callbacks came.
    private(set) var events: [String] = []
    /// Every change of a job's progress, with the time it arrived.
    private(set) var progressSeen: [(id: Int, time: TimeInterval, progress: TransferProgress)] = []
    private var lastProgress: [Int: TransferProgress] = [:]
    /// At every notice, before the checks of `onEveryChange`.
    var onNotice: (() -> Void)?

    init(
        trasher: (any Trasher)? = nil, isAlive: @escaping @Sendable (Int32) -> Bool = Leftovers.isAlive,
        progressInterval: TimeInterval = ProgressGate.interval,
        isSameVolume: @escaping @Sendable (URL, URL) -> Bool = { OperationEnvironment.sameDevice($0, $1) },
        folderIdentity: @escaping @Sendable (String) -> FolderIdentity? = { FolderIdentity.read(folder: $0) },
        finder: (any FinderTrasher)? = nil, finderAllowed: @escaping @Sendable () -> Bool = { true }
    ) throws {
        files = try TransferFixture()
        let environment = OperationEnvironment(
            trasher: trasher ?? FakeTrasher(folder: files.trash), partials: files.partials, isSameVolume: isSameVolume,
            canClone: { source, folder in
                !source.lastPathComponent.hasPrefix("slow") && OperationEnvironment.clonable(source, folder)
            }, folderIdentity: folderIdentity, retryWait: { _, control in try control.checkpoint() }, finder: finder,
            mayAskFinder: finderAllowed)
        center = OperationCenter(
            environment: environment, isAlive: isAlive, now: { ProcessInfo.processInfo.systemUptime },
            progressInterval: progressInterval)
        center.onChange = { [unowned self] in
            for job in center.jobs where lastProgress[job.id] != job.progress {
                lastProgress[job.id] = job.progress
                progressSeen.append((job.id, ProcessInfo.processInfo.systemUptime, job.progress))
            }
            onNotice?()
            checks.removeAll { $0() }
        }
        center.onMoved = { [unowned self] in
            moves.append(($0, $1))
            events.append("moved")
        }
        center.onFoldersChanged = { [unowned self] in
            folderReports.append($0)
            events.append("folders")
        }
    }

    func url(_ relative: String) -> URL { files.url(relative) }

    func job(_ id: Int) -> OperationCenter.Job? { center.jobs.first { $0.id == id } }

    /// Runs `check` after every change until it answers true.
    func onEveryChange(_ check: @escaping () -> Bool) {
        if !check() { checks.append(check) }
    }

    func copy(_ sources: [String], to folder: String, decider: TransferDecider = ScriptedDecider()) -> Task<OperationOutcome, Never> {
        let request = TransferRequest(kind: .copy, sources: sources.map(url), folder: url(folder))
        return Task { await self.center.transfer(request, decider: decider, prepared: {}) }
    }
}

extension XCTestCase {
    /// Waits until `condition` holds, looking after every change of the center.
    @MainActor
    func reach(
        _ fixture: CenterFixture, _ description: String, timeout: TimeInterval = 30,
        file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping () -> Bool
    ) async {
        if condition() { return }
        let reached = expectation(description: description)
        fixture.onEveryChange {
            guard condition() else { return false }
            reached.fulfill()
            return true
        }
        await fulfillment(of: [reached], timeout: timeout)
    }

    /// The result of `body`, or `nil` (and a failed wait) when it does not come in time: a broken center makes the
    /// test fail instead of hang.
    @MainActor
    func within<T>(
        _ description: String, timeout: TimeInterval = 30, _ body: @escaping @MainActor () async -> T
    ) async -> T? {
        let done = expectation(description: description)
        var result: T?
        Task { @MainActor in
            result = await body()
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: timeout)
        return result
    }

    /// Returns after everything queued on the main queue so far has run.
    @MainActor
    func drainMain() async {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 30)
    }
}

/// Stops a worker thread until the test lets it go, and says when it got there.
final class Hold: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    let reached: XCTestExpectation

    init(_ reached: XCTestExpectation) {
        self.reached = reached
    }

    /// Fails the test when it is not released in time, so no test passes by its timeout.
    func wait() {
        reached.fulfill()
        if gate.wait(timeout: .now() + 30) == .timedOut { XCTFail("held work was never released") }
    }

    func release() { gate.signal() }
}

/// A thread-safe list.
final class Log<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        list.append(element)
        lock.unlock()
    }

    var items: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return list
    }
}

/// A decider whose every question blocks until the test (as the UI would) releases it.
final class BlockingDecider: TransferDecider, @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let conflict: (choice: ConflictChoice, forAll: Bool)?
    private let failure: FailureChoice
    private let deletion: Bool
    /// Fulfilled when a question comes.
    let asked: XCTestExpectation
    let questions = Log<String>()
    private let lock = NSLock()
    private var answers = 0
    private var answerWaiter: XCTestExpectation?
    private var countWaiters: [(Int, XCTestExpectation)] = []

    init(
        _ test: XCTestCase, conflict: (choice: ConflictChoice, forAll: Bool)? = (.keepBoth, false),
        failure: FailureChoice = .skip, deletion: Bool = false
    ) {
        self.conflict = conflict
        self.failure = failure
        self.deletion = deletion
        asked = test.expectation(description: "asked")
        asked.assertForOverFulfill = false
    }

    func release() { gate.signal() }

    /// Fulfilled once `count` questions came.
    func asked(_ test: XCTestCase, count: Int) -> XCTestExpectation {
        let waiter = test.expectation(description: "asked \(count) times")
        lock.lock()
        defer { lock.unlock() }
        if questions.items.count >= count { waiter.fulfill() } else { countWaiters.append((count, waiter)) }
        return waiter
    }

    /// Fulfilled once a question got its answer.
    func answered(_ test: XCTestCase) -> XCTestExpectation {
        let waiter = test.expectation(description: "answered")
        lock.lock()
        defer { lock.unlock() }
        if answers > 0 { waiter.fulfill() } else { answerWaiter = waiter }
        return waiter
    }

    func resolve(_ conflict: Conflict) -> (choice: ConflictChoice, forAll: Bool)? {
        block("conflict \(conflict.source.url.lastPathComponent)")
        return self.conflict
    }

    func handle(_ failure: FileFailure) -> FailureChoice {
        block("failure \(failure.url.lastPathComponent)")
        return self.failure
    }

    func confirmPermanentDeletion(of urls: [URL]) -> Bool {
        block("delete \(urls.map(\.lastPathComponent))")
        return deletion
    }

    private func block(_ question: String) {
        lock.lock()
        questions.append(question)
        let count = questions.items.count
        let reached = countWaiters.filter { $0.0 <= count }.map(\.1)
        countWaiters.removeAll { $0.0 <= count }
        lock.unlock()
        reached.forEach { $0.fulfill() }
        asked.fulfill()
        if gate.wait(timeout: .now() + 30) == .timedOut { XCTFail("question \(question) was never answered") }
        lock.lock()
        answers += 1
        let waiter = answerWaiter
        answerWaiter = nil
        lock.unlock()
        waiter?.fulfill()
    }
}

extension TransferFixture {
    /// A folder `name` with one readable and one unreadable file: copying it asks about the unreadable one while
    /// its partial copy lies in the target folder.
    func folderWithUnreadableFile(_ name: String) throws {
        try write("fine", "\(name)/fine.txt")
        try write("secret", "\(name)/locked.txt")
        XCTAssertEqual(chmod(url("\(name)/locked.txt").path, 0), 0)
    }

    /// Names in a folder as stored.
    func storedNames(_ relative: String) -> [String] {
        (OwnTree.names(in: url(relative).path) ?? []).sorted()
    }
}

/// A switch a test flips while worker threads read it.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

extension FileFailure.Reason {
    /// For `.originChanged`: the path of the item that stays where it lies; `nil` for any other reason.
    var stayingItem: String? {
        if case .originChanged(let item) = self { return item.path }
        return nil
    }
}
