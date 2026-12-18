import XCTest

@testable import FinderchenKit

/// Disk image tests touch real disk state, so they only run when `FINDERCHEN_DISK_TESTS=1` is set.
func requireDiskTests() throws {
    guard ProcessInfo.processInfo.environment["FINDERCHEN_DISK_TESTS"] == "1" else {
        throw XCTSkip("disk image tests only run with FINDERCHEN_DISK_TESTS=1")
    }
}

enum OwnImageError: Error {
    case cannotRun
    case failed(String)
    case unidentified(String)
}

/// A small disk image (10 MB, HFS+ unless told otherwise) that this test run created, mounted inside its own temporary folder.
/// Everything the tests eject must pass `assertOwn`. Cleanup always goes through a fresh `hdiutil info`
/// lookup by this image's own path, because macOS reuses disk numbers.
final class OwnImage {
    /// Temp folders of images that could not be detached stay alive, so their file is never deleted.
    nonisolated(unsafe) private static var leaked: [TempFolder] = []

    private var folder: TempFolder?
    let imageURL: URL
    let mountPoint: URL
    private(set) var device = ""  // BSD name of the whole disk as reported by hdiutil, e.g. "disk13"

    init(size: String = "10m", fileSystem: String = "HFS+") throws {
        let folder = try TempFolder()
        self.folder = folder
        imageURL = folder.url.appendingPathComponent("own.dmg").resolvingSymlinksInPath()
        mountPoint = try folder.folder("mnt").resolvingSymlinksInPath()
        do {
            // One whole disk without partition map: the attach output has exactly one device entry.
            try OwnImage.hdiutil([
                "create", "-size", size, "-fs", fileSystem, "-layout", "NONE", "-volname", "FNDTEST", imageURL.path,
            ])
            // From here on the image may be attached, whatever happens next.
            let plist = try OwnImage.hdiutil([
                "attach", imageURL.path, "-nobrowse", "-mountpoint", mountPoint.path, "-plist",
            ])
            let parsed = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            let entities = parsed?["system-entities"] as? [[String: Any]] ?? []
            // HFS+ and ExFAT attach as one whole disk. APFS adds a synthesized container and its volume; the
            // image's own device is the whole disk listed first, and detaching it takes the container along.
            let entries = entities.compactMap { $0["dev-entry"] as? String }
            let mounted = entities.compactMap { $0["mount-point"] as? String }
            guard let entry = entries.first, OwnImage.isWholeDisk(entry),
                mounted.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }) == [mountPoint.path]
            else {
                throw OwnImageError.unidentified("attach reported \(entries) mounted at \(mounted)")
            }
            device = String(entry.dropFirst("/dev/".count))
        } catch {
            cleanup()
            if let error = error as? OwnImageError, case .cannotRun = error { throw XCTSkip("hdiutil unavailable") }
            throw error
        }
    }

    deinit { cleanup() }

    private static func isWholeDisk(_ entry: String) -> Bool {
        entry.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil
    }

    /// Whether `hdiutil info` still lists this image's own path.
    var isAttached: Bool { currentDevice() != nil }

    /// Creates an image, runs `body`, and detaches the image whether `body` returns or throws.
    static func with<T>(
        size: String = "10m", fileSystem: String = "HFS+", _ body: (OwnImage) throws -> T
    ) throws -> T {
        let image = try OwnImage(size: size, fileSystem: fileSystem)
        defer { image.cleanup() }
        return try body(image)
    }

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
            if let whole = entries.first(where: OwnImage.isWholeDisk) {
                return whole
            }
        }
        return nil
    }

    /// Ejects the image and mounts it again at the same place, as a disk that is unplugged and plugged in again:
    /// the volume gets a new device number.
    func remount() throws {
        guard let current = currentDevice() else { throw OwnImageError.unidentified("not attached") }
        _ = try OwnImage.hdiutil(["detach", current])
        guard currentDevice() == nil else { throw OwnImageError.unidentified("still attached") }
        // Another own image takes the number that was just freed, so that this one comes back under a new one.
        let placeholder = try OwnImage()
        defer { placeholder.cleanup() }
        let plist = try OwnImage.hdiutil(["attach", imageURL.path, "-nobrowse", "-mountpoint", mountPoint.path, "-plist"])
        let parsed = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        let entries = (parsed?["system-entities"] as? [[String: Any]] ?? []).compactMap { $0["dev-entry"] as? String }
        guard let entry = entries.first, OwnImage.isWholeDisk(entry) else {
            throw OwnImageError.unidentified("attach reported \(entries)")
        }
        device = String(entry.dropFirst("/dev/".count))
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
