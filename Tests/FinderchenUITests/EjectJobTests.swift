import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// Ejecting while jobs or receptions use the volume. The volume is a folder of the scratch folder, the system's
/// eject a recorder: nothing real is ever ejected. Devices come from a stand-in: everything that lies in the volume
/// folder, also through a link, is device 77, the rest device 1.
@MainActor
final class EjectJobTests: XCTestCase {
    @MainActor private struct Setup {
        let scratch: Scratch
        let services: Services
        let manager: WindowManager
        let recorder: EjectRecorder
        let backup: Volume
        /// On vol/Backup/Unterordner, which holds x.txt.
        let window: BrowserWindowController
        let sheets: SidebarEjectTests.SheetLog
        let lookups: Counter

        func url(_ path: String) -> URL { scratch.url.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
        var center: OperationCenter { services.operations }
        var inside: URL { url("vol/Backup/Unterordner") }
    }

    nonisolated private static let volumeDevice: Int32 = 77

    /// Makes the device lookups hang while it is on.
    final class Hang: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        let gate = Gate()

        func set(_ value: Bool) {
            lock.lock()
            on = value
            lock.unlock()
        }

        func pass() {
            lock.lock()
            let waits = on
            lock.unlock()
            if waits { gate.wait() }
        }
    }

    private func setup(hanging: Hang? = nil, timeout: TimeInterval = 5) throws -> Setup {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let backup = Volume(
            url: try scratch.folder("vol/Backup"), name: "Backup", isEjectable: true, isNetwork: false, freeBytes: 1,
            deviceID: "disk9", identity: "uuid:B")
        try scratch.file("vol/Backup/Unterordner/x.txt", size: 2)
        try scratch.file("elsewhere/x.txt", size: 3)
        try FileManager.default.createSymbolicLink(
            at: scratch.url.appendingPathComponent("link"), withDestinationURL: backup.url.appendingPathComponent("Unterordner"))
        services.volumes = { [backup] }
        let recorder = EjectRecorder()
        services.eject = { try await recorder.eject($0) }
        services.checkTimeout = timeout
        let root = backup.url.resolvingSymlinksInPath()
        let lookups = Counter()
        services.folderDevice = { url in
            lookups.increment()
            hanging?.pass()
            return root.contains(url.resolvingSymlinksInPath()) ? Self.volumeDevice : 1
        }
        let manager = WindowManager(services: services, showsWindows: false)
        let inside = scratch.url.appendingPathComponent("vol/Backup/Unterordner")
        let window = manager.newWindow(at: inside)
        window.waitForRows(of: inside)
        let sheets = SidebarEjectTests.SheetLog()
        window.presentSheet = { sheets.alerts.append($0) }
        waitUntil { manager.sidebar.volumes == [backup] }
        recorder.folder = { manager.controllers.map { $0.model.requestedFolder } }
        return Setup(
            scratch: scratch, services: services, manager: manager, recorder: recorder, backup: backup, window: window,
            sheets: sheets, lookups: lookups)
    }

    /// A copy of elsewhere/x.txt into `folder`, where x.txt is taken: it waits at its question.
    private func copyThatAsks(_ s: Setup, into folder: URL, from window: BrowserWindowController? = nil) {
        let window = window ?? s.window
        XCTAssertTrue(window.transfer([s.url("elsewhere/x.txt")], kind: .copy, into: folder))
        waitUntil { s.services.recorded.open.count == 1 }
    }

    private func ejectAndWaitForTheSheet(_ s: Setup, file: StaticString = #filePath, line: UInt = #line) -> String? {
        s.window.eject(s.backup)
        waitUntil(file: file, line: line) { !s.sheets.alerts.isEmpty }
        return s.sheets.alerts.first?.messageText
    }

    // MARK: - Refused

    func testAJobOnTheVolumeRefusesTheEjectBeforeAnyWindowLeaves() throws {
        let s = try setup()
        copyThatAsks(s, into: s.inside)
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Kopieren benutzt.")
        XCTAssertTrue(s.recorder.ejected.isEmpty)
        XCTAssertTrue(s.window.model.requestedFolder.isSamePlace(as: s.inside), "no window was sent home")
        XCTAssertFalse(s.manager.sidebar.isEjecting(s.backup))
        XCTAssertNil(s.manager.sidebar.ejectionRefusal(for: s.inside))
        // The mark went with the refusal: the copy goes on when it is answered.
        s.services.recorded.open[0].press(.keepBoth)
        waitUntil { s.services.isSettled }
        XCTAssertTrue(s.exists("vol/Backup/Unterordner/x 2.txt"))
    }

    func testAJobThatOnlyReadsFromTheVolumeRefusesItToo() throws {
        let s = try setup()
        let outside = try s.scratch.folder("draussen")
        try s.scratch.file("draussen/x.txt", size: 1)
        let other = s.manager.newWindow(at: outside)
        other.waitForRows(of: outside)
        XCTAssertTrue(other.transfer([s.url("vol/Backup/Unterordner/x.txt")], kind: .move, into: outside))
        waitUntil { s.services.recorded.open.count == 1 }
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Verschieben benutzt.")
        XCTAssertTrue(s.recorder.ejected.isEmpty)
        s.services.recorded.open[0].press(.cancel)
        waitUntil { s.services.isSettled }
    }

    func testAJobThroughALinkCountsByTheDeviceOfItsFolder() throws {
        let s = try setup()
        let outside = try s.scratch.folder("draussen")
        let other = s.manager.newWindow(at: outside)
        other.waitForRows(of: outside)
        copyThatAsks(s, into: s.url("link"), from: other)
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Kopieren benutzt.")
        XCTAssertTrue(s.recorder.ejected.isEmpty)
        s.services.recorded.open[0].press(.cancel)
        waitUntil { s.services.isSettled }
    }

    func testAnOpenReceptionOnTheVolumeRefusesTheEject() throws {
        let s = try setup()
        let gate = Gate()
        defer { gate.open(times: 2) }
        let promise = FakePromise([.file("a.jpg")], gate: gate)
        let drag = FakeDrag(items: [promiseItem()], on: s.scratch.pasteboard())
        s.window.drops.promisedFiles = { _ in [promise] }
        let list = s.window.list
        waitUntil { list.tableView(list.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on) == .copy }
        XCTAssertTrue(list.tableView(list.table, acceptDrop: drag, row: -1, dropOperation: .on))
        XCTAssertEqual(s.services.receptions.count, 1)
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Empfangen benutzt.")
        XCTAssertTrue(s.recorder.ejected.isEmpty)
        gate.open()
        waitUntil { s.services.receptions.count == 0 && s.services.isSettled }
        XCTAssertTrue(s.exists("vol/Backup/Unterordner/a.jpg"))
    }

    private func promiseItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString("1", forType: NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"))
        return item
    }

    func testWhenTheDevicesDoNotAnswerInTimeThePathDecides() throws {
        let hanging = Hang()
        defer { hanging.gate.open(times: 100) }
        let s = try setup(hanging: hanging, timeout: 1)
        let outside = try s.scratch.folder("draussen")
        let other = s.manager.newWindow(at: outside)
        other.waitForRows(of: outside)
        // Through the link the device would tell, but it does not answer: the path says it is elsewhere.
        copyThatAsks(s, into: s.url("link"), from: other)
        hanging.set(true)
        s.recorder.holds = true
        s.window.eject(s.backup)
        waitUntil { !s.recorder.ejected.isEmpty }
        XCTAssertTrue(s.sheets.alerts.isEmpty)
        s.recorder.failure = EjectError(volumeName: "Backup", reason: .systemRefused)
        s.recorder.release()
        waitUntil { !s.sheets.alerts.isEmpty }
        s.services.recorded.open[0].press(.cancel)
        waitUntil { s.services.isSettled }

        // On its path it counts, answer or not.
        s.sheets.alerts.removeAll()
        s.recorder.ejected.removeAll()
        s.recorder.failure = nil
        hanging.set(false)
        s.window.go(to: s.inside)
        s.window.waitForRows(of: s.inside)
        copyThatAsks(s, into: s.inside, from: other)
        hanging.set(true)
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Kopieren benutzt.")
        XCTAssertTrue(s.recorder.ejected.isEmpty)
        hanging.set(false)
        s.services.recorded.open[0].press(.cancel)
        waitUntil { s.services.isSettled }
    }

    func testTheDevicesAreNeverAskedOnTheMainThread() throws {
        let s = try setup()
        var services = s.services
        let onMain = Counter()
        let lookups = s.lookups
        let inner = services.folderDevice
        services.folderDevice = { url in
            if Thread.isMainThread { onMain.increment() }
            return inner(url)
        }
        let manager = WindowManager(services: services, showsWindows: false)
        let window = manager.newWindow(at: s.inside)
        window.waitForRows(of: s.inside)
        let sheets = SidebarEjectTests.SheetLog()
        window.presentSheet = { sheets.alerts.append($0) }
        waitUntil { manager.sidebar.volumes == [s.backup] }
        copyThatAsks(s, into: s.inside, from: window)
        let before = lookups.value
        window.eject(s.backup)
        waitUntil { !sheets.alerts.isEmpty }
        XCTAssertGreaterThan(lookups.value, before)
        XCTAssertEqual(onMain.value, 0)
        s.services.recorded.open[0].press(.cancel)
        waitUntil { s.services.isSettled }
    }

    // MARK: - While ejecting

    func testAJobThatComesWhileTheVolumeIsEjectedFailsAndChangesNothing() throws {
        let s = try setup()
        s.recorder.holds = true
        s.window.eject(s.backup)
        waitUntil { !s.recorder.ejected.isEmpty }
        let request = TransferRequest(kind: .copy, sources: [s.url("elsewhere/x.txt")], folder: s.url("vol/Backup"))
        var outcome: OperationOutcome?
        Task { outcome = await s.center.transfer(request, decider: NoQuestions(), prepared: {}) }
        waitUntil { outcome != nil }
        XCTAssertEqual(outcome?.failure?.reason, .ejecting("Backup"))
        XCTAssertEqual(Strings.message(for: try XCTUnwrap(outcome?.failure)), "„Backup“ wird gerade ausgeworfen.")
        XCTAssertFalse(s.exists("vol/Backup/x.txt"))
        s.recorder.failure = EjectError(volumeName: "Backup", reason: .systemRefused)
        s.recorder.release()
        waitUntil { !s.sheets.alerts.isEmpty }
        // The mark goes at the end, however the eject ended.
        outcome = nil
        Task { outcome = await s.center.transfer(request, decider: NoQuestions(), prepared: {}) }
        waitUntil { outcome != nil }
        XCTAssertNil(outcome?.failure)
        XCTAssertTrue(s.exists("vol/Backup/x.txt"))
    }

    func testTheSentenceNamesAnUndoAndAReceiveJob() throws {
        let s = try setup()
        var renamed: Result<URL, FileFailure>?
        Task { renamed = await s.center.rename(s.url("vol/Backup/Unterordner/x.txt"), to: "y.txt") }
        waitUntil { renamed != nil }
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        s.center.hooks.beforeRun = { _ in hold.wait() }
        s.window.undoOperation(nil)
        waitUntil { !s.center.jobs.isEmpty }
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Zurücknehmen benutzt.")
        hold.signal()
        s.center.hooks.beforeRun = nil
        waitUntil { s.services.isSettled }
        XCTAssertTrue(s.exists("vol/Backup/Unterordner/x.txt"))

        s.sheets.alerts.removeAll()
        XCTAssertTrue(s.window.receive([FakePromise([.file("x.txt")])], into: s.inside))
        waitUntil { s.services.recorded.open.count == 1 }
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Empfangen benutzt.")
        s.services.recorded.open[0].press(.skip)
        waitUntil { s.services.isSettled && s.services.receptions.count == 0 }
    }

    func testADropOfPromisesOntoAVolumeBeingEjectedIsRefusedAtOnce() throws {
        let s = try setup()
        let outside = s.url("elsewhere")
        let other = s.manager.newWindow(at: outside)
        other.waitForRows(of: outside)
        var beeps = 0
        other.beep = { beeps += 1 }
        s.recorder.holds = true
        s.window.eject(s.backup)
        waitUntil { !s.recorder.ejected.isEmpty }
        let promise = FakePromise([.file("a.jpg")])
        XCTAssertFalse(other.receive([promise], into: s.url("vol/Backup")))
        XCTAssertEqual(promise.folders, [], "no folder of ours was made there")
        XCTAssertEqual(s.services.receptions.count, 0)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: s.url("vol/Backup").path).sorted(), ["Unterordner"])
        s.recorder.release()
        waitUntil { s.manager.sidebar.ejectionRefusal(for: s.url("vol/Backup")) == nil }
    }

    func testUndoOnTheVolumeWhileItIsEjectedIsRefusedAndTheEntryStays() throws {
        let s = try setup()
        var renamed: Result<URL, FileFailure>?
        Task { renamed = await s.center.rename(s.url("vol/Backup/Unterordner/x.txt"), to: "y.txt") }
        waitUntil { renamed != nil }
        XCTAssertEqual(s.center.undoAction, .rename)
        s.recorder.holds = true
        s.window.eject(s.backup)
        waitUntil { !s.recorder.ejected.isEmpty }
        s.window.undoOperation(nil)
        waitUntil { s.services.recorded.open.count == 1 }
        XCTAssertEqual(s.services.recorded.open[0].content.title, "„Backup“ wird gerade ausgeworfen.")
        XCTAssertNil(s.services.recorded.open[0].content.detail)
        XCTAssertEqual(s.center.undoAction, .rename, "the entry stays")
        XCTAssertTrue(s.exists("vol/Backup/Unterordner/y.txt"))
        s.services.recorded.open[0].press(.ok)
        s.recorder.failure = EjectError(volumeName: "Backup", reason: .systemRefused)
        s.recorder.release()
        waitUntil { !s.sheets.alerts.isEmpty }
        s.window.undoOperation(nil)
        waitUntil { s.exists("vol/Backup/Unterordner/x.txt") }
        XCTAssertNil(s.center.undoAction)
    }

    // MARK: - Windows reached through a link

    func testAWindowThatReachedTheVolumeThroughALinkLeavesIt() throws {
        let s = try setup()
        let linked = s.manager.newWindow(at: s.url("link"))
        linked.waitForRows(of: s.url("link"))
        waitUntil { linked.model.folderDevice == Self.volumeDevice }
        XCTAssertTrue(s.manager.sidebar.isUsingVolume(s.backup.url, Self.volumeDevice))
        s.recorder.holds = true
        s.window.eject(s.backup)
        waitUntil { !s.recorder.ejected.isEmpty }
        XCTAssertFalse(s.recorder.foldersAtCall.contains { $0.lastPathComponent == "link" })
        XCTAssertEqual(s.recorder.foldersAtCall.filter { $0.lastPathComponent == "home" }.count, 2)
        // A folder whose device is known is refused while the volume is ejected, whatever its path.
        XCTAssertEqual(s.manager.sidebar.ejectionRefusal(for: s.url("link"), device: Self.volumeDevice), "Backup wird gerade ausgeworfen.")
        XCTAssertNil(s.manager.sidebar.ejectionRefusal(for: s.url("link"), device: 1))
        XCTAssertNil(s.manager.sidebar.ejectionRefusal(for: s.url("link")))
        s.recorder.release()
        waitUntil { !s.manager.sidebar.isEjecting(s.backup) }
        XCTAssertNil(s.manager.sidebar.ejectionRefusal(for: s.url("link"), device: Self.volumeDevice))
    }

    func testAPackAndAnUnpackOnTheVolumeRefuseTheEjectInTheirOwnWords() throws {
        let s = try setup()
        try s.scratch.file("vol/Backup/Unterordner/gesperrt.txt", size: 2)
        try s.scratch.file("vol/Backup/Unterordner/gesperrt.zip", size: 2)
        for name in ["gesperrt.txt", "gesperrt.zip"] {
            let path = s.url("vol/Backup/Unterordner/" + name).path
            XCTAssertEqual(chmod(path, 0), 0)
            addTeardownBlock { chmod(path, 0o644) }
        }
        s.window.reload()
        waitUntil { s.window.list.items.count == 3 }
        s.window.pack(s.window.list.items.filter { $0.name == "gesperrt.txt" }, in: s.inside)
        waitUntil { s.services.recorded.open.count == 1 }
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Packen benutzt.")
        s.services.recorded.open[0].press(.cancel)
        waitUntil { s.services.isSettled }
        s.sheets.alerts.removeAll()
        s.window.unpack(s.window.list.items.filter { $0.name == "gesperrt.zip" }, in: s.inside)
        waitUntil { s.services.recorded.open.count == 1 }
        XCTAssertEqual(ejectAndWaitForTheSheet(s), "„Backup“ wird noch zum Entpacken benutzt.")
        XCTAssertTrue(s.recorder.ejected.isEmpty)
        s.services.recorded.open[0].press(.cancel)
        waitUntil { s.services.isSettled }
    }
}

/// A decider for jobs that must not ask: every question is a cancel.
private struct NoQuestions: TransferDecider {
    func resolve(_ conflict: Conflict) -> (choice: ConflictChoice, forAll: Bool)? { nil }
    func handle(_ failure: FileFailure) -> FailureChoice { .cancel }
    func confirmPermanentDeletion(of urls: [URL]) -> Bool { false }
}
