import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

final class DiskAccessTests: XCTestCase {
    func testVerdictByError() {
        XCTAssertFalse(DiskAccess.verdict(forError: EPERM))
        XCTAssertFalse(DiskAccess.verdict(forError: EACCES))
        XCTAssertTrue(DiskAccess.verdict(forError: ENOENT))
        XCTAssertTrue(DiskAccess.verdict(forError: EIO))
    }

    func testReadableFileCountsAsGranted() throws {
        let scratch = try Scratch()
        let file = try scratch.file("probe.db", size: 10)
        XCTAssertTrue(DiskAccess.isGranted(probing: file.path))
    }

    func testMissingFileCountsAsGranted() throws {
        let scratch = try Scratch()
        XCTAssertTrue(DiskAccess.isGranted(probing: scratch.url.appendingPathComponent("nothing").path))
    }

    func testRefusedFileCountsAsNotGranted() throws {
        try XCTSkipIf(getuid() == 0, "root can read everything")
        let scratch = try Scratch()
        let file = try scratch.file("probe.db", size: 10)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        XCTAssertFalse(DiskAccess.isGranted(probing: file.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func testProbesTheProtectedFileWithoutReadingIt() {
        XCTAssertEqual(DiskAccess.probePath, "/Library/Application Support/com.apple.TCC/TCC.db")
    }
}

/// A window that reports a sheet it does not really have.
private final class BusyWindow: NSWindow {
    override var attachedSheet: NSWindow? { NSWindow() }
}

@MainActor
final class AccessHintTests: XCTestCase {
    private final class Recorder {
        var alerts: [NSAlert] = []
        var completions: [(NSApplication.ModalResponse) -> Void] = []
        var opened: [URL] = []
        var checks = 0
    }

    private struct Setup {
        let hint: AccessHint
        let services: Services
        let recorder: Recorder
        let window: NSWindow
    }

    private func make(granted: Bool, window custom: NSWindow? = nil, noWindow: Bool = false) throws -> Setup {
        let scratch = try Scratch()
        var services = try testServices(scratch)
        let recorder = Recorder()
        services.diskAccess = { recorder.checks += 1; return granted }
        services.openURL = { recorder.opened.append($0) }
        let window = custom ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let hint = AccessHint(services: services, window: { noWindow ? nil : window })
        hint.presentSheet = { alert, _, completion in
            recorder.alerts.append(alert)
            recorder.completions.append(completion)
        }
        withExtendedLifetime(scratch) {}
        return Setup(hint: hint, services: services, recorder: recorder, window: window)
    }

    func testHintTexts() {
        let alert = AccessHint.hintAlert()
        XCTAssertEqual(alert.messageText, "finderchen braucht Festplattenvollzugriff")
        XCTAssertEqual(
            alert.informativeText,
            "Sonst fragt macOS für viele Ordner einzeln nach, und manche bleiben leer. Schalte finderchen in den Systemeinstellungen unter „Datenschutz & Sicherheit“ ein und starte es danach neu.")
        XCTAssertEqual(alert.buttons.map(\.title), ["Systemeinstellungen öffnen", "Später"])
    }

    func testMissingAccessShowsTheSheetOnceAndSettingsButtonOpensThePage() throws {
        let s = try make(granted: false)
        s.hint.handleStart(granted: false)
        XCTAssertEqual(s.recorder.alerts.count, 1)
        XCTAssertFalse(s.services.view.value.accessHintDismissed)
        s.recorder.completions[0](.alertFirstButtonReturn)
        XCTAssertEqual(s.recorder.opened.map(\.absoluteString), ["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"])
        XCTAssertTrue(s.services.view.value.accessHintDismissed)
        s.hint.handleStart(granted: false)
        XCTAssertEqual(s.recorder.alerts.count, 1, "does not come again")
    }

    func testLaterDismissesWithoutOpeningAnything() throws {
        let s = try make(granted: false)
        s.hint.handleStart(granted: false)
        s.recorder.completions[0](.alertSecondButtonReturn)
        XCTAssertTrue(s.recorder.opened.isEmpty)
        XCTAssertTrue(s.services.view.value.accessHintDismissed)
    }

    func testGrantedAccessShowsNothingAtStart() throws {
        let s = try make(granted: true)
        s.hint.handleStart(granted: true)
        XCTAssertTrue(s.recorder.alerts.isEmpty)
    }

    func testStartChecksInTheBackgroundAndSkipsTheCheckOnceDismissed() throws {
        let s = try make(granted: false)
        s.hint.checkAtStart()
        waitUntil { s.recorder.alerts.count == 1 }
        s.services.view.value.accessHintDismissed = true
        let checks = s.recorder.checks
        s.hint.checkAtStart()
        XCTAssertEqual(s.recorder.checks, checks)
    }

    func testNoWindowMeansNotDismissed() throws {
        let s = try make(granted: false, noWindow: true)
        s.hint.handleStart(granted: false)
        XCTAssertTrue(s.recorder.alerts.isEmpty)
        XCTAssertFalse(s.services.view.value.accessHintDismissed)
    }

    func testWindowWithAnotherSheetMeansNotDismissed() throws {
        let busy = BusyWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        let s = try make(granted: false, window: busy)
        s.hint.handleStart(granted: false)
        XCTAssertTrue(s.recorder.alerts.isEmpty)
        XCTAssertFalse(s.services.view.value.accessHintDismissed)
    }

    func testMenuItemSaysSoWhenAccessIsGranted() throws {
        let s = try make(granted: true)
        s.hint.handleRequest(granted: true)
        XCTAssertEqual(s.recorder.alerts.first?.messageText, "finderchen hat Festplattenvollzugriff.")
        XCTAssertEqual(s.recorder.alerts.first?.buttons.map(\.title), ["OK"])
    }

    func testMenuItemShowsTheHintAgainAfterDismissing() throws {
        let s = try make(granted: false)
        s.services.view.value.accessHintDismissed = true
        s.hint.handleRequest(granted: false)
        XCTAssertEqual(s.recorder.alerts.first?.messageText, "finderchen braucht Festplattenvollzugriff")
    }

    func testOlderViewFileStillLoads() throws {
        let data = Data(#"{"showHidden":true}"#.utf8)
        let settings = try JSONDecoder().decode(ViewSettings.self, from: data)
        XCTAssertTrue(settings.showHidden)
        XCTAssertFalse(settings.accessHintDismissed)
        let back = try JSONDecoder().decode(ViewSettings.self, from: JSONEncoder().encode(ViewSettings(showHidden: false, accessHintDismissed: true)))
        XCTAssertTrue(back.accessHintDismissed)
    }
}
