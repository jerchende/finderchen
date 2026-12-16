import XCTest

@testable import FinderchenKit

/// A 10 MB disk image that this test run created, mounted inside its own temporary folder.
/// Everything the tests eject must pass `assertOwn`.
private final class OwnImage {
    let folder: TempFolder
    let mountPoint: URL
    let device: String  // BSD name of the whole disk as reported by hdiutil, e.g. "disk13"
    private var detached = false

    init() throws {
        folder = try TempFolder()
        let image = folder.url.appendingPathComponent("own.dmg")
        mountPoint = try folder.folder("mnt").resolvingSymlinksInPath()
        do {
            try OwnImage.hdiutil(["create", "-size", "10m", "-fs", "APFS", "-volname", "FinderchenTest", image.path])
            let plist = try OwnImage.hdiutil([
                "attach", image.path, "-nobrowse", "-mountpoint", mountPoint.path, "-plist",
            ])
            let parsed = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            let entities = parsed?["system-entities"] as? [[String: Any]] ?? []
            // The whole disk is the entry without a partition suffix; the first one that is not a synthesized disk.
            let wholeDisks = entities.compactMap { $0["dev-entry"] as? String }
                .filter { $0.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil }
            guard let dev = wholeDisks.first else {
                throw XCTSkip("hdiutil reported no device")
            }
            device = String(dev.dropFirst("/dev/".count))
        } catch let error as OwnImageError {
            throw XCTSkip("hdiutil unavailable: \(error)")
        }
    }

    deinit { detach() }

    /// Detaches by the device hdiutil reported for this image, never by name.
    func detach() {
        guard !detached else { return }
        for _ in 0..<10 {
            if (try? OwnImage.hdiutil(["detach", "/dev/\(device)"])) != nil { break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        detached = true
    }

    /// Fails unless `volume` is exactly the mount point and device this image created.
    func assertOwn(_ volume: Volume, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(volume.url.resolvingSymlinksInPath().path, mountPoint.path, file: file, line: line)
        XCTAssertEqual(volume.deviceID, device, file: file, line: line)
        guard volume.url.resolvingSymlinksInPath().path == mountPoint.path, volume.deviceID == device else {
            throw XCTSkip("refusing to touch a volume that is not this test's own image")
        }
    }

    func volume() throws -> Volume {
        try XCTUnwrap(Volumes.volume(at: mountPoint))
    }

    @discardableResult
    static func hdiutil(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw OwnImageError.cannotRun }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw OwnImageError.failed(arguments[0]) }
        return data
    }
}

private enum OwnImageError: Error {
    case cannotRun
    case failed(String)
}

final class VolumeTests: XCTestCase {
    private func volume(_ name: String, device: String?, path: String? = nil) -> Volume {
        Volume(
            url: URL(fileURLWithPath: path ?? "/v/\(name)"), name: name, isEjectable: true, isNetwork: false,
            freeBytes: nil, deviceID: device)
    }

    func testStartupVolumeIsNotEjectable() throws {
        let startup = try XCTUnwrap(Volumes.volume(at: URL(fileURLWithPath: "/", isDirectory: true)))
        XCTAssertFalse(startup.isEjectable)
        XCTAssertNotNil(startup.deviceID)
    }

    func testEjectableRules() {
        func rule(
            removable: Bool = false, ejectable: Bool = false, internal: Bool = true, network: Bool = false,
            diskImage: Bool = false, startup: Bool = false, sharing: Bool = false
        ) -> Bool {
            Volumes.isEjectable(
                removable: removable, ejectable: ejectable, internal: `internal`, network: network,
                diskImage: diskImage, isStartup: startup, sharesDeviceWithStartup: sharing)
        }
        XCTAssertFalse(rule())
        XCTAssertTrue(rule(removable: true))
        XCTAssertTrue(rule(ejectable: true))
        XCTAssertTrue(rule(internal: false))
        XCTAssertTrue(rule(network: true))
        XCTAssertTrue(rule(diskImage: true))
        XCTAssertFalse(rule(removable: true, startup: true))
        XCTAssertFalse(rule(internal: false, sharing: true))
    }

    func testSharingDeviceExcludesSelfAndNilDevices() {
        let a = volume("a", device: "disk5")
        let b = volume("b", device: "disk5")
        let c = volume("c", device: "disk6")
        let n1 = volume("n1", device: nil)
        let n2 = volume("n2", device: nil)
        XCTAssertEqual(Volumes.sharingDevice(with: a, in: [a, b, c, n1]), [b])
        XCTAssertEqual(Volumes.sharingDevice(with: c, in: [a, b, c]), [])
        XCTAssertEqual(Volumes.sharingDevice(with: n1, in: [n1, n2]), [])
    }

    func testFreeBytesPrefersImportantUsage() {
        XCTAssertEqual(Volumes.freeBytes(important: 10, plain: 5), 10)
        XCTAssertEqual(Volumes.freeBytes(important: 0, plain: 5), 5)
        XCTAssertEqual(Volumes.freeBytes(important: nil, plain: 5), 5)
        XCTAssertNil(Volumes.freeBytes(important: nil, plain: nil))
    }

    func testMountedListsStartupVolumeFirst() throws {
        let volumes = Volumes.mounted()
        let first = try XCTUnwrap(volumes.first)
        XCTAssertEqual(first.url.path, "/")
        XCTAssertFalse(first.isEjectable)
        let rest = volumes.dropFirst().map(\.name)
        XCTAssertEqual(rest, rest.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    func testNonEjectableVolumeThrowsWithoutAttempt() async throws {
        let startup = try XCTUnwrap(Volumes.volume(at: URL(fileURLWithPath: "/", isDirectory: true)))
        do {
            try await Ejector.eject(startup)
            XCTFail("expected an error")
        } catch let error as EjectError {
            XCTAssertEqual(error.volumeName, startup.name)
            XCTAssertTrue(error.blockers.isEmpty)
        }
    }

    func testDiskImageMountsAndEjects() async throws {
        let image = try OwnImage()
        defer { image.detach() }
        let volume = try image.volume()
        try image.assertOwn(volume)
        XCTAssertTrue(volume.isEjectable)
        XCTAssertFalse(volume.isNetwork)
        XCTAssertNotNil(volume.freeBytes)
        try await Ejector.eject(volume)
        XCTAssertNotEqual(Volumes.volume(at: image.mountPoint)?.deviceID, image.device, "image is still mounted")
    }

    func testBusyImageNamesBlocker() async throws {
        let image = try OwnImage()
        defer { image.detach() }
        let volume = try image.volume()
        try image.assertOwn(volume)
        let busyFile = image.mountPoint.appendingPathComponent("busy.log")
        try Data("x".utf8).write(to: busyFile)

        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        holder.arguments = ["-f", busyFile.path]
        holder.standardOutput = FileHandle.nullDevice
        try holder.run()
        defer {
            holder.terminate()
            holder.waitUntilExit()
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        try image.assertOwn(volume)
        do {
            try await Ejector.eject(volume)
            XCTFail("expected the eject to fail")
        } catch let error as EjectError {
            XCTAssertEqual(error.blockers, ["tail"])
            XCTAssertNotNil(error.systemMessage)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: busyFile.path), "volume must stay mounted")
    }
}
