import Darwin
import XCTest

@testable import FinderchenKit

/// A value shared between the test and the copier's thread.
private final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func change(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&stored)
    }
}

final class TreeCopierTests: XCTestCase {
    private let immutable = UInt32(UF_IMMUTABLE)

    // MARK: - Helpers

    private func info(_ url: URL) -> stat? {
        var result = stat()
        return lstat(url.path, &result) == 0 ? result : nil
    }

    private func exists(_ url: URL) -> Bool { info(url) != nil }

    private func mode(_ url: URL) -> mode_t { (info(url)?.st_mode ?? 0) & 0o7777 }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func setTimes(_ url: URL, seconds: Int, nanoseconds: Int) {
        var times = [timespec(tv_sec: seconds, tv_nsec: nanoseconds), timespec(tv_sec: seconds, tv_nsec: nanoseconds)]
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW), 0)
    }

    private func attribute(_ name: String, of url: URL) -> Data? {
        let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        return read == size ? data : nil
    }

    private func setAttribute(_ name: String, _ value: Data, on url: URL) {
        let result = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
        XCTAssertEqual(result, 0)
    }

    /// Takes away locks, access control entries and read-only modes so the temporary folder can delete itself.
    private func unlock(_ url: URL) {
        var pending = [url]
        while let next = pending.popLast() {
            guard let item = info(next) else { continue }
            lchflags(next.path, 0)
            if let empty = acl_init(0) {
                acl_set_link_np(next.path, ACL_TYPE_EXTENDED, empty)
                acl_free(UnsafeMutableRawPointer(empty))
            }
            guard item.st_mode & S_IFMT == S_IFDIR else { continue }
            chmod(next.path, 0o700)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: next.path)) ?? []
            pending += names.map { next.appendingPathComponent($0) }
        }
    }

    /// Adds an access control entry with `chmod +a`, for example "everyone deny delete".
    private func addACL(_ entry: String, to url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", entry, url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func hasACL(_ url: URL) -> Bool {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return false }
        acl_free(UnsafeMutableRawPointer(acl))
        return true
    }

    private func skipWhenRoot() throws {
        if getuid() == 0 { throw XCTSkip("rights are not enforced for root") }
    }

    private func copier(
        _ control: OperationControl = OperationControl(), bytes: Shared<Int64> = Shared(0),
        onBytes: @escaping (Int64) -> Void = { _ in },
        onFailure: @escaping (FileFailure) -> FailureChoice = { _ in .cancel }
    ) -> TreeCopier {
        TreeCopier(control: control, onBytes: { amount in
            bytes.change { $0 += amount }
            onBytes(amount)
        }, onFailure: onFailure)
    }

    /// Runs the copy on another thread so that a hang fails the test instead of stopping the run.
    private func copyAway(
        _ copier: TreeCopier, _ source: URL, to target: URL
    ) -> (XCTestExpectation, Shared<Result<CopyResult, Error>?>) {
        let done = expectation(description: "copy finished")
        let outcome = Shared<Result<CopyResult, Error>?>(nil)
        DispatchQueue.global().async {
            let result = Result { try copier.copy(source, to: target) }
            outcome.change { $0 = result }
            done.fulfill()
        }
        return (done, outcome)
    }

    private func waitUntil(
        _ what: String, timeout: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for \(what)", file: file, line: line)
                return
            }
            usleep(2_000)
        }
    }

    private func freeSpace(_ url: URL) -> Int64 {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return 0 }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    private func bigFile(_ url: URL, megabytes: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not zeros, so that no file system can store it as a hole.
        try Data(repeating: 0x5A, count: megabytes << 20).write(to: url)
    }

    // MARK: - Metadata

    func testKeepsDatesRightsAndAttributes() throws {
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let source = temp.url.appendingPathComponent("source")
        let file = source.appendingPathComponent("a.txt")
        let inner = source.appendingPathComponent("inner")
        try write("hello", to: file)
        try write("x", to: inner.appendingPathComponent("b.txt"))
        setAttribute("net.example.note", Data("note".utf8), on: file)
        setAttribute(XATTR_RESOURCEFORK_NAME, Data(repeating: 7, count: 3000), on: file)
        setAttribute("net.example.note", Data("folder".utf8), on: inner)
        chmod(file.path, 0o640)
        chmod(inner.path, 0o750)
        setTimes(file, seconds: 1_000_000_000, nanoseconds: 123_456_789)
        XCTAssertEqual(chflags(file.path, immutable), 0)
        try addACL("everyone deny delete", to: inner)
        setTimes(inner, seconds: 1_100_000_000, nanoseconds: 5)
        setTimes(source, seconds: 1_200_000_000, nanoseconds: 987_654_321)

        let target = temp.url.appendingPathComponent("target")
        let result = try copier().copy(source, to: target)

        let copiedFile = target.appendingPathComponent("a.txt")
        let copiedInner = target.appendingPathComponent("inner")
        XCTAssertEqual(try text(copiedFile), "hello")
        XCTAssertEqual(mode(copiedFile), 0o640)
        XCTAssertEqual(info(copiedFile)?.st_mtimespec.tv_sec, 1_000_000_000)
        XCTAssertEqual(info(copiedFile)?.st_mtimespec.tv_nsec, 123_456_789)
        XCTAssertEqual(attribute("net.example.note", of: copiedFile), Data("note".utf8))
        XCTAssertEqual(attribute(XATTR_RESOURCEFORK_NAME, of: copiedFile), Data(repeating: 7, count: 3000))
        XCTAssertEqual((info(copiedFile)?.st_flags ?? 0) & immutable, immutable)
        XCTAssertEqual(mode(copiedInner), 0o750)
        XCTAssertEqual(attribute("net.example.note", of: copiedInner), Data("folder".utf8))
        XCTAssertTrue(hasACL(copiedInner))
        XCTAssertEqual(info(copiedInner)?.st_mtimespec.tv_sec, 1_100_000_000)
        XCTAssertEqual(info(copiedInner)?.st_mtimespec.tv_nsec, 5)
        XCTAssertEqual(info(target)?.st_mtimespec.tv_sec, 1_200_000_000)
        XCTAssertEqual(info(target)?.st_mtimespec.tv_nsec, 987_654_321)
        XCTAssertEqual(result.rootFlags, 0)
        XCTAssertEqual(result.skipped, [])
    }

    func testLockedRootIsLeftToTheCaller() throws {
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let file = temp.url.appendingPathComponent("locked.txt")
        let folder = temp.url.appendingPathComponent("locked folder")
        try write("x", to: file)
        try write("y", to: folder.appendingPathComponent("inside.txt"))
        XCTAssertEqual(chflags(file.path, immutable), 0)
        XCTAssertEqual(chflags(folder.path, immutable), 0)

        for source in [file, folder] {
            let target = temp.url.appendingPathComponent("copy of " + source.lastPathComponent)
            let result = try copier().copy(source, to: target)
            XCTAssertEqual(result.rootFlags, immutable)
            XCTAssertEqual((info(target)?.st_flags ?? 0) & immutable, 0)
            // The copy can still get its final name.
            let final = temp.url.appendingPathComponent("final " + source.lastPathComponent)
            try FileMover.move(target, to: final)
            XCTAssertTrue(exists(final))
        }
    }

    func testReadOnlyFolderIsCopiedWithItsFiles() throws {
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let source = temp.url.appendingPathComponent("source")
        let folder = source.appendingPathComponent("read only")
        try write("inside", to: folder.appendingPathComponent("a.txt"))
        chmod(folder.path, 0o555)

        let target = temp.url.appendingPathComponent("target")
        _ = try copier().copy(source, to: target)

        let copied = target.appendingPathComponent("read only")
        XCTAssertEqual(mode(copied), 0o555)
        XCTAssertEqual(try text(copied.appendingPathComponent("a.txt")), "inside")
    }

    func testSymlinksStayLinks() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source")
        try write("x", to: source.appendingPathComponent("folder/a.txt"))
        let links = ["to file": "folder/a.txt", "to folder": "folder", "dangling": "nowhere/at all"]
        for (name, destination) in links {
            let link = source.appendingPathComponent(name)
            XCTAssertEqual(symlink(destination, link.path), 0)
            setTimes(link, seconds: 1_300_000_000, nanoseconds: 42)
        }

        let target = temp.url.appendingPathComponent("target")
        _ = try copier().copy(source, to: target)

        for (name, destination) in links {
            let link = target.appendingPathComponent(name)
            XCTAssertEqual((info(link)?.st_mode ?? 0) & S_IFMT, S_IFLNK, name)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), destination)
            XCTAssertEqual(info(link)?.st_mtimespec.tv_sec, 1_300_000_000, name)
            XCTAssertEqual(info(link)?.st_mtimespec.tv_nsec, 42, name)
        }

        // A link as the root stays a link too.
        let rootLink = temp.url.appendingPathComponent("root link")
        _ = try copier().copy(source.appendingPathComponent("to folder"), to: rootLink)
        XCTAssertEqual((info(rootLink)?.st_mode ?? 0) & S_IFMT, S_IFLNK)
    }

    /// Names as stored; `FileManager` and `URL` may change their Unicode form.
    private func storedNames(_ folder: String) -> [[Unicode.Scalar]] {
        guard let directory = opendir(folder) else { return [] }
        defer { closedir(directory) }
        var names: [[Unicode.Scalar]] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            names.append(Array(name.unicodeScalars))
        }
        return names
    }

    func testNamesKeepTheirUnicodeForm() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        // Created by path: a URL would turn the composed name into the decomposed form.
        let names = ["e\u{301}.txt", "\u{FC}.txt", "\u{FC}-folder"]
        for name in names.dropLast() { XCTAssertEqual(close(open(source.path + "/" + name, O_CREAT | O_WRONLY, 0o644)), 0) }
        XCTAssertEqual(mkdir(source.path + "/" + names[2], 0o755), 0)
        XCTAssertEqual(close(open(source.path + "/" + names[2] + "/\u{E9}", O_CREAT | O_WRONLY, 0o644)), 0)
        XCTAssertEqual(Set(storedNames(source.path)), Set([".", ".."].map { Array($0.unicodeScalars) } + names.map { Array($0.unicodeScalars) }))

        let target = temp.url.appendingPathComponent("target")
        _ = try copier().copy(source, to: target)

        XCTAssertEqual(Set(storedNames(target.path)), Set(storedNames(source.path)))
        XCTAssertTrue(storedNames(target.path + "/" + names[2]).contains(Array("\u{E9}".unicodeScalars)))
    }

    // MARK: - Result

    func testEntriesBytesAndOrder() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source")
        try write(String(repeating: "a", count: 10), to: source.appendingPathComponent("a.txt"))
        try write(String(repeating: "b", count: 20), to: source.appendingPathComponent("sub/b.txt"))
        try FileManager.default.createDirectory(at: source.appendingPathComponent("sub/empty"), withIntermediateDirectories: true)
        XCTAssertEqual(symlink("a.txt", source.appendingPathComponent("link").path), 0)
        let stamps = try [source, source.appendingPathComponent("sub/b.txt")].map(FileStamp.read)

        let bytes = Shared<Int64>(0)
        let target = temp.url.appendingPathComponent("target")
        let result = try copier(bytes: bytes).copy(source, to: target)

        XCTAssertEqual(bytes.value, 30)
        XCTAssertEqual(result.skipped, [])
        let paths = result.entries.map { $0.source.standardizedFileURL.path }
        XCTAssertEqual(Set(paths), Set(["", "/a.txt", "/sub", "/sub/b.txt", "/sub/empty", "/link"].map { source.path + $0 }))
        for (index, entry) in result.entries.enumerated() where entry.source != source {
            let parent = entry.source.deletingLastPathComponent().standardizedFileURL.path
            let parentIndex = paths.firstIndex(of: parent)
            XCTAssertNotNil(parentIndex, entry.source.path)
            XCTAssertLessThan(parentIndex ?? .max, index, "parent before child")
        }
        let folders = result.entries.filter(\.isFolder).map { $0.source.lastPathComponent }
        XCTAssertEqual(Set(folders), ["source", "sub", "empty"])
        XCTAssertEqual(result.entries.first { $0.source == source }?.stamp, stamps[0])
        XCTAssertEqual(result.entries.first { $0.source.lastPathComponent == "b.txt" }?.stamp, stamps[1])
    }

    func testExistingTargetIsTakenAndUntouched() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source.txt")
        let target = temp.url.appendingPathComponent("target.txt")
        try write("new", to: source)
        try write("old", to: target)
        var asked = false
        XCTAssertThrowsError(try copier(onFailure: { _ in asked = true; return .skip }).copy(source, to: target)) {
            XCTAssertEqual($0 as? FileFailure, FileFailure(url: target, reason: .taken))
        }
        XCTAssertFalse(asked)
        XCTAssertEqual(try text(target), "old")
    }

    func testDeepTree() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source")
        var deepest = source
        for _ in 0..<300 { deepest.appendPathComponent("d") }
        try write("bottom", to: deepest.appendingPathComponent("a.txt"))

        let target = temp.url.appendingPathComponent("target")
        let result = try copier().copy(source, to: target)

        var copied = target
        for _ in 0..<300 { copied.appendPathComponent("d") }
        XCTAssertEqual(try text(copied.appendingPathComponent("a.txt")), "bottom")
        XCTAssertEqual(result.entries.count, 302)
    }

    // MARK: - Cancel and pause

    func testCancelRemovesTarget() throws {
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let source = temp.url.appendingPathComponent("source")
        for name in ["a", "b", "c", "d"] { try write(name, to: source.appendingPathComponent("sub/\(name).txt")) }
        try write("locked", to: source.appendingPathComponent("0 locked.txt"))
        XCTAssertEqual(chflags(source.appendingPathComponent("0 locked.txt").path, immutable), 0)
        let before = try TreeStamp.read(source)

        let control = OperationControl()
        let target = temp.url.appendingPathComponent("target")
        let copier = copier(control, onBytes: { _ in control.cancel() })
        XCTAssertThrowsError(try copier.copy(source, to: target)) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertFalse(exists(target))
        XCTAssertEqual(try TreeStamp.read(source), before)
    }

    func testCancelAnswerRemovesLockedAndReadOnlyItems() throws {
        try skipWhenRoot()
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let source = temp.url.appendingPathComponent("source")
        try write("a", to: source.appendingPathComponent("a locked.txt"))
        try write("b", to: source.appendingPathComponent("b read only/inside.txt"))
        try write("c", to: source.appendingPathComponent("c locked folder/inside.txt"))
        XCTAssertEqual(chflags(source.appendingPathComponent("a locked.txt").path, immutable), 0)
        chmod(source.appendingPathComponent("b read only").path, 0o555)
        XCTAssertEqual(chflags(source.appendingPathComponent("c locked folder").path, immutable), 0)
        try write("d", to: source.appendingPathComponent("d no delete/inside.txt"))
        try addACL("everyone deny delete,delete_child", to: source.appendingPathComponent("d no delete"))
        try addACL("everyone deny delete", to: source.appendingPathComponent("d no delete/inside.txt"))
        XCTAssertEqual(mkfifo(source.appendingPathComponent("z pipe").path, 0o644), 0)

        var failures: [FileFailure] = []
        let target = temp.url.appendingPathComponent("target")
        let copier = copier(onFailure: { failures.append($0); return .cancel })
        XCTAssertThrowsError(try copier.copy(source, to: target)) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertEqual(failures.map(\.reason), [.unsupportedKind])
        XCTAssertFalse(exists(target))
    }

    func testPauseStopsProgress() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("big")
        try bigFile(source, megabytes: 32)
        try assertPauseStopsProgress(source, to: temp.url.appendingPathComponent("copy"))
    }

    /// Pauses at the first progress, which is in the middle of the file.
    private func pausingCopier(_ control: OperationControl, bytes: Shared<Int64>) -> TreeCopier {
        let armed = Shared(true)
        var copier = copier(control, bytes: bytes, onBytes: { _ in
            var first = false
            armed.change { first = $0; $0 = false }
            if first { control.pause() }
        })
        copier.allowsCloning = false  // a clone has no progress to pause in
        return copier
    }

    private func assertPauseStopsProgress(_ source: URL, to target: URL) throws {
        let control = OperationControl()
        let bytes = Shared<Int64>(0)
        let (done, outcome) = copyAway(pausingCopier(control, bytes: bytes), source, to: target)
        waitUntil("pause") { control.isPaused && bytes.value > 0 }
        let paused = bytes.value
        // The span of time is what is tested (no bytes arrive while paused), not a wait for something. A slow
        // machine makes the copier slower too, so a wrong byte after the pause is still a byte too many.
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(bytes.value, paused, "no bytes while paused")
        let size = Int64(info(source)?.st_size ?? 0)
        XCTAssertLessThan(paused, size, "paused in the middle of the file")

        control.resume()
        wait(for: [done], timeout: 60)
        XCTAssertNoThrow(try outcome.value?.get())
        XCTAssertEqual(bytes.value, size)
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: source))
    }

    func testCancelDuringPauseEndsPromptly() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("big")
        try bigFile(source, megabytes: 32)
        try assertCancelInTheMiddleOfAFile(source, to: temp.url.appendingPathComponent("copy"))
    }

    private func assertCancelInTheMiddleOfAFile(_ source: URL, to target: URL) throws {
        let control = OperationControl()
        let bytes = Shared<Int64>(0)
        let (done, outcome) = copyAway(pausingCopier(control, bytes: bytes), source, to: target)
        waitUntil("pause") { control.isPaused && bytes.value > 0 }
        control.cancel()
        // Not a measure of speed: the cancelled copy must end at all. Normally milliseconds; room for a machine many
        // times slower than ours.
        wait(for: [done], timeout: 30)
        XCTAssertThrowsError(try outcome.value?.get()) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertFalse(exists(target))
    }

    // MARK: - Failures

    func testUnreadableFileAsks() throws {
        try skipWhenRoot()
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let source = temp.url.appendingPathComponent("source")
        let secret = source.appendingPathComponent("secret.txt")
        try write("secret", to: secret)
        try write("open", to: source.appendingPathComponent("open.txt"))
        chmod(secret.path, 0)

        var failures: [FileFailure] = []
        let skipping = temp.url.appendingPathComponent("skipping")
        let result = try copier(onFailure: { failures.append($0); return .skip }).copy(source, to: skipping)
        XCTAssertEqual(failures, [FileFailure(url: secret, reason: .noPermission)])
        XCTAssertEqual(result.skipped, [secret])
        XCTAssertFalse(result.entries.contains { $0.source == secret })
        XCTAssertFalse(exists(skipping.appendingPathComponent("secret.txt")))
        XCTAssertEqual(try text(skipping.appendingPathComponent("open.txt")), "open")

        failures = []
        let retrying = temp.url.appendingPathComponent("retrying")
        let retried = try copier(onFailure: { failure in
            failures.append(failure)
            chmod(secret.path, 0o644)
            return .retry
        }).copy(source, to: retrying)
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(retried.skipped, [])
        XCTAssertEqual(try text(retrying.appendingPathComponent("secret.txt")), "secret")
    }

    func testRetryManyTimesThenSkip() throws {
        try skipWhenRoot()
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let secret = temp.url.appendingPathComponent("secret.txt")
        try write("secret", to: secret)
        chmod(secret.path, 0)

        var asked = 0
        let target = temp.url.appendingPathComponent("copy.txt")
        let result = try copier(onFailure: { _ in
            asked += 1
            return asked < 2000 ? .retry : .skip
        }).copy(secret, to: target)
        XCTAssertEqual(asked, 2000)
        XCTAssertEqual(result.skipped, [secret])
        XCTAssertEqual(result.entries, [])
        XCTAssertFalse(exists(target))
    }

    func testSkippedRootLeavesNothing() throws {
        try skipWhenRoot()
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let folder = temp.url.appendingPathComponent("closed")
        try write("x", to: folder.appendingPathComponent("inside.txt"))
        chmod(folder.path, 0)

        var failures: [FileFailure] = []
        let target = temp.url.appendingPathComponent("target")
        let result = try copier(onFailure: { failures.append($0); return .skip }).copy(folder, to: target)
        XCTAssertEqual(failures, [FileFailure(url: folder, reason: .noPermission)])
        XCTAssertEqual(result.skipped, [folder])
        XCTAssertEqual(result.entries, [])
        XCTAssertFalse(exists(target))
    }

    func testUnlistableFolderAsks() throws {
        try skipWhenRoot()
        let temp = try TempFolder()
        defer { unlock(temp.url) }
        let source = temp.url.appendingPathComponent("source")
        let closed = source.appendingPathComponent("closed")
        try write("x", to: closed.appendingPathComponent("inside.txt"))
        try write("y", to: source.appendingPathComponent("open.txt"))
        chmod(closed.path, 0)

        var failures: [FileFailure] = []
        let target = temp.url.appendingPathComponent("target")
        let result = try copier(onFailure: { failures.append($0); return .skip }).copy(source, to: target)
        XCTAssertEqual(failures, [FileFailure(url: closed, reason: .noPermission)])
        XCTAssertEqual(result.skipped, [closed])
        XCTAssertFalse(exists(target.appendingPathComponent("closed")))
        XCTAssertEqual(try text(target.appendingPathComponent("open.txt")), "y")
    }

    func testSpecialFilesAreReported() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source")
        let pipe = source.appendingPathComponent("pipe")
        try write("a", to: source.appendingPathComponent("a.txt"))
        XCTAssertEqual(mkfifo(pipe.path, 0o644), 0)

        let failures = Shared<[FileFailure]>([])
        let target = temp.url.appendingPathComponent("target")
        let skipping = copier(onFailure: { failure in failures.change { $0.append(failure) }; return .skip })
        let (done, outcome) = copyAway(skipping, source, to: target)
        wait(for: [done], timeout: 10)
        let result = try XCTUnwrap(outcome.value).get()
        XCTAssertEqual(failures.value, [FileFailure(url: pipe, reason: .unsupportedKind)])
        XCTAssertEqual(result.skipped, [pipe])
        XCTAssertFalse(exists(target.appendingPathComponent("pipe")))
        XCTAssertEqual(try text(target.appendingPathComponent("a.txt")), "a")

        let (rootDone, rootOutcome) = copyAway(skipping, pipe, to: temp.url.appendingPathComponent("pipe copy"))
        wait(for: [rootDone], timeout: 10)
        XCTAssertEqual(try XCTUnwrap(rootOutcome.value).get().skipped, [pipe])
        XCTAssertFalse(exists(temp.url.appendingPathComponent("pipe copy")))
    }

    func testChangedWhileCopying() throws {
        for answer in [FailureChoice.retry, .skip] {
            let temp = try TempFolder()
            let source = temp.url.appendingPathComponent("source")
            let file = source.appendingPathComponent("a.txt")
            try write("one", to: file)

            var changed = false
            var failures: [FileFailure] = []
            let bytes = Shared<Int64>(0)
            let copier = copier(bytes: bytes, onBytes: { _ in
                guard !changed else { return }
                changed = true
                let handle = try? FileHandle(forWritingTo: file)
                _ = try? handle?.seekToEnd()
                try? handle?.write(contentsOf: Data(" more".utf8))
                try? handle?.close()
            }, onFailure: { failures.append($0); return answer })
            let target = temp.url.appendingPathComponent("target")
            let result = try copier.copy(source, to: target)

            XCTAssertEqual(failures, [FileFailure(url: file, reason: .changed)])
            if answer == .retry {
                XCTAssertEqual(try text(target.appendingPathComponent("a.txt")), "one more")
                XCTAssertEqual(bytes.value, 8, "a retried file counts once")
                XCTAssertEqual(result.entries.first { $0.source == file }?.stamp, try FileStamp.read(file))
            } else {
                XCTAssertFalse(exists(target.appendingPathComponent("a.txt")))
                XCTAssertEqual(bytes.value, 0)
                XCTAssertEqual(result.skipped, [file])
            }
        }
    }

    func testSourceDisappearingWhileCopying() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source")
        let second = source.appendingPathComponent("b.txt")
        try write("a", to: source.appendingPathComponent("a.txt"))
        try write("b", to: second)

        var failures: [FileFailure] = []
        let copier = copier(onBytes: { _ in try? FileManager.default.removeItem(at: second) },
                            onFailure: { failures.append($0); return .skip })
        let target = temp.url.appendingPathComponent("target")
        let result = try copier.copy(source, to: target)
        XCTAssertEqual(failures, [FileFailure(url: second, reason: .gone)])
        XCTAssertEqual(result.skipped, [second])
        XCTAssertEqual(try text(target.appendingPathComponent("a.txt")), "a")
    }

    func testForeignItemUnderTheNameIsNeverRemoved() throws {
        try skipWhenRoot()
        for inner in [false, true] {
            let temp = try TempFolder()
            defer { unlock(temp.url) }
            let folder = temp.url.appendingPathComponent("source")
            let file = folder.appendingPathComponent("a.txt")
            try write("mine", to: file)
            let source = inner ? folder : file
            let target = temp.url.appendingPathComponent("target")
            let foreign = inner ? target.appendingPathComponent("a.txt") : target

            var failures: [FileFailure] = []
            var copier = copier(onFailure: { failures.append($0); return .skip })
            // Another program takes the name after the check, and copyfile then fails for another reason.
            copier.beforeCopyfile = { url in
                guard url.lastPathComponent == foreign.lastPathComponent, !self.exists(foreign) else { return }
                try? self.write("foreign", to: foreign)
                chmod(file.path, 0)
            }
            let result = try copier.copy(source, to: target)

            XCTAssertEqual(failures, [FileFailure(url: file, reason: .noPermission)], "inner: \(inner)")
            XCTAssertEqual(result.skipped, [file])
            XCTAssertEqual(try text(foreign), "foreign", "inner: \(inner)")
        }
    }

    func testNamesMeetingInsideTheNewTreeAreTaken() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source")
        for name in ["a.txt", "b.txt", "c.txt"] { try write(name, to: source.appendingPathComponent(name)) }
        let target = temp.url.appendingPathComponent("target")

        var failures: [FileFailure] = []
        var copier = copier(onFailure: { failures.append($0); return .skip })
        copier.beforeCopyfile = { url in
            switch url.lastPathComponent {
            case "a.txt": try? self.write("foreign b", to: target.appendingPathComponent("b.txt"))  // seen before copyfile
            case "c.txt": try? self.write("foreign c", to: url)  // only copyfile sees it
            default: break
            }
        }
        let result = try copier.copy(source, to: target)

        XCTAssertEqual(failures, ["b.txt", "c.txt"].map { FileFailure(url: target.appendingPathComponent($0), reason: .taken) })
        XCTAssertEqual(result.skipped, ["b.txt", "c.txt"].map { source.appendingPathComponent($0) })
        XCTAssertEqual(try text(target.appendingPathComponent("a.txt")), "a.txt")
        XCTAssertEqual(try text(target.appendingPathComponent("b.txt")), "foreign b")
        XCTAssertEqual(try text(target.appendingPathComponent("c.txt")), "foreign c")
    }

    func testFolderReplacedByALinkIsChanged() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("source")
        let sub = source.appendingPathComponent("sub")
        let outside = temp.url.appendingPathComponent("outside")
        try write("aaa", to: sub.appendingPathComponent("a.txt"))
        try write("bbb", to: sub.appendingPathComponent("b.txt"))
        try write("zzzzz", to: source.appendingPathComponent("z.txt"))
        try write("outside b", to: outside.appendingPathComponent("b.txt"))

        var swapped = false
        var failures: [FileFailure] = []
        let bytes = Shared<Int64>(0)
        let copier = copier(bytes: bytes, onBytes: { _ in
            guard !swapped else { return }
            swapped = true
            try? FileManager.default.moveItem(at: sub, to: temp.url.appendingPathComponent("sub before"))
            XCTAssertEqual(symlink(outside.path, sub.path), 0)
        }, onFailure: { failures.append($0); return .skip })
        let target = temp.url.appendingPathComponent("target")
        let result = try copier.copy(source, to: target)

        // Its children may fail on their own first; the folder itself must count as changed.
        XCTAssertEqual(failures.last, FileFailure(url: sub, reason: .changed))
        XCTAssertEqual(result.skipped, [sub], "the folder covers its children")
        XCTAssertFalse(result.entries.contains { $0.source.path.hasPrefix(sub.path) })
        XCTAssertFalse(exists(target.appendingPathComponent("sub")))
        XCTAssertEqual(bytes.value, 5, "the skipped folder's bytes are taken back")
        XCTAssertEqual(try text(outside.appendingPathComponent("b.txt")), "outside b")
    }

    private let attributeNames = ["net.example.first", "net.example.second", XATTR_RESOURCEFORK_NAME]

    /// An empty file whose only content is in attributes, the resource fork among them.
    private func attributeOnlyFile(_ url: URL) throws {
        try write("", to: url)
        for (index, name) in attributeNames.enumerated() {
            setAttribute(name, Data(repeating: UInt8(index + 1), count: 3000), on: url)
        }
    }

    /// Cancels right before copyfile, so its first callback, the one for the first attribute, sees it.
    /// copyfile answers a quit there by skipping the attribute and carrying on.
    private func assertCancelAtTheFirstAttribute(in folder: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("fork only")
        try attributeOnlyFile(source)

        let finished = folder.appendingPathComponent("finished")
        var plain = copier()
        plain.allowsCloning = false
        _ = try plain.copy(source, to: finished)
        for name in attributeNames {
            XCTAssertEqual(attribute(name, of: finished), attribute(name, of: source), name, file: file, line: line)
        }

        let control = OperationControl()
        var cancelling = copier(control)
        cancelling.allowsCloning = false  // a clone has no callbacks
        cancelling.beforeCopyfile = { _ in control.cancel() }
        let target = folder.appendingPathComponent("cancelled")
        XCTAssertThrowsError(try cancelling.copy(source, to: target), file: file, line: line) {
            XCTAssertTrue($0 is Cancelled, "\($0)", file: file, line: line)
        }
        XCTAssertFalse(exists(target), file: file, line: line)
        for (index, name) in attributeNames.enumerated() {
            XCTAssertEqual(attribute(name, of: source), Data(repeating: UInt8(index + 1), count: 3000), file: file, line: line)
        }
    }

    func testCancelAtTheFirstAttributeIsNotDone() throws {
        let temp = try TempFolder()
        try assertCancelAtTheFirstAttribute(in: temp.url)
    }

    // MARK: - Clones

    func testClonesOnSameVolume() throws {
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("big")
        try bigFile(source, megabytes: 200)
        let bytes = Shared<Int64>(0)
        let free = freeSpace(temp.url)

        _ = try copier(bytes: bytes).copy(source, to: temp.url.appendingPathComponent("clone"))

        XCTAssertLessThan(free - freeSpace(temp.url), 20 << 20)
        XCTAssertEqual(bytes.value, 200 << 20, "a clone reports its size when done")
    }

    // MARK: - Other file systems (FINDERCHEN_DISK_TESTS=1)

    func testCopiesToOtherFileSystemsWithProgress() throws {
        try requireDiskTests()
        let temp = try TempFolder()
        let source = temp.url.appendingPathComponent("big")
        try bigFile(source, megabytes: 32)
        let tree = temp.url.appendingPathComponent("tree")
        try write("note", to: tree.appendingPathComponent("a.txt"))
        setAttribute("net.example.note", Data("kept".utf8), on: tree.appendingPathComponent("a.txt"))
        setTimes(tree.appendingPathComponent("a.txt"), seconds: 1_000_000_000, nanoseconds: 0)
        let doomed = temp.url.appendingPathComponent("doomed")
        try write("inner", to: doomed.appendingPathComponent("a folder/b.txt"))
        setAttribute("net.example.note", Data("folder".utf8), on: doomed.appendingPathComponent("a folder"))
        setAttribute("net.example.note", Data("file".utf8), on: doomed.appendingPathComponent("a folder/b.txt"))
        setAttribute("net.example.note", Data("root".utf8), on: doomed)
        XCTAssertEqual(mkfifo(doomed.appendingPathComponent("z pipe").path, 0o644), 0)

        for fileSystem in ["ExFAT", "HFS+"] {
            try OwnImage.with(size: "100m", fileSystem: fileSystem) { image in
                try assertPauseStopsProgress(source, to: image.mountPoint.appendingPathComponent("paused"))
                try assertCancelInTheMiddleOfAFile(source, to: image.mountPoint.appendingPathComponent("cancelled"))

                let bytes = Shared<Int64>(0)
                let copiedTree = image.mountPoint.appendingPathComponent("tree")
                _ = try copier(bytes: bytes).copy(tree, to: copiedTree)
                let copied = copiedTree.appendingPathComponent("a.txt")
                XCTAssertEqual(bytes.value, 4, fileSystem)
                XCTAssertEqual(attribute("net.example.note", of: copied), Data("kept".utf8), fileSystem)
                XCTAssertEqual(info(copied)?.st_mtimespec.tv_sec, 1_000_000_000, fileSystem)

                // Attributes change inode numbers on ExFAT; the copy must still be recognised as its own.
                let cancelled = image.mountPoint.appendingPathComponent("cancelled tree")
                XCTAssertThrowsError(try copier(onFailure: { _ in .cancel }).copy(doomed, to: cancelled)) {
                    XCTAssertTrue($0 is Cancelled, fileSystem)
                }
                XCTAssertFalse(exists(cancelled), fileSystem)
            }
        }
    }

    func testCancelAtTheFirstAttributeOnOtherFileSystems() throws {
        try requireDiskTests()
        for fileSystem in ["ExFAT", "HFS+"] {
            try OwnImage.with(fileSystem: fileSystem) { image in
                try assertCancelAtTheFirstAttribute(in: image.mountPoint)
            }
        }
    }

    func testFullAttributeStoreIsVolumeFull() throws {
        try requireDiskTests()
        let temp = try TempFolder()
        let file = temp.url.appendingPathComponent("many attributes.txt")
        try write("x", to: file)
        for index in 0..<300 {
            setAttribute("net.example.attribute\(index)", Data(repeating: UInt8(index % 251), count: 1000), on: file)
        }
        try OwnImage.with(fileSystem: "ExFAT") { image in
            var failures: [FileFailure] = []
            let target = image.mountPoint.appendingPathComponent("copy.txt")
            let result = try copier(onFailure: { failures.append($0); return .skip }).copy(file, to: target)
            XCTAssertEqual(failures, [FileFailure(url: file, reason: .volumeFull)])
            XCTAssertEqual(result.skipped, [file])
            XCTAssertFalse(exists(target))
        }
    }

    func testNamesThatCollideOnTheTargetAreTaken() throws {
        try requireDiskTests()
        let temp = try TempFolder()
        let probe = temp.url.appendingPathComponent("Probe")
        try write("p", to: probe)
        guard exists(temp.url.appendingPathComponent("probe")) else { throw XCTSkip("temporary folder is case-sensitive") }

        try OwnImage.with(fileSystem: "Case-sensitive HFS+") { image in
            let source = image.mountPoint.appendingPathComponent("source")
            try write("upper", to: source.appendingPathComponent("A"))
            try write("lower", to: source.appendingPathComponent("a"))
            try write("upper", to: source.appendingPathComponent("D/inside.txt"))
            try write("lower", to: source.appendingPathComponent("d/inside.txt"))

            var failures: [FileFailure] = []
            let target = temp.url.appendingPathComponent("target")
            let result = try copier(onFailure: { failures.append($0); return .skip }).copy(source, to: target)

            XCTAssertEqual(failures.map(\.reason), [.taken, .taken])
            XCTAssertEqual(Set(result.skipped.map(\.lastPathComponent)), ["a", "d"])
            XCTAssertEqual(try text(target.appendingPathComponent("A")), "upper")
            XCTAssertEqual(try text(target.appendingPathComponent("D/inside.txt")), "upper")
            XCTAssertFalse(result.entries.contains { ["a", "d"].contains($0.source.lastPathComponent) })
        }
    }
}
