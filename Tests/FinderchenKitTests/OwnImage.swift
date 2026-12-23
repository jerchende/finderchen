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

    /// `at`: an empty folder of the test to mount it on, instead of one beside the image; it must outlive the image.
    init(size: String = "10m", fileSystem: String = "HFS+", at place: URL? = nil) throws {
        let folder = try TempFolder()
        self.folder = folder
        imageURL = folder.url.appendingPathComponent("own.dmg").resolvingSymlinksInPath()
        mountPoint = try (place ?? folder.folder("mnt")).resolvingSymlinksInPath()
        do {
            // No partition map: the image's own disk is the one whole disk without content (see `ownDevice`).
            try OwnImage.hdiutil([
                "create", "-size", size, "-fs", fileSystem, "-layout", "NONE", "-volname", "FNDTEST", imageURL.path,
            ])
            // From here on the image may be attached, whatever happens next.
            let plist = try OwnImage.hdiutil([
                "attach", imageURL.path, "-nobrowse", "-mountpoint", mountPoint.path, "-plist",
            ])
            let parsed = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            let entities = parsed?["system-entities"] as? [[String: Any]] ?? []
            let mounted = entities.compactMap { $0["mount-point"] as? String }
            guard let entry = try OwnImage.ownDevice(in: entities),
                mounted.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }) == [mountPoint.path]
            else {
                throw OwnImageError.unidentified("attach reported mounted at \(mounted)")
            }
            device = String(entry.dropFirst("/dev/".count))
        } catch {
            cleanup()
            if let error = error as? OwnImageError, case .cannotRun = error { throw XCTSkip("hdiutil unavailable") }
            throw error
        }
    }

    deinit { cleanup() }

    /// The image's own whole disk among the entities of an attach or of `hdiutil info`, by what each says about
    /// itself, never by its place in the list (the order is not stable): the whole disk that has no content hint
    /// (the raw image; an APFS container's disk carries one) and is not the parent of another listed device (the
    /// container is the parent of the volume). HFS+ and ExFAT list this one disk only. Throws when that does not
    /// leave exactly one, so that nothing is guessed; `nil` when nothing is listed at all.
    static func ownDevice(in entities: [[String: Any]]) throws -> String? {
        let entries = entities.compactMap { $0["dev-entry"] as? String }
        if entries.isEmpty { return nil }
        let parents = Set(entries.compactMap { entry in
            entry.range(of: #"s\d+$"#, options: .regularExpression).map { String(entry[..<$0.lowerBound]) }
        })
        let candidates = entities.compactMap { entity -> String? in
            guard let entry = entity["dev-entry"] as? String, isWholeDisk(entry), !parents.contains(entry) else { return nil }
            let hint = entity["content-hint"] as? String ?? ""
            return hint.isEmpty ? entry : nil
        }
        guard candidates.count == 1, let own = candidates.first else {
            throw OwnImageError.unidentified("cannot tell the image's own disk among \(entries)")
        }
        return own
    }

    private static func isWholeDisk(_ entry: String) -> Bool {
        entry.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil
    }

    /// Whether `hdiutil info` still lists this image's own path.
    var isAttached: Bool {
        // Listed but not identifiable still counts as attached.
        if case .gone = lookup() { return false }
        return true
    }

    private enum Lookup {
        case gone
        case device(String)
        /// Listed, but its own disk cannot be told (or `hdiutil info` failed): nothing may be detached or deleted.
        case unknown
    }

    /// Creates an image, runs `body`, and detaches the image whether `body` returns or throws.
    static func with<T>(
        size: String = "10m", fileSystem: String = "HFS+", _ body: (OwnImage) throws -> T
    ) throws -> T {
        let image = try OwnImage(size: size, fileSystem: fileSystem)
        defer { image.cleanup() }
        return try body(image)
    }

    /// The device that `hdiutil info` lists right now for this image's own path, `nil` when it is not attached.
    private func lookup() -> Lookup {
        guard let data = try? OwnImage.hdiutil(["info", "-plist"]),
            let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return .unknown }
        for image in parsed["images"] as? [[String: Any]] ?? [] {
            guard let path = image["image-path"] as? String,
                URL(fileURLWithPath: path).resolvingSymlinksInPath().path == imageURL.path
            else { continue }
            guard let own = try? OwnImage.ownDevice(in: image["system-entities"] as? [[String: Any]] ?? []) else { return .unknown }
            return .device(own)
        }
        return .gone
    }

    /// Ejects the image and mounts it again at the same place, as a disk that is unplugged and plugged in again:
    /// the volume gets a new device number.
    func remount() throws {
        guard case .device(let current) = lookup() else { throw OwnImageError.unidentified("not attached or not identifiable") }
        _ = try OwnImage.hdiutil(["detach", current])
        guard case .gone = lookup() else { throw OwnImageError.unidentified("still attached") }
        // Another own image takes the number that was just freed, so that this one comes back under a new one.
        let placeholder = try OwnImage()
        defer { placeholder.cleanup() }
        let plist = try OwnImage.hdiutil(["attach", imageURL.path, "-nobrowse", "-mountpoint", mountPoint.path, "-plist"])
        let parsed = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        guard let entry = try OwnImage.ownDevice(in: parsed?["system-entities"] as? [[String: Any]] ?? []) else {
            throw OwnImageError.unidentified("attach reported nothing")
        }
        device = String(entry.dropFirst("/dev/".count))
    }

    /// Detaches only the device currently listed for this image's path, looked up again before every attempt.
    /// Does nothing when the image is not listed. Deletes the temporary folder only once the image is gone.
    func cleanup() {
        guard let folder else { return }
        for _ in 0..<10 {
            switch lookup() {
            case .gone:
                self.folder = nil  // image confirmed gone; the TempFolder deletes itself
                return
            case .unknown:
                // Nothing is detached on a guess; the folder stays (below).
                break
            case .device(let current):
                _ = try? OwnImage.hdiutil(["detach", current])
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        if case .gone = lookup() {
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
