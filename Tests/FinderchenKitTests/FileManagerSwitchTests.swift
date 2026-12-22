import XCTest

@testable import FinderchenKit

/// Stands in for the entry the switch changes and logs every change. Never the system.
private final class FakeEntry: FileManagerRegistry, @unchecked Sendable {
    /// What a change does: stored; refused; refused, but it reads back as wanted; stored, but no longer readable;
    /// stored, but another program puts its own in at once.
    enum Writing { case stored, refused, onlyCached, unreadableAfterwards, overwritten }

    private let lock = NSLock()
    private var entry: FileViewerEntry
    private var log: [String] = []
    private let writing: Writing

    init(_ entry: FileViewerEntry, writing: Writing = .stored) {
        self.entry = entry
        self.writing = writing
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    private func offMainThread(_ call: StaticString = #function) {
        if Thread.isMainThread { XCTFail("\(call) was called on the main thread") }
    }

    var changes: [String] { locked { log } }

    func fileViewer() -> FileViewerEntry {
        offMainThread()
        return locked { entry }
    }

    func setFileViewer(_ bundleID: String?) -> Bool {
        offMainThread()
        return locked {
            log.append(bundleID ?? "removed")
            switch writing {
            case .stored, .onlyCached: entry = bundleID.map(FileViewerEntry.app) ?? .absent
            case .refused: break
            case .unreadableAfterwards: entry = .unknown
            case .overwritten: entry = .app("test.third")
            }
            return writing != .refused && writing != .onlyCached
        }
    }
}

/// `ReachGuard` fails any test that reaches the user's own entry. The switch is not even given the applications for
/// file types, so it cannot change any of them.
final class FileManagerSwitchTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        ReachGuard.install()
    }

    private typealias State = FileManagerSwitch.State
    private typealias Outcome = FileManagerSwitch.Outcome

    private static let id = "test.own"
    private static let foreign = "test.foreign"
    private static let own = URL(fileURLWithPath: "/Applications/Own.app", isDirectory: true)

    /// Off the main thread, as in the app.
    private func with<T: Sendable>(
        _ entry: FakeEntry, app: URL = own, id: String = id, _ work: @escaping @Sendable (FileManagerSwitch) -> T
    ) async -> T {
        let toggle = FileManagerSwitch(app: app, bundleID: id, viewer: entry)
        return await Task.detached { work(toggle) }.value
    }

    private func turnOn(_ entry: FakeEntry) async -> Outcome { await with(entry) { $0.turnOn() } }
    private func turnOff(_ entry: FakeEntry) async -> Outcome { await with(entry) { $0.turnOff() } }

    // MARK: - On

    func testOnWritesUnlessTheEntryIsOursAlready() async {
        for (before, writes) in [
            (.absent, [Self.id]), (.app(Self.foreign), [Self.id]), (.unknown, [Self.id]), (.app(Self.id), []),
        ] as [(FileViewerEntry, [String])] {
            let entry = FakeEntry(before)
            let outcome = await turnOn(entry)
            XCTAssertEqual(outcome, .done, "\(before)")
            XCTAssertEqual(entry.changes, writes, "\(before)")
        }
    }

    func testOnThatFailsSaysWhatIsTrue() async {
        for (before, writing, now) in [
            (.app(Self.foreign), .refused, .off), (.unknown, .refused, .unknown), (.absent, .unreadableAfterwards, .unknown),
            (.absent, .overwritten, .off),
        ] as [(FileViewerEntry, FakeEntry.Writing, State)] {
            let outcome = await turnOn(FakeEntry(before, writing: writing))
            XCTAssertEqual(outcome, .failed(now), "\(before) \(writing)")
        }
    }

    func testAnEntryThatWasNotStoredIsNotDoneWhateverItReadsAs() async {
        let on = await turnOn(FakeEntry(.absent, writing: .onlyCached))
        XCTAssertEqual(on, .failed(.off))
        let off = await turnOff(FakeEntry(.app(Self.id), writing: .onlyCached))
        XCTAssertEqual(off, .failed(.on))
    }

    func testOnlyAnInstalledAppWithAnIdentifierIsTurnedOnOrOff() async {
        let trial = URL(fileURLWithPath: "/nowhere/Own.app", isDirectory: true)
        for (app, id) in [(trial, Self.id), (Self.own, "")] {
            for isOn in [false, true] {
                let entry = FakeEntry(isOn ? .app(id) : .absent)
                let outcome = await with(entry, app: app, id: id) { isOn ? $0.turnOff() : $0.turnOn() }
                XCTAssertEqual(outcome, .notInstalled)
                XCTAssertEqual(entry.changes, [])
            }
        }
    }

    // MARK: - Off

    func testOffRemovesOnlyOurEntry() async {
        for (before, outcome, writes) in [
            (.app(Self.id), .done, ["removed"]), (.app(Self.foreign), .done, []), (.absent, .done, []),
            // It may be another file manager's, so it stays.
            (.unknown, .failed(.unknown), []),
        ] as [(FileViewerEntry, Outcome, [String])] {
            let entry = FakeEntry(before)
            let found = await turnOff(entry)
            XCTAssertEqual(found, outcome, "\(before)")
            XCTAssertEqual(entry.changes, writes, "\(before)")
        }
    }

    func testOffThatFailsSaysWhatIsTrue() async {
        for (writing, now) in [(.refused, .on), (.unreadableAfterwards, .unknown)] as [(FakeEntry.Writing, State)] {
            let outcome = await turnOff(FakeEntry(.app(Self.id), writing: writing))
            XCTAssertEqual(outcome, .failed(now), "\(writing)")
        }
    }

    // MARK: - What is true now

    /// Also not installed: the window then says that a finderchen is entered.
    func testTheStateIsTheEntry() async {
        for (before, state) in [
            (.app(Self.id), .on), (.app(Self.foreign), .off), (.absent, .off), (.unknown, .unknown),
        ] as [(FileViewerEntry, State)] {
            for app in [Self.own, URL(fileURLWithPath: "/nowhere/Own.app", isDirectory: true)] {
                let found = await with(FakeEntry(before), app: app) { $0.state() }
                XCTAssertEqual(found, state, "\(before)")
            }
        }
    }

    func testOnlyAnAppInAnApplicationsFolderIsInstalled() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        func isInstalled(_ path: String) -> Bool {
            FileManagerSwitch(
                app: URL(fileURLWithPath: path, isDirectory: true), bundleID: Self.id, viewer: FakeEntry(.absent)
            ).isInstalled
        }
        for path in ["/Applications/x.app", "/Applications/Tools/More/x.app", home + "/Applications/x.app"] {
            XCTAssertTrue(isInstalled(path), path)
        }
        for path in [
            "/Applications2/x.app", home + "/Applications2/x.app", home + "/x.app", "/Applications",
            "/Volumes/x/Applications/x.app", "/Applications/../x.app", NSTemporaryDirectory() + "x.app",
        ] {
            XCTAssertFalse(isInstalled(path), path)
        }
    }

    // MARK: - The real entry

    /// The system's preferences in small: a cache over what is stored. A failed synchronizing keeps both.
    private final class FakeStore: @unchecked Sendable {
        var stored: String?
        private var pending: String??
        /// The answers of the next calls of `synchronize`; afterwards it succeeds.
        var answers: [Bool]

        init(_ stored: String?, answers: [Bool]) {
            self.stored = stored
            self.answers = answers
        }

        var viewer: SystemFileViewer {
            SystemFileViewer(
                store: .init(
                    synchronize: {
                        guard self.answers.isEmpty || self.answers.removeFirst() else { return false }
                        if let value = self.pending { self.stored = value }
                        self.pending = nil
                        return true
                    }, value: { (self.pending ?? self.stored) as CFString? }, set: { self.pending = .some($0 as? String) }))
        }
    }

    func testTheEntryIsStoredAndRemoved() {
        let store = FakeStore(nil, answers: [])
        XCTAssertEqual(store.viewer.fileViewer(), .absent)
        XCTAssertTrue(store.viewer.setFileViewer(Self.id))
        XCTAssertEqual(store.stored, Self.id)
        XCTAssertEqual(store.viewer.fileViewer(), .app(Self.id))
        XCTAssertTrue(store.viewer.setFileViewer(nil))
        XCTAssertNil(store.stored)
    }

    func testAValueThatWasNotStoredIsTakenBack() {
        for (before, wanted) in [(nil, Self.id), (Self.foreign, Self.id), (Self.id, nil)] as [(String?, String?)] {
            // The second fails: the one that is to store. The third settles what was taken back, or fails as well.
            for answers in [[true, false], [true, false, false]] {
                let store = FakeStore(before, answers: answers)
                XCTAssertFalse(store.viewer.setFileViewer(wanted))
                XCTAssertEqual(store.viewer.fileViewer(), before.map(FileViewerEntry.app) ?? .absent)
                XCTAssertEqual(store.stored, before, "a later read must not store it after all")
            }
        }
    }

    func testWithoutSynchronizingTheEntryIsUnknownAndNotChanged() {
        let store = FakeStore(Self.foreign, answers: [false, false])
        XCTAssertEqual(store.viewer.fileViewer(), .unknown)
        XCTAssertFalse(store.viewer.setFileViewer(Self.id))
        XCTAssertEqual(store.viewer.fileViewer(), .app(Self.foreign))
    }

    func testUnderTestsTheRealEntryIsNeitherReadNorWrittenAndTheGuardSeesIt() {
        let before = SystemFileViewer.reachedUnderTests
        let viewer = SystemFileViewer()
        XCTAssertEqual(SystemFileViewer.reachedUnderTests, before + 1, "init")
        XCTAssertEqual(viewer.fileViewer(), .unknown)
        XCTAssertEqual(SystemFileViewer.reachedUnderTests, before + 2)
        XCTAssertFalse(viewer.setFileViewer(nil), "nothing was removed, so this must not look like success")
        XCTAssertEqual(SystemFileViewer.reachedUnderTests, before + 3)
        // The guard reports this test after its end: that report is the point of this test. Only that one: a failed
        // assertion above must stay a failure.
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { $0.compactDescription.hasPrefix("the real NSFileViewer was reached") }
        XCTExpectFailure("the guard reports the reach of the real entry", options: options)
    }
}
