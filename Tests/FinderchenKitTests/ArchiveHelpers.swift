import Darwin
import XCTest

@testable import FinderchenKit

/// Packing and unpacking in a `TransferFixture`, without a center.
extension TransferFixture {
    func packJob(
        _ items: [String], decider: ScriptedDecider = ScriptedDecider(), configure: (inout ArchiveJob.Hooks) -> Void = { _ in }
    ) -> PackJob {
        var hooks = ArchiveJob.Hooks()
        configure(&hooks)
        return PackJob(
            items.map(url), severalName: "Archiv", environment: environment, control: control, decider: decider,
            hooks: hooks, progress: { [unowned self] in note($0) })
    }

    func unpackJob(
        _ archives: [String], decider: ScriptedDecider = ScriptedDecider(), configure: (inout ArchiveJob.Hooks) -> Void = { _ in }
    ) -> UnpackJob {
        var hooks = ArchiveJob.Hooks()
        configure(&hooks)
        return UnpackJob(
            archives.map(url), environment: environment, control: control, decider: decider, hooks: hooks,
            progress: { [unowned self] in note($0) })
    }

    /// Prepares and runs as the center does; `between` happens while the job waits in the queue.
    @discardableResult
    func finish(_ job: ArchiveJob, between: () throws -> Void = {}) throws -> OperationOutcome {
        do { try job.prepare() } catch { return job.outcome(endedBy: error) }
        try between()
        return job.run()
    }

    /// Writes an archive of `entries` and returns its URL.
    @discardableResult
    func archive(_ relative: String, _ entries: [ZipBuilder.Entry]) throws -> URL {
        let file = url(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(HostileArchives.bytes(entries)).write(to: file)
        return file
    }

    /// The folder of an item as the jobs name it.
    func folder(of relative: String) -> URL { url(relative).deletingLastPathComponent() }

    /// The paths in an archive, in its order.
    func entries(_ relative: String) throws -> [String] {
        try OpenArchive(url(relative)).directory().entries.map(\.path)
    }

    /// The bytes of one entry as text.
    func entry(_ path: String, of relative: String) throws -> String? {
        let archive = try OpenArchive(url(relative))
        guard let entry = try archive.directory().entries.first(where: { $0.path == path }) else { return nil }
        return String(decoding: try archive.unpacked(entry, in: temp.url), as: UTF8.self)
    }

    func link(_ relative: String, to target: String) {
        XCTAssertEqual(symlink(target, url(relative).path), 0, relative)
    }

    func rename(_ from: String, _ to: String) {
        XCTAssertEqual(Darwin.rename(url(from).path, url(to).path), 0, "\(from) -> \(to)")
    }

    func info(_ relative: String) throws -> stat { try XCTUnwrap(FileChecks.info(url(relative)), relative) }
}

let testQuarantine = Data("0083;5f000000;Testprogramm;".utf8)

func setQuarantine(_ url: URL) {
    let status = testQuarantine.withUnsafeBytes { setxattr(url.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
    XCTAssertEqual(status, 0, url.lastPathComponent)
}

func readQuarantine(_ url: URL) -> Data? {
    var bytes = [UInt8](repeating: 0, count: 1024)
    let count = getxattr(url.path, "com.apple.quarantine", &bytes, bytes.count, 0, XATTR_NOFOLLOW)
    return count < 0 ? nil : Data(bytes.prefix(count))
}
