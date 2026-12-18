import XCTest

@testable import FinderchenKit

final class VolumeTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ReachGuard.install()
    }

    /// Whether the process `pid` has `file` open (`lsof -t` prints the ids of all processes that do; Spotlight may
    /// be one of them on a fresh image, so only the holder's own id counts).
    private static func isHeld(_ file: URL, by pid: Int32) -> Bool {
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-t", file.path]
        let output = Pipe()
        lsof.standardOutput = output
        lsof.standardError = FileHandle.nullDevice
        guard (try? lsof.run()) != nil else { return false }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        lsof.waitUntilExit()
        let holders = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int32($0) }
        return holders.contains(pid)
    }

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

    /// Tests never let the system show its eject dialog on the user's screen: the unmount gets `.withoutUI`.
    func testWithoutSystemDialogsTheUnmountGetsWithoutUI() async throws {
        let local = volume("a", device: "disk5", path: "/v/a", identity: "uuid:1")
        let net = Volume(
            url: URL(fileURLWithPath: "/v/net"), name: "net", isEjectable: true, isNetwork: true, freeBytes: nil,
            deviceID: nil, identity: "uuid:N")
        let recorder = UnmountRecorder()
        for volume in [local, net] {
            try await Ejector.eject(volume, systemDialogs: false, resolve: { _, _ in volume }, startupDevice: { "disk0" }) { url, options in
                recorder.options.append(options)
            }
        }
        XCTAssertEqual(recorder.options, [[.allPartitionsAndEjectDisk, .withoutUI], [.withoutUI]])
    }

    func testUnderTestsTheRealUnmountNeverShowsTheSystemsDialogAndTheGuardSeesIt() {
        XCTAssertEqual(Ejector.realOptions([.allPartitionsAndEjectDisk, .withoutUI]), [.allPartitionsAndEjectDisk, .withoutUI])
        let before = Ejector.systemDialogsUnderTests
        XCTAssertEqual(Ejector.realOptions([.allPartitionsAndEjectDisk]), [.allPartitionsAndEjectDisk, .withoutUI])
        XCTAssertEqual(Ejector.systemDialogsUnderTests, before + 1)
        // The guard reports this test after its end: that report is the point of this test.
        XCTExpectFailure("the guard reports the real unmount that asked for the system's dialogs")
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
        try await Ejector.eject(volume, systemDialogs: false)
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
        // Wait until `tail` really holds the file: lsof lists a process only once it has the file open.
        let holding = Date().addingTimeInterval(30)
        while Date() < holding, !Self.isHeld(busyFile, by: holder.processIdentifier) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(Self.isHeld(busyFile, by: holder.processIdentifier), "tail holds the file")

        try image.assertOwn(volume)
        do {
            try await Ejector.eject(volume, systemDialogs: false)
            XCTFail("expected the eject to fail")
        } catch let error as EjectError {
            XCTAssertEqual(error.reason, .systemRefused)
            XCTAssertEqual(error.blockers, ["tail"])
            XCTAssertNotNil(error.systemMessage)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: busyFile.path), "volume must stay mounted")
    }
}
