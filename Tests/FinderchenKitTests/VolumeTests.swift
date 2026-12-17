import XCTest

@testable import FinderchenKit

/// Disk image tests touch real disk state, so they only run when `FINDERCHEN_DISK_TESTS=1` is set.
private func requireDiskTests() throws {
    guard ProcessInfo.processInfo.environment["FINDERCHEN_DISK_TESTS"] == "1" else {
        throw XCTSkip("disk image tests only run with FINDERCHEN_DISK_TESTS=1")
    }
}

private enum OwnImageError: Error {
    case cannotRun
    case failed(String)
    case unidentified(String)
}

/// A 10 MB disk image that this test run created, mounted inside its own temporary folder.
/// Everything the tests eject must pass `assertOwn`. Cleanup always goes through a fresh `hdiutil info`
/// lookup by this image's own path, because macOS reuses disk numbers.
private final class OwnImage {
    /// Temp folders of images that could not be detached stay alive, so their file is never deleted.
    nonisolated(unsafe) private static var leaked: [TempFolder] = []

    private var folder: TempFolder?
    let imageURL: URL
    let mountPoint: URL
    private(set) var device = ""  // BSD name of the whole disk as reported by hdiutil, e.g. "disk13"

    init() throws {
        let folder = try TempFolder()
        self.folder = folder
        imageURL = folder.url.appendingPathComponent("own.dmg").resolvingSymlinksInPath()
        mountPoint = try folder.folder("mnt").resolvingSymlinksInPath()
        do {
            // One whole disk without partition map: the attach output has exactly one device entry.
            try OwnImage.hdiutil([
                "create", "-size", "10m", "-fs", "HFS+", "-layout", "NONE", "-volname", "FinderchenTest", imageURL.path,
            ])
            // From here on the image may be attached, whatever happens next.
            let plist = try OwnImage.hdiutil([
                "attach", imageURL.path, "-nobrowse", "-mountpoint", mountPoint.path, "-plist",
            ])
            let parsed = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            let entries = (parsed?["system-entities"] as? [[String: Any]] ?? []).compactMap { $0["dev-entry"] as? String }
            guard entries.count == 1, let entry = entries.first, entry.hasPrefix("/dev/disk") else {
                throw OwnImageError.unidentified("attach reported \(entries.count) devices")
            }
            device = String(entry.dropFirst("/dev/".count))
        } catch {
            cleanup()
            if let error = error as? OwnImageError, case .cannotRun = error { throw XCTSkip("hdiutil unavailable") }
            throw error
        }
    }

    deinit { cleanup() }

    /// The device that `hdiutil info` lists right now for this image's own path, `nil` when it is not attached.
    private func currentDevice() -> String? {
        guard let data = try? OwnImage.hdiutil(["info", "-plist"]),
            let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        for image in parsed["images"] as? [[String: Any]] ?? [] {
            guard let path = image["image-path"] as? String,
                URL(fileURLWithPath: path).resolvingSymlinksInPath().path == imageURL.path
            else { continue }
            let entries = (image["system-entities"] as? [[String: Any]] ?? []).compactMap { $0["dev-entry"] as? String }
            if let whole = entries.first(where: { $0.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil }) {
                return whole
            }
        }
        return nil
    }

    /// Detaches only the device currently listed for this image's path, looked up again before every attempt.
    /// Does nothing when the image is not listed. Deletes the temporary folder only once the image is gone.
    func cleanup() {
        guard let folder else { return }
        for _ in 0..<10 {
            guard let current = currentDevice() else {
                self.folder = nil  // image confirmed gone; the TempFolder deletes itself
                return
            }
            _ = try? OwnImage.hdiutil(["detach", current])
            Thread.sleep(forTimeInterval: 0.3)
        }
        if currentDevice() == nil {
            self.folder = nil
        } else {
            OwnImage.leaked.append(folder)
            self.folder = nil
            XCTFail("test image could not be detached: \(imageURL.path)")
        }
    }

    /// Fails unless `volume` is exactly the mount point and device this image created.
    func assertOwn(_ volume: Volume, file: StaticString = #filePath, line: UInt = #line) throws {
        let isOwn = volume.url.resolvingSymlinksInPath().path == mountPoint.path && volume.deviceID == device
        XCTAssertTrue(isOwn, "refusing to touch a volume that is not this test's own image", file: file, line: line)
        if !isOwn { throw OwnImageError.unidentified("not own volume") }
    }

    func volume() throws -> Volume {
        try XCTUnwrap(Volumes.volume(at: mountPoint, startupDeviceID: Volumes.startupDeviceID()))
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

final class VolumeTests: XCTestCase {
    private func volume(_ name: String, device: String?, path: String? = nil, identity: String? = nil) -> Volume {
        Volume(
            url: URL(fileURLWithPath: path ?? "/v/\(name)"), name: name, isEjectable: true, isNetwork: false,
            freeBytes: nil, deviceID: device, identity: identity)
    }

    func testStartupVolumeIsNotEjectable() throws {
        let startup = try XCTUnwrap(Volumes.volume(at: URL(fileURLWithPath: "/", isDirectory: true), startupDeviceID: Volumes.startupDeviceID()))
        XCTAssertFalse(startup.isEjectable)
        XCTAssertNotNil(startup.deviceID)
    }

    func testEjectableRules() {
        func rule(
            removable: Bool = false, ejectable: Bool = false, internal: Bool = true, network: Bool = false,
            diskImage: Bool = false, startup: Bool = false, device: String? = "disk5", startupDevice: String? = "disk0"
        ) -> Bool {
            Volumes.isEjectable(
                removable: removable, ejectable: ejectable, internal: `internal`, network: network,
                diskImage: diskImage, isStartup: startup, deviceID: device, startupDeviceID: startupDevice)
        }
        XCTAssertFalse(rule())
        XCTAssertTrue(rule(removable: true))
        XCTAssertTrue(rule(ejectable: true))
        XCTAssertTrue(rule(internal: false))
        XCTAssertTrue(rule(diskImage: true))
        XCTAssertFalse(rule(removable: true, startup: true))
        XCTAssertFalse(rule(internal: false, device: "disk0"), "same device as startup")
    }

    func testEjectableFailsClosedWhenDevicesAreUnknown() {
        func rule(network: Bool, device: String?, startupDevice: String?) -> Bool {
            Volumes.isEjectable(
                removable: true, ejectable: true, internal: false, network: network, diskImage: false,
                isStartup: false, deviceID: device, startupDeviceID: startupDevice)
        }
        XCTAssertTrue(rule(network: false, device: "disk5", startupDevice: "disk0"))
        XCTAssertFalse(rule(network: false, device: "disk5", startupDevice: nil), "startup device unknown")
        XCTAssertFalse(rule(network: false, device: nil, startupDevice: "disk0"), "own device unknown")
        XCTAssertTrue(rule(network: true, device: nil, startupDevice: nil), "network volumes stay ejectable")
        XCTAssertFalse(
            Volumes.isEjectable(
                removable: true, ejectable: true, internal: false, network: true, diskImage: false,
                isStartup: true, deviceID: nil, startupDeviceID: nil))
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
        let startup = try XCTUnwrap(
            Volumes.volume(at: URL(fileURLWithPath: "/", isDirectory: true), startupDeviceID: Volumes.startupDeviceID()))
        let recorder = UnmountRecorder()
        await assertEject(startup, reason: .notEjectable, recorder: recorder)
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testHandBuiltEjectableStartupVolumeIsRefused() async throws {
        let forged = Volume(
            url: URL(fileURLWithPath: "/", isDirectory: true), name: "forged", isEjectable: true, isNetwork: false,
            freeBytes: nil, deviceID: "disk0")
        let recorder = UnmountRecorder()
        await assertEject(forged, reason: .notEjectable, recorder: recorder)
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testPathThatIsNotAMountRootIsRefused() async throws {
        let folder = try TempFolder()
        let forged = Volume(
            url: folder.url, name: "forged", isEjectable: true, isNetwork: false, freeBytes: nil, deviceID: "disk9",
            identity: "uuid:X")
        let recorder = UnmountRecorder()
        await assertEject(forged, reason: .volumeChanged, recorder: recorder)
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testChangedIdentityIsRefusedAndSameIdentityUnmounts() async throws {
        let old = volume("a", device: "disk5", path: "/v/a", identity: "uuid:1")
        let swapped = volume("a", device: "disk5", path: "/v/a", identity: "uuid:2")
        let recorder = UnmountRecorder()
        await assertEject(old, reason: .volumeChanged, recorder: recorder, fresh: swapped)
        XCTAssertTrue(recorder.urls.isEmpty)

        // Without identity everything known must match.
        let renamed = volume("b", device: "disk5", path: "/v/a", identity: nil)
        await assertEject(volume("a", device: "disk5", path: "/v/a", identity: nil), reason: .volumeChanged,
            recorder: recorder, fresh: renamed)
        XCTAssertTrue(recorder.urls.isEmpty)

        try await Ejector.eject(old, resolve: { _, _ in old }, startupDevice: { "disk0" }) { url, options in
            recorder.urls.append(url)
            recorder.options.append(options)
        }
        XCTAssertEqual(recorder.urls, [old.url])
        XCTAssertEqual(recorder.options, [[.allPartitionsAndEjectDisk]])
    }

    func testChangedDeviceIDIsRefused() async throws {
        let old = volume("a", device: "disk5", path: "/v/a", identity: "uuid:1")
        let moved = volume("a", device: "disk6", path: "/v/a", identity: "uuid:1")
        let recorder = UnmountRecorder()
        await assertEject(old, reason: .volumeChanged, recorder: recorder, fresh: moved)
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testChangedIsNetworkIsRefused() async throws {
        let local = volume("a", device: nil, path: "/v/a", identity: "uuid:1")
        let net = Volume(
            url: local.url, name: "a", isEjectable: true, isNetwork: true, freeBytes: nil, deviceID: nil, identity: "uuid:1")
        let recorder = UnmountRecorder()
        await assertEject(net, reason: .volumeChanged, recorder: recorder, fresh: local)
        XCTAssertTrue(recorder.urls.isEmpty)
    }

    func testFallbackIdentityIgnoresCapacityOnlyForNetworkVolumes() {
        let created = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(
            Volumes.identity(uuid: nil, identifier: "7", created: created, capacity: 100, isNetwork: true),
            Volumes.identity(uuid: nil, identifier: "7", created: created, capacity: 200, isNetwork: true))
        XCTAssertNotEqual(
            Volumes.identity(uuid: nil, identifier: "7", created: created, capacity: 100, isNetwork: false),
            Volumes.identity(uuid: nil, identifier: "7", created: created, capacity: 200, isNetwork: false))
        XCTAssertNil(Volumes.identity(uuid: nil, identifier: "7", created: created, capacity: nil, isNetwork: false))
        XCTAssertNotNil(Volumes.identity(uuid: nil, identifier: "7", created: created, capacity: nil, isNetwork: true))
        XCTAssertEqual(Volumes.identity(uuid: "U", identifier: nil, created: nil, capacity: nil, isNetwork: true), "uuid:U")
    }

    func testDiskImageFlagIsPartOfTheVolume() {
        let plain = volume("a", device: "disk5")
        let image = Volume(
            url: plain.url, name: "a", isEjectable: true, isNetwork: false, freeBytes: nil, deviceID: "disk5", isDiskImage: true)
        XCTAssertFalse(plain.isDiskImage)
        XCTAssertTrue(image.isDiskImage)
        XCTAssertNotEqual(plain, image)
    }

    func testNetworkVolumeUnmountsWithoutEjectOption() async throws {
        let net = Volume(
            url: URL(fileURLWithPath: "/v/net"), name: "net", isEjectable: true, isNetwork: true, freeBytes: nil,
            deviceID: nil, identity: "uuid:N")
        let recorder = UnmountRecorder()
        try await Ejector.eject(net, resolve: { _, _ in net }, startupDevice: { nil }) { url, options in
            recorder.urls.append(url)
            recorder.options.append(options)
        }
        XCTAssertEqual(recorder.options, [[]])
    }

    func testSystemErrorBecomesSystemRefused() async throws {
        let vol = volume("a", device: "disk5", path: "/v/a", identity: "uuid:1")
        do {
            try await Ejector.eject(vol, resolve: { _, _ in vol }, startupDevice: { "disk0" }) { _, _ in
                throw NSError(domain: NSCocoaErrorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "busy"])
            }
            XCTFail("expected an error")
        } catch let error as EjectError {
            XCTAssertEqual(error.reason, .systemRefused)
            XCTAssertEqual(error.systemMessage, "busy")
        }
    }

    private final class UnmountRecorder {
        var urls: [URL] = []
        var options: [FileManager.UnmountOptions] = []
    }

    /// Ejects with the real lookup (or `fresh`) and a recording unmount, and expects `reason`.
    private func assertEject(
        _ volume: Volume, reason: EjectError.Reason, recorder: UnmountRecorder, fresh: Volume? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            let resolve: @Sendable (URL, String?) -> Volume?
            if let fresh { resolve = { _, _ in fresh } } else { resolve = { Volumes.volume(at: $0, startupDeviceID: $1) } }
            try await Ejector.eject(volume, resolve: resolve, startupDevice: { Volumes.startupDeviceID() }) { url, options in
                recorder.urls.append(url)
                recorder.options.append(options)
            }
            XCTFail("expected an error", file: file, line: line)
        } catch let error as EjectError {
            XCTAssertEqual(error.reason, reason, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    func testDiskImageMountsAndEjects() async throws {
        try requireDiskTests()
        let image = try OwnImage()
        defer { image.cleanup() }
        let volume = try image.volume()
        try image.assertOwn(volume)
        XCTAssertTrue(volume.isEjectable)
        XCTAssertFalse(volume.isNetwork)
        XCTAssertTrue(volume.isDiskImage)
        XCTAssertNotNil(volume.freeBytes)
        try await Ejector.eject(volume)
        XCTAssertNotEqual(
            Volumes.volume(at: image.mountPoint, startupDeviceID: nil)?.deviceID, image.device, "image is still mounted")
    }

    func testBusyImageNamesBlocker() async throws {
        try requireDiskTests()
        let image = try OwnImage()
        defer { image.cleanup() }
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
            XCTAssertEqual(error.reason, .systemRefused)
            XCTAssertEqual(error.blockers, ["tail"])
            XCTAssertNotNil(error.systemMessage)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: busyFile.path), "volume must stay mounted")
    }
}
