import UniformTypeIdentifiers
import XCTest

@testable import FinderchenKit

/// A registry that does what the test says when a default is to change. Never the system.
private final class ScriptedApps: AppRegistry, @unchecked Sendable {
    struct Answer {
        /// The default afterwards; `nil` leaves it.
        var sets: AppInfo?
        var error: Error?
    }

    private let lock = NSLock()
    private var defaults: [UTType: AppInfo]
    private var answers: [UTType: Answer]
    private var log: [String] = []
    private var held: Set<UTType>
    private var waiting: [UTType: CheckedContinuation<Void, Never>] = [:]

    /// `held`: the types whose question stays open until `release`.
    init(defaults: [UTType: AppInfo] = [:], answers: [UTType: Answer] = [:], held: Set<UTType> = []) {
        self.defaults = defaults
        self.answers = answers
        self.held = held
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    /// "ask" and "answered" of every change, with the type.
    var events: [String] { locked { log } }
    func isWaiting(for type: UTType) -> Bool { locked { waiting[type] != nil } }

    func release(_ type: UTType) {
        let continuation = locked {
            held.remove(type)
            return waiting.removeValue(forKey: type)
        }
        continuation?.resume()
    }

    func apps(for type: UTType) -> [AppInfo] { [] }
    func defaultApp(for type: UTType) -> AppInfo? { locked { defaults[type] } }
    func info(of app: URL) -> AppInfo { AppInfo(url: app, bundleID: nil, name: app.lastPathComponent, version: nil) }

    func setDefault(_ app: URL, for type: UTType) async throws {
        locked { log.append("ask \(type.identifier)") }
        await withCheckedContinuation { continuation in
            let goesOn = locked {
                if held.contains(type) { waiting[type] = continuation }
                return !held.contains(type)
            }
            if goesOn { continuation.resume() }
        }
        let answer = locked {
            log.append("answered \(type.identifier)")
            if let new = answers[type]?.sets { defaults[type] = new }
            return answers[type]
        }
        if let error = answer?.error { throw error }
    }
}

@MainActor
final class DefaultAppChangeTests: XCTestCase {
    private typealias Outcome = DefaultAppChange.Outcome
    private typealias TypeResult = DefaultAppChange.TypeResult

    private static let attribute = "com.apple.LaunchServices.OpenWith"
    private static let otherAttribute = "net.example.finderchen-test"

    private func app(_ name: String, id: String? = nil, in folder: String = "apps") -> AppInfo {
        AppInfo(
            url: URL(fileURLWithPath: "/nowhere/\(folder)/\(name).app", isDirectory: true), bundleID: id, name: name,
            version: nil)
    }

    private lazy var old = app("Old", id: "test.old")
    private lazy var new = app("New", id: "test.new")
    /// What the system reports when the user keeps the old application.
    private let kept = NSError(
        domain: NSCocoaErrorDomain, code: 256,
        userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -128)])

    private func results(
        _ apps: ScriptedApps, _ app: AppInfo, _ types: [UTType] = [.pdf]
    ) async -> [DefaultAppChange.Result] {
        let outcome = await DefaultAppChange(registry: apps, removeOverride: { _ in true }).run(app, types: types, files: [])
        XCTAssertEqual(outcome.results.map(\.type), types)
        return outcome.results.map(\.result)
    }

    // MARK: - What is true afterwards

    func testAcceptedIsChanged() async {
        let apps = ScriptedApps(defaults: [.pdf: old], answers: [.pdf: .init(sets: new)])
        let found = await results(apps, new)
        XCTAssertEqual(found, [.changed])
        XCTAssertEqual(apps.events.first, "ask com.adobe.pdf")
    }

    func testKeptIsUnchangedWithTheOldApplication() async {
        let found = await results(ScriptedApps(defaults: [.pdf: old], answers: [.pdf: .init(error: kept)]), new)
        XCTAssertEqual(found, [.unchanged(old)])
        let none = await results(ScriptedApps(answers: [.pdf: .init(error: kept)]), new)
        XCTAssertEqual(none, [.unchanged(nil)], "there was no default")
    }

    func testTheRegistryDecidesNotTheError() async {
        let silent = await results(ScriptedApps(defaults: [.pdf: old]), new)
        XCTAssertEqual(silent, [.unchanged(old)], "no error, but the old application is still there")
        let loud = await results(ScriptedApps(defaults: [.pdf: old], answers: [.pdf: .init(sets: new, error: kept)]), new)
        XCTAssertEqual(loud, [.changed], "an error, but the new application is there")
    }

    func testWhatIsTheDefaultAlreadyIsNotAskedFor() async {
        let apps = ScriptedApps(defaults: [.pdf: new])
        let found = await results(apps, new)
        XCTAssertEqual(found, [.alreadySet])
        XCTAssertEqual(apps.events, [])
    }

    func testApplicationsAreComparedByIdentifierAndWithoutOneByPath() async {
        let moved = app("New", id: "test.new", in: "elsewhere")
        let sameID = await results(ScriptedApps(defaults: [.pdf: moved]), new)
        XCTAssertEqual(sameID, [.alreadySet], "another copy of the same application")

        let plain = app("Plain")
        var withoutSlash = plain
        withoutSlash.url = URL(fileURLWithPath: plain.url.path, isDirectory: false)
        let samePath = await results(ScriptedApps(defaults: [.pdf: withoutSlash]), plain)
        XCTAssertEqual(samePath, [.alreadySet])

        let elsewhere = app("Plain", in: "elsewhere")
        let otherPath = await results(ScriptedApps(defaults: [.pdf: elsewhere]), plain)
        XCTAssertEqual(otherPath, [.unchanged(elsewhere)], "two applications without an identifier are not the same")
    }

    func testARefusedTypeDoesNotStopTheNext() async {
        let apps = ScriptedApps(
            defaults: [.pdf: old, .plainText: old], answers: [.pdf: .init(error: kept), .plainText: .init(sets: new)])
        let found = await results(apps, new, [.pdf, .plainText])
        XCTAssertEqual(found, [.unchanged(old), .changed])
        XCTAssertEqual(
            apps.events,
            ["ask com.adobe.pdf", "answered com.adobe.pdf", "ask public.plain-text", "answered public.plain-text"])
    }

    // MARK: - One at a time

    private func until(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(30)
        while !(await condition()) {
            guard Date() < deadline else { return XCTFail("timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func testASecondChangeWaitsUntilTheFirstIsAnswered() async {
        let apps = ScriptedApps(
            defaults: [.pdf: old, .plainText: old, .png: old],
            answers: [.pdf: .init(error: kept), .plainText: .init(sets: new), .png: .init(sets: new)], held: [.pdf])
        let change = DefaultAppChange(registry: apps, removeOverride: { _ in true })
        let new = new
        let first = Task { await change.run(new, types: [.pdf], files: []) }
        await until("the first question") { apps.isWaiting(for: .pdf) }
        let second = Task { await change.run(new, types: [.plainText], files: []) }
        // Either it waits its turn, or it has wrongly asked: then the next assertion says so.
        await until("the second change") { await change.waitingCount == 1 || apps.events.count > 1 }
        let third = Task { await change.run(new, types: [.png], files: []) }
        await until("the third change") { await change.waitingCount == 2 || apps.events.count > 1 }
        XCTAssertEqual(apps.events, ["ask com.adobe.pdf"], "nothing else begins while the first question is open")

        apps.release(.pdf)
        let outcomes = await [first.value, second.value, third.value]
        XCTAssertEqual(outcomes, [
            Outcome(results: [TypeResult(type: .pdf, result: .unchanged(old))], keptOverrides: []),
            Outcome(results: [TypeResult(type: .plainText, result: .changed)], keptOverrides: []),
            Outcome(results: [TypeResult(type: .png, result: .changed)], keptOverrides: []),
        ])
        XCTAssertEqual(apps.events, [
            "ask com.adobe.pdf", "answered com.adobe.pdf", "ask public.plain-text", "answered public.plain-text",
            "ask public.png", "answered public.png",
        ])
        let left = await change.waitingCount
        XCTAssertEqual(left, 0)
        let later = await change.run(new, types: [.png], files: [])
        XCTAssertEqual(later.results.map(\.result), [.alreadySet], "the turn is free again")
    }

    // MARK: - The choice stored at a file

    private func set(_ name: String, at path: String, line: UInt = #line) {
        XCTAssertEqual(setxattr(path, name, "x", 1, 0, XATTR_NOFOLLOW), 0, String(cString: strerror(errno)), line: line)
    }

    private func has(_ name: String, at path: String) -> Bool { getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0 }

    /// A file with content, the choice of an application and another attribute.
    private func markedFile(_ name: String, in folder: TempFolder) throws -> URL {
        let file = folder.url.appendingPathComponent(name)
        try Data("content".utf8).write(to: file)
        set(Self.attribute, at: file.path)
        set(Self.otherAttribute, at: file.path)
        return file
    }

    func testTheChoiceAtTheFileGoesWithAChangeAndNothingElse() async throws {
        let folder = try TempFolder()
        let file = try markedFile("a.pdf", in: folder)
        let apps = ScriptedApps(defaults: [.pdf: old], answers: [.pdf: .init(sets: new)])
        let outcome = await DefaultAppChange(registry: apps).run(new, types: [.pdf], files: [file])
        XCTAssertEqual(outcome, Outcome(results: [TypeResult(type: .pdf, result: .changed)], keptOverrides: []))
        XCTAssertFalse(has(Self.attribute, at: file.path))
        XCTAssertTrue(has(Self.otherAttribute, at: file.path))
        XCTAssertEqual(try Data(contentsOf: file), Data("content".utf8))
    }

    func testTheChoiceAtTheFileAlsoGoesWhenTheDefaultIsRightAlready() async throws {
        let folder = try TempFolder()
        let file = try markedFile("a.pdf", in: folder)
        let outcome = await DefaultAppChange(registry: ScriptedApps(defaults: [.pdf: new])).run(new, types: [.pdf], files: [file])
        XCTAssertEqual(outcome.results.map(\.result), [.alreadySet])
        XCTAssertFalse(has(Self.attribute, at: file.path), "it would win over the default")
    }

    func testOnlyFilesOfAChangedTypeLoseTheirChoice() async throws {
        let folder = try TempFolder()
        let refused = try markedFile("a.PDF", in: folder)
        let changed = try markedFile("b.txt", in: folder)
        let package = try folder.folder("c.rtfd")
        set(Self.attribute, at: package.path)
        let link = folder.url.appendingPathComponent("d.rtfd", isDirectory: false)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "c.rtfd")
        set(Self.attribute, at: link.path)
        let rtfd = try XCTUnwrap(UTType(filenameExtension: "rtfd", conformingTo: .package))
        let apps = ScriptedApps(
            defaults: [.pdf: old], answers: [.pdf: .init(error: kept), .plainText: .init(sets: new), rtfd: .init(sets: new)])
        let outcome = await DefaultAppChange(registry: apps)
            .run(new, types: [.pdf, .plainText, rtfd], files: [refused, changed, package, link])
        XCTAssertEqual(outcome.results.map(\.result), [.unchanged(old), .changed, .changed])
        XCTAssertEqual(outcome.keptOverrides, [])
        XCTAssertTrue(has(Self.attribute, at: refused.path))
        XCTAssertFalse(has(Self.attribute, at: changed.path))
        XCTAssertFalse(has(Self.attribute, at: package.path))
        XCTAssertFalse(has(Self.attribute, at: link.path), "a link to a package has the type of the package")
    }

    func testALinkLosesItsOwnChoiceAndItsTargetKeepsIts() throws {
        let folder = try TempFolder()
        let target = try markedFile("target.pdf", in: folder)
        let link = folder.url.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertTrue(DefaultAppChange.removeOverride(link), "nothing to remove at the link itself")
        XCTAssertTrue(has(Self.attribute, at: target.path))
        set(Self.attribute, at: link.path)
        XCTAssertTrue(DefaultAppChange.removeOverride(link))
        XCTAssertFalse(has(Self.attribute, at: link.path))
        XCTAssertTrue(has(Self.attribute, at: target.path))
    }

    func testAFileThatCannotBeChangedIsNamed() async throws {
        let folder = try TempFolder()
        let locked = try markedFile("locked.pdf", in: folder)
        let free = try markedFile("free.pdf", in: folder)
        XCTAssertEqual(chmod(locked.path, 0o444), 0)
        let apps = ScriptedApps(defaults: [.pdf: old], answers: [.pdf: .init(sets: new)])
        let outcome = await DefaultAppChange(registry: apps).run(new, types: [.pdf], files: [locked, free])
        XCTAssertEqual(outcome.keptOverrides, [locked])
        XCTAssertTrue(has(Self.attribute, at: locked.path))
        XCTAssertFalse(has(Self.attribute, at: free.path))
    }

    func testNothingToRemoveIsSuccess() throws {
        let folder = try TempFolder()
        let plain = folder.url.appendingPathComponent("plain.pdf")
        try Data().write(to: plain)
        XCTAssertTrue(DefaultAppChange.removeOverride(plain))
        XCTAssertEqual(chmod(plain.path, 0o444), 0)
        XCTAssertTrue(DefaultAppChange.removeOverride(plain), "write-protected, but there is nothing to remove")
        XCTAssertTrue(DefaultAppChange.removeOverride(folder.url.appendingPathComponent("gone.pdf")), "deleted meanwhile")
    }

    func testTheChoiceIsRemovedOffTheMainThread() async {
        let apps = ScriptedApps(defaults: [.pdf: new])
        let change = DefaultAppChange(registry: apps, removeOverride: { _ in !Thread.isMainThread })
        let new = new
        let file = URL(fileURLWithPath: "/nowhere/a.pdf")
        let outcome = await Task { @MainActor in await change.run(new, types: [.pdf], files: [file]) }.value
        XCTAssertEqual(outcome.keptOverrides, [])
    }
}
