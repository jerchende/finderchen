import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// A throwaway folder that removes itself on `deinit`.
final class Scratch {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("finderchen-ui-test-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func folder(_ path: String) throws -> URL {
        let folder = url.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @discardableResult
    func file(_ path: String, size: Int = 0) throws -> URL {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: size).write(to: file)
        return file
    }
}

@MainActor
func waitUntil(_ timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    XCTAssertTrue(condition(), "timed out", file: file, line: line)
}

final class OpenerLog {
    var urls: [URL] = []
}

/// A Trash inside the scratch folder: moves an item there under a free name. The user's own Trash is out of
/// reach of every test.
struct FakeTrasher: Trasher {
    let folder: URL

    func trash(_ url: URL) throws -> URL {
        var target = folder.appendingPathComponent(url.lastPathComponent)
        var number = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(number) \(url.lastPathComponent)")
            number += 1
        }
        try FileMover.move(url, to: target)
        return target
    }
}

/// Services that touch nothing outside the scratch folder: own settings folder, own pasteboard,
/// an opener that only records, a Trash of their own.
@MainActor
func testServices(_ scratch: Scratch, opened: OpenerLog = OpenerLog()) throws -> Services {
    let support = try scratch.folder("support")
    var services = Services.make(supportDirectory: support, trasher: FakeTrasher(folder: try scratch.folder("trash")))
    services.home = try scratch.folder("home")
    services.pasteboard = NSPasteboard(name: NSPasteboard.Name("finderchen-test-\(UUID().uuidString)"))
    services.opener = { opened.urls.append($0) }
    services.freeSpace = { _ in 4_321_000 }
    services.isNetwork = { _ in false }
    // The sidebar neither lists the real drives nor checks real favorites, and can never eject
    // anything: tests that look at those replace these.
    services.favorites.value = Favorites(folders: [])
    services.volumes = { [] }
    services.eject = { volume in throw EjectError(volumeName: volume.name, reason: .notEjectable) }
    return services
}

extension BrowserWindowController {
    /// Waits until the rows of `folder` are on screen.
    func waitForRows(of folder: URL, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil(file: file, line: line) {
            model.folder.isSamePlace(as: folder) && model.requestedFolder.isSamePlace(as: folder) && model.state == .loaded
        }
    }
}

extension NSMenu {
    /// Runs the action of an item at once. `performActionForItem(at:)` does nothing before NSApplication exists (a test run alone), which made results depend on the order of tests
    @MainActor
    func fire(at index: Int) {
        let item = items[index]
        guard let action = item.action else { return }
        NSApplication.shared.sendAction(action, to: item.target, from: item)
    }
}
