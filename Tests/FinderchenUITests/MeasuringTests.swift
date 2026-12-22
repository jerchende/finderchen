import AppKit
import FinderchenKit
import XCTest
@_spi(Measure) @testable import FinderchenUI

@MainActor
final class MeasuringTests: XCTestCase {
    /// macOS tells a window through events that it became visible. Without handling them the
    /// measuring tool takes its own window for covered and never measures.
    func testSettleHandlesWaitingEvents() throws {
        let app = NSApplication.shared
        let scratch = try Scratch()
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: try scratch.folder("files"))
        defer { browser.close() }
        let event = try XCTUnwrap(NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, subtype: 0, data1: 0, data2: 0))
        app.postEvent(event, atStart: false)

        browser.settle(0.1)

        XCTAssertNil(app.nextEvent(matching: .applicationDefined, until: nil, inMode: .default, dequeue: true))
    }

    /// "Rename until redrawn" renames a real file through the field and the center, and ends when the list shows the
    /// new name at the row of the old one. The window is never shown.
    func testRenameIsMeasuredFromReturnToTheNewNameInPlace() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("files")
        for index in 0..<30 { try scratch.file("files/Beispiel \(String(format: "%05d", index)).txt") }
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: folder)
        defer { browser.close() }
        XCTAssertNotNil(browser.open(folder))
        let old = try XCTUnwrap(browser.rowName(at: 12))
        let new = "Beispiel 00012 neu.txt"

        let forward = try XCTUnwrap(browser.rename(old, to: new))

        XCTAssertGreaterThan(forward, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(old).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(new).path))
        XCTAssertEqual(browser.rowName(at: 12), new, "in place")
        XCTAssertEqual(browser.rowCount, 30)
        XCTAssertNotNil(browser.rename(new, to: old))
        XCTAssertEqual(browser.rowName(at: 12), old)
    }

    func testRenameThatCannotHappenGivesNoNumber() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("files")
        for name in ["a.txt", "b.txt"] { try scratch.file("files/\(name)") }
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: folder)
        defer { browser.close() }
        XCTAssertNotNil(browser.open(folder))
        XCTAssertNil(browser.rename("missing.txt", to: "c.txt", timeout: 2))
        XCTAssertNil(browser.rename("a.txt", to: "b.txt", timeout: 2), "never over an existing file")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.txt").path))
    }

    // MARK: - Search, packing and unpacking (the window is never shown)

    private func searchBrowser(_ scratch: Scratch) throws -> (browser: MeasuredBrowser, folder: URL) {
        let folder = try scratch.folder("baum")
        for leaf in ["a/x", "a/y", "b/x", "b/y"] {
            for index in 0..<5 { try scratch.file("baum/\(leaf)/Beispiel \(index).txt") }
        }
        try scratch.file("baum/b/y/Ende.txt")
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: folder)
        XCTAssertNotNil(browser.open(folder))
        return (browser, folder)
    }

    func testSearchIsMeasuredFromTheTextToTheDrawnHits() throws {
        let scratch = try Scratch()
        let (browser, folder) = try searchBrowser(scratch)
        defer { browser.close() }

        let times = try XCTUnwrap(browser.search("Ende"))

        XCTAssertGreaterThanOrEqual(times.first, FolderModel.searchDelay * 1000, "the pause before the scan is in it")
        XCTAssertGreaterThanOrEqual(times.finished, times.first)
        XCTAssertEqual(browser.hitCount, 1)
        XCTAssertEqual(browser.rowName(at: 0), "Ende.txt")
        XCTAssertFalse(browser.isSearchRunning)

        XCTAssertTrue(browser.endSearch())
        XCTAssertEqual(browser.hitCount, 0)
        XCTAssertEqual(browser.rowCount, 2, "the folder is shown again")
        XCTAssertEqual(browser.rowName(at: 0), "a")
        _ = folder
    }

    func testSearchWithoutAHitGivesNoNumber() throws {
        let scratch = try Scratch()
        let (browser, _) = try searchBrowser(scratch)
        defer { browser.close() }

        XCTAssertNil(browser.search("gibt es nicht"))
        XCTAssertNil(browser.beginSearch("gibt es auch nicht"))
        XCTAssertTrue(browser.endSearch())
    }

    /// Holds the read of the folder "a" until released: a scan that is running, with its first hit shown.
    private final class Gate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var armed = false
        func arm() { lock.lock(); armed = true; lock.unlock() }
        func release() { lock.lock(); armed = false; lock.unlock(); semaphore.signal() }
        func read(_ url: URL) throws -> [FileItem] {
            lock.lock()
            let hold = armed && url.lastPathComponent == "a"
            lock.unlock()
            if hold { semaphore.wait() }
            return try DirectoryReader.read(url)
        }
    }

    func testAKeyInTheSearchFieldIsTimedWhileTheScanRunsAndNarrowsTheSearch() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("baum")
        try scratch.file("baum/Beispiel 0.txt")
        try scratch.file("baum/a/Beispiel 3.txt")
        let gate = Gate()
        let browser = MeasuredBrowser(
            supportDirectory: try scratch.folder("support"), folder: folder, folderReader: { try gate.read($0) })
        defer { browser.close() }
        XCTAssertNotNil(browser.open(folder))
        gate.arm()
        defer { gate.release() }

        XCTAssertNotNil(browser.beginSearch("Beispiel"))
        XCTAssertTrue(browser.isSearchRunning, "the scan holds in folder a: the key comes during a search")
        XCTAssertEqual(browser.hitCount, 1)
        let time = browser.typeInSearch(" 3")

        XCTAssertGreaterThan(time, 0)
        XCTAssertEqual(browser.searchText, "Beispiel 3", "the key reached the search")
        gate.release()
        XCTAssertTrue(browser.waitForHits(of: "Beispiel 3", count: 1), "the narrowed search shows its hit")
        XCTAssertEqual(browser.rowName(at: 0), "Beispiel 3.txt")
        XCTAssertTrue(browser.endSearch())
    }

    /// A thread that works shows in the number; the idle loop does not. Both hold on a loaded machine: the thread
    /// works until it has used a certain time of its own, however long that takes, and work of this process that still
    /// ends is waited for.
    func testIdleCPUIsTheTimeOfThisProcessWhileNothingHappens() throws {
        let scratch = try Scratch()
        let (browser, _) = try searchBrowser(scratch)
        defer { browser.close() }
        XCTAssertNotNil(browser.search("Beispiel"))
        var isQuiet = false
        waitUntil {
            if !isQuiet, let quiet = browser.idleCPU(seconds: 0.2) { isQuiet = quiet >= 0 && quiet < 0.1 }
            return isQuiet
        }

        let work = 0.2
        var hasWorked = false
        // Runs within the measured time, which does not end before it returns.
        DispatchQueue.main.async {
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                while Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) < work * 1e9 {}
                done.signal()
            }
            done.wait()
            hasWorked = true
        }
        let busy = try XCTUnwrap(browser.idleCPU(seconds: 0.2))

        XCTAssertTrue(hasWorked)
        // Not all of it: the last moment of a thread may be counted a little later.
        XCTAssertGreaterThan(busy, work * 0.8, "a busy thread is in the time")
        XCTAssertTrue(browser.endSearch())
    }

    /// The rows "Packen" and "Entpacken" use the center's jobs: the archive and the result lie beside the folder, in
    /// the temporary folder of the test.
    func testPackAndUnpackUseTheRealJobs() throws {
        let scratch = try Scratch()
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: try scratch.folder("ort"))
        defer { browser.close() }
        for index in 0..<5 { try scratch.file("ort/Quelle/Ordner \(index % 2)/Datei \(index).txt") }
        let source = scratch.url.appendingPathComponent("ort/Quelle", isDirectory: true)

        let packed = try XCTUnwrap(browser.pack(source))
        let unpacked = try XCTUnwrap(browser.unpack(packed.archive))

        XCTAssertEqual(packed.archive.lastPathComponent, "Quelle.zip")
        XCTAssertGreaterThan(packed.milliseconds, 0)
        XCTAssertGreaterThan(unpacked.milliseconds, 0)
        XCTAssertEqual(unpacked.result.lastPathComponent, "Quelle 2")
        let names = try FileManager.default.subpathsOfDirectory(atPath: unpacked.result.path).filter { $0.hasSuffix(".txt") }
        XCTAssertEqual(names.count, 5)
        XCTAssertNil(browser.unpack(source, timeout: 5), "a folder is no archive")
    }

    /// A packing that runs out of time is cancelled and its end is awaited: no job is left to run beside the next row,
    /// and no partial file is left in the folder.
    func testAPackThatRunsOutOfTimeIsCancelledAndEnded() throws {
        let scratch = try Scratch()
        let browser = MeasuredBrowser(supportDirectory: try scratch.folder("support"), folder: try scratch.folder("ort"))
        defer { browser.close() }
        for index in 0..<20 { try scratch.file("ort/Quelle/Datei \(index).txt", size: 100_000) }
        let source = scratch.url.appendingPathComponent("ort/Quelle", isDirectory: true)
        let folder = scratch.url.appendingPathComponent("ort", isDirectory: true)

        XCTAssertNil(browser.pack(source, timeout: 0))

        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertFalse(left.contains { $0.hasPrefix(".finderchen-") }, "no partial file: \(left)")
        XCTAssertNotNil(browser.pack(source), "the queue is free for the next job")
    }
}
