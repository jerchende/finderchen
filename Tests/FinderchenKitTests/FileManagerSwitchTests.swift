import UniformTypeIdentifiers
import XCTest

@testable import FinderchenKit

/// Stands in for both places the switch changes and logs every change in one list. Never the system.
private final class FakeSystem: AppRegistry, FileManagerRegistry, @unchecked Sendable {
    /// What happens when the application for a type is to change.
    enum Reply { case accept, keep, fail, silent, acceptWithError }

    private let lock = NSLock()
    private var defaults: [UTType: AppInfo]
    private var entry: String?
    private var log: [String] = []
    /// The open ones, the oldest first.
    private var questions: [CheckedContinuation<Void, Never>] = []
    private let known: [AppInfo]
    private let reply: Reply
    private let holds: Bool
    private let isWritable: Bool

    /// `holds`: every question stays open until `answer`. `isWritable`: false loses every change of the file viewer.
    init(
        folders: AppInfo?, viewer: String?, known: [AppInfo], reply: Reply = .accept, holds: Bool = false,
        isWritable: Bool = true
    ) {
        defaults = [:]
        defaults[.folder] = folders
        entry = viewer
        self.known = known
        self.reply = reply
        self.holds = holds
        self.isWritable = isWritable
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    var changes: [String] { locked { log } }
    var viewer: String? { locked { entry } }
    var isAsking: Bool { locked { !questions.isEmpty } }

    /// Answers the oldest open question.
    func answer() {
        locked { questions.isEmpty ? nil : questions.removeFirst() }?.resume()
    }

    private func offMainThread(_ call: StaticString = #function) {
        if Thread.isMainThread { XCTFail("\(call) was called on the main thread") }
    }

    func apps(for type: UTType) -> [AppInfo] { [] }

    func defaultApp(for type: UTType) -> AppInfo? {
        offMainThread()
        return locked { defaults[type] }
    }

    func info(of app: URL) -> AppInfo {
        known.first { $0.url == app } ?? AppInfo(url: app, bundleID: nil, name: "", version: nil)
    }

    func setDefault(_ app: URL, for type: UTType) async throws {
        locked { log.append("\(type.identifier) \(app.path)") }
        if holds { await withCheckedContinuation { continuation in locked { questions.append(continuation) } } }
        if reply == .accept || reply == .acceptWithError { locked { defaults[type] = info(of: app) } }
        switch reply {
        case .accept, .silent: return
        // What the system reports when the user keeps the old application.
        case .keep:
            throw NSError(
                domain: NSCocoaErrorDomain, code: 256,
                userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -128)])
        case .fail, .acceptWithError:
            throw NSError(
                domain: NSCocoaErrorDomain, code: 256,
                userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -10814)])
        }
    }

    func fileViewer() -> String? {
        offMainThread()
        return locked { entry }
    }

    func setFileViewer(_ bundleID: String?) -> Bool {
        offMainThread()
        return locked {
            log.append("viewer \(bundleID ?? "removed")")
            if isWritable { entry = bundleID }
            return entry == bundleID
        }
    }
}

/// `ReachGuard` fails any test that reaches the user's own entry.
final class FileManagerSwitchTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        ReachGuard.install()
    }

    private typealias State = FileManagerSwitch.State

    private static let id = "test.own"
    private static let foreign = "test.foreign"
    private let own = AppInfo(
        url: URL(fileURLWithPath: "/nowhere/Own.app", isDirectory: true), bundleID: id, name: "Own", version: "2.0")
    private let finder = AppInfo(
        url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true),
        bundleID: "com.apple.finder", name: "Finder", version: "1.0")

    private let setsOwnFolders = "public.folder /nowhere/Own.app"
    private let setsFinderFolders = "public.folder /System/Library/CoreServices/Finder.app"
    private let setsOwnViewer = "viewer test.own"
    private let removesViewer = "viewer removed"

    /// `folders`: whether the switch's own application is the one for folders, else the Finder.
    private func system(
        folders: Bool, viewer: String?, _ reply: FakeSystem.Reply = .accept, holds: Bool = false, isWritable: Bool = true
    ) -> FakeSystem {
        FakeSystem(
            folders: folders ? own : finder, viewer: viewer, known: [own, finder], reply: reply, holds: holds,
            isWritable: isWritable)
    }

    private func makeSwitch(_ system: FakeSystem, change: DefaultAppChange? = nil) -> FileManagerSwitch {
        FileManagerSwitch(
            app: own.url, bundleID: Self.id, apps: system, viewer: system, change: change ?? DefaultAppChange(registry: system))
    }

    /// Read off the main thread, as in the app.
    private func state(_ system: FakeSystem) async -> State {
        let toggle = makeSwitch(system)
        return await Task.detached { toggle.state() }.value
    }

    // MARK: - On

    func testOnSetsFoldersFirstAndThenTheViewer() async {
        let system = system(folders: false, viewer: nil)
        let outcome = await makeSwitch(system).turnOn()
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(system.changes, [setsOwnFolders, setsOwnViewer])
    }

    func testKeepingTheOldApplicationForFoldersLeavesTheViewerAlone() async {
        for viewer in [nil, Self.foreign, Self.id] {
            let system = system(folders: false, viewer: viewer, .keep)
            let outcome = await makeSwitch(system).turnOn()
            XCTAssertEqual(outcome, .declined)
            XCTAssertEqual(system.changes, [setsOwnFolders], "the viewer is never changed")
        }
    }

    func testAnotherFailureForFoldersIsNotCalledDeclined() async {
        for reply in [FakeSystem.Reply.fail, .silent] {
            let system = system(folders: false, viewer: nil, reply)
            let outcome = await makeSwitch(system).turnOn()
            XCTAssertEqual(outcome, .failed(State(folders: false, reveals: false)))
            XCTAssertEqual(system.changes, [setsOwnFolders])
        }
        let half = await makeSwitch(system(folders: false, viewer: Self.id, .fail)).turnOn()
        XCTAssertEqual(half, .partly(State(folders: false, reveals: true)))
    }

    func testAnErrorDoesNotCountWhenFoldersAreOursAfterwards() async {
        let system = system(folders: false, viewer: nil, .acceptWithError)
        let outcome = await makeSwitch(system).turnOn()
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(system.changes, [setsOwnFolders, setsOwnViewer])
    }

    func testAViewerThatCannotBeWrittenIsPartly() async {
        let outcome = await makeSwitch(system(folders: false, viewer: Self.foreign, isWritable: false)).turnOn()
        XCTAssertEqual(outcome, .partly(State(folders: true, reveals: false)))
    }

    func testOnReplacesAnotherFileManager() async {
        let system = system(folders: false, viewer: Self.foreign)
        let outcome = await makeSwitch(system).turnOn()
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(system.viewer, Self.id)
    }

    func testOnOnlyChangesWhatIsMissing() async {
        let both = system(folders: true, viewer: Self.id)
        let nothing = await makeSwitch(both).turnOn()
        XCTAssertEqual(nothing, .done)
        XCTAssertEqual(both.changes, [])

        let halfway = system(folders: true, viewer: nil)
        let viewer = await makeSwitch(halfway).turnOn()
        XCTAssertEqual(viewer, .done)
        XCTAssertEqual(halfway.changes, [setsOwnViewer], "the system is not asked about folders again")
    }

    // MARK: - Off

    func testOffGivesFoldersToTheFinderAndRemovesTheEntry() async {
        let system = system(folders: true, viewer: Self.id)
        let outcome = await makeSwitch(system).turnOff()
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(Set(system.changes), [setsFinderFolders, removesViewer])
        XCTAssertEqual(system.changes.count, 2)
    }

    func testKeepingFoldersStillRemovesTheEntry() async {
        let system = system(folders: true, viewer: Self.id, .keep)
        let outcome = await makeSwitch(system).turnOff()
        XCTAssertEqual(outcome, .partly(State(folders: true, reveals: false)))
        XCTAssertNil(system.viewer)
    }

    func testOffWithoutAnythingToRemoveIsDeclinedWhenTheUserKeepsFolders() async {
        let kept = await makeSwitch(system(folders: true, viewer: Self.foreign, .keep)).turnOff()
        XCTAssertEqual(kept, .declined, "nothing changed, because the user said so")
        let failed = await makeSwitch(system(folders: true, viewer: nil, .fail)).turnOff()
        XCTAssertEqual(failed, .partly(State(folders: true, reveals: false)))
    }

    func testOffThatCannotRemoveTheEntry() async {
        let half = await makeSwitch(system(folders: true, viewer: Self.id, isWritable: false)).turnOff()
        XCTAssertEqual(half, .partly(State(folders: false, reveals: true)))
        for reply in [FakeSystem.Reply.keep, .fail] {
            let neither = await makeSwitch(system(folders: true, viewer: Self.id, reply, isWritable: false)).turnOff()
            XCTAssertEqual(neither, .failed(State(folders: true, reveals: true)), "more than the user's no went wrong")
        }
    }

    func testOffWhenItIsOffChangesNothing() async {
        let system = system(folders: false, viewer: nil)
        let outcome = await makeSwitch(system).turnOff()
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(system.changes, [])
    }

    func testOffLeavesOtherApplicationsAlone() async {
        let foreignViewer = system(folders: true, viewer: Self.foreign)
        let folders = await makeSwitch(foreignViewer).turnOff()
        XCTAssertEqual(folders, .done)
        XCTAssertEqual(foreignViewer.changes, [setsFinderFolders])

        let other = AppInfo(
            url: URL(fileURLWithPath: "/nowhere/Other.app", isDirectory: true), bundleID: Self.foreign, name: "Other", version: nil)
        let foreignFolders = FakeSystem(folders: other, viewer: Self.id, known: [own, finder, other])
        let viewer = await makeSwitch(foreignFolders).turnOff()
        XCTAssertEqual(viewer, .done)
        XCTAssertEqual(foreignFolders.changes, [removesViewer])
    }

    // MARK: - One at a time

    private func until(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(30)
        while !(await condition()) {
            guard Date() < deadline else { return XCTFail("timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func testTheSwitchWaitsForAnOpenQuestionAboutAFileType() async {
        let system = system(folders: false, viewer: nil, holds: true)
        let change = DefaultAppChange(registry: system)
        let toggle = makeSwitch(system, change: change)
        let own = own
        let first = Task.detached { await change.run(own, types: [.pdf], files: [], timeLimit: 30) }
        await until("the first question") { system.isAsking }
        let second = Task.detached { await toggle.turnOn() }
        // Either it waits its turn, or it has wrongly asked: then the next assertion says so.
        await until("the switch") { await change.waitingCount == 1 || system.changes.count > 1 }
        XCTAssertEqual(system.changes, ["com.adobe.pdf /nowhere/Own.app"])
        system.answer()
        _ = await first.value
        await until("the question about folders") { system.isAsking }
        system.answer()
        let outcome = await second.value
        XCTAssertEqual(outcome, .done)
    }

    func testOffDuringTheQuestionOfOnSeesWhatOnHasDone() async {
        let system = system(folders: false, viewer: nil, holds: true)
        let change = DefaultAppChange(registry: system)
        let toggle = makeSwitch(system, change: change)
        let on = Task.detached { await toggle.turnOn() }
        await until("the question of on") { system.isAsking }
        let off = Task.detached { await toggle.turnOff() }
        await until("off") { await change.waitingCount == 1 }
        system.answer()
        let first = await on.value
        XCTAssertEqual(first, .done)
        await until("the question of off") { system.isAsking }
        system.answer()
        let second = await off.value
        XCTAssertEqual(second, .done)
        let after = await state(system)
        XCTAssertEqual(after, State(folders: false, reveals: false))
        XCTAssertEqual(Set(system.changes), [setsOwnFolders, setsOwnViewer, setsFinderFolders, removesViewer])
    }

    // MARK: - What is true now

    func testTheStateIsReadFromBothPlaces() async {
        for (folders, viewer, isOn) in [
            (true, Self.id, true), (true, Self.foreign, false), (false, Self.id, false), (false, nil, false),
        ] as [(Bool, String?, Bool)] {
            let found = await state(system(folders: folders, viewer: viewer))
            XCTAssertEqual(found, State(folders: folders, reveals: viewer == Self.id))
            XCTAssertEqual(found.isOn, isOn)
        }
        let none = await state(FakeSystem(folders: nil, viewer: nil, known: []))
        XCTAssertEqual(none, State(folders: false, reveals: false))
    }

    func testAnotherVersionOrPlaceIsStillTheSameFileManager() async {
        var updated = own
        updated.version = "3.0"
        updated.url = URL(fileURLWithPath: "/elsewhere/Own.app", isDirectory: true)
        let found = await state(FakeSystem(folders: updated, viewer: Self.id, known: []))
        XCTAssertTrue(found.isOn)
    }

    func testOnlyAnAppInAnApplicationsFolderIsInstalled() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        func isInstalled(_ path: String) -> Bool {
            let system = system(folders: false, viewer: nil)
            return FileManagerSwitch(
                app: URL(fileURLWithPath: path, isDirectory: true), bundleID: Self.id, apps: system, viewer: system,
                change: DefaultAppChange(registry: system)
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

    func testUnderTestsTheRealEntryIsNeitherReadNorWrittenAndTheGuardSeesIt() {
        let before = SystemFileViewer.reachedUnderTests
        XCTAssertNil(SystemFileViewer().fileViewer())
        XCTAssertEqual(SystemFileViewer.reachedUnderTests, before + 1)
        XCTAssertFalse(SystemFileViewer().setFileViewer(nil), "nothing was removed, so this must not look like success")
        XCTAssertEqual(SystemFileViewer.reachedUnderTests, before + 2)
        // The guard reports this test after its end: that report is the point of this test. Only that one: a failed
        // assertion above must stay a failure.
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { $0.compactDescription.hasPrefix("the real NSFileViewer was reached") }
        XCTExpectFailure("the guard reports the reach of the real entry", options: options)
    }
}
