import DiskArbitration
import Foundation
import IOKit

/// A mounted volume as the sidebar shows it.
public struct Volume: Equatable {
    public let url: URL
    public let name: String
    public let isEjectable: Bool
    public let isNetwork: Bool
    /// Mounted from a disk image: there is no device to unplug after ejecting.
    public let isDiskImage: Bool
    public let freeBytes: Int64?
    /// Identifies the physical device, also across APFS containers. `nil` for network volumes.
    public let deviceID: String?
    /// Identity that tells a different drive at the same path from the one the user chose: the volume UUID, which
    /// survives re-mounting, or, when the file system has none, volume identifier + creation date (+ total
    /// capacity for local volumes). The fallback may change when the volume is mounted again; that only makes
    /// `Ejector` refuse, never eject the wrong drive. `nil` if nothing can be determined; `Ejector` then compares
    /// everything that is known and refuses on any difference.
    public let identity: String?

    public init(
        url: URL, name: String, isEjectable: Bool, isNetwork: Bool, freeBytes: Int64?, deviceID: String?,
        identity: String? = nil, isDiskImage: Bool = false
    ) {
        self.isDiskImage = isDiskImage
        self.identity = identity
        self.url = url
        self.name = name
        self.isEjectable = isEjectable
        self.isNetwork = isNetwork
        self.freeBytes = freeBytes
        self.deviceID = deviceID
    }
}

public enum Volumes {
    /// Lists the volumes a user expects to see: the startup volume first, then the others by name.
    ///
    /// Must be called off the main thread: querying a dead network volume can block for a long time.
    public static func mounted() -> [Volume] {
        let urls =
            FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: [.volumeIsBrowsableKey, .volumeIsRootFileSystemKey],
                options: [.skipHiddenVolumes]) ?? []
        let startupDevice = startupDeviceID()
        var startup: [Volume] = []
        var others: [Volume] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.volumeIsBrowsableKey, .volumeIsRootFileSystemKey])
            guard values?.volumeIsBrowsable == true,
                let volume = volume(at: url, startupDeviceID: startupDevice)
            else { continue }
            if values?.volumeIsRootFileSystem == true { startup.append(volume) } else { others.append(volume) }
        }
        others.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return startup + others
    }

    /// The other volumes on the same physical device, without `volume` itself.
    public static func sharingDevice(with volume: Volume, in volumes: [Volume]) -> [Volume] {
        guard let device = volume.deviceID else { return [] }
        return volumes.filter { $0.deviceID == device && $0.url != volume.url }
    }

    /// The rule behind `Volume.isEjectable`, kept pure so it can be tested without drives.
    /// Fails closed: a local volume is only ejectable when both its own device and the startup device are
    /// known and differ. Network volumes have no device and stay ejectable.
    static func isEjectable(
        removable: Bool, ejectable: Bool, internal isInternal: Bool, network: Bool, diskImage: Bool,
        isStartup: Bool, deviceID: String?, startupDeviceID: String?
    ) -> Bool {
        if isStartup { return false }
        if !network {
            guard let deviceID, let startupDeviceID, deviceID != startupDeviceID else { return false }
        }
        return removable || ejectable || !isInternal || network || diskImage
    }

    /// Describes the volume mounted at `url` (which must be a volume root), also when `mounted()` does not
    /// list it (for example `-nobrowse`). `startupDeviceID` is `nil` when the lookup failed; local volumes are
    /// then reported as not ejectable.
    static func volume(at url: URL, startupDeviceID: String?) -> Volume? {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey,
            .volumeIsLocalKey, .volumeIsRootFileSystemKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeURLKey, .volumeUUIDStringKey,
            .volumeIdentifierKey, .volumeCreationDateKey, .volumeTotalCapacityKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys), let root = values.volume,
            root.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
        else { return nil }
        let isNetwork = values.volumeIsLocal == false
        let isStartup = values.volumeIsRootFileSystem == true
        let disk = isNetwork ? nil : diskInfo(for: url)
        let device = disk?.device
        return Volume(
            url: url,
            name: values.volumeName ?? url.lastPathComponent,
            isEjectable: isEjectable(
                removable: values.volumeIsRemovable ?? false, ejectable: values.volumeIsEjectable ?? false,
                internal: values.volumeIsInternal ?? true, network: isNetwork, diskImage: disk?.isDiskImage ?? false,
                isStartup: isStartup, deviceID: device, startupDeviceID: startupDeviceID),
            isNetwork: isNetwork,
            freeBytes: freeBytes(important: values.volumeAvailableCapacityForImportantUsage, plain: values.volumeAvailableCapacity),
            deviceID: device,
            identity: identity(
                uuid: values.volumeUUIDString, identifier: values.volumeIdentifier.map { "\($0)" },
                created: values.volumeCreationDate, capacity: values.volumeTotalCapacity, isNetwork: isNetwork),
            isDiskImage: disk?.isDiskImage ?? false)
    }

    /// The capacity is left out for network volumes: a share can grow or shrink while it stays mounted, and
    /// that must not make a disconnect fail.
    static func identity(uuid: String?, identifier: String?, created: Date?, capacity: Int?, isNetwork: Bool) -> String? {
        if let uuid, !uuid.isEmpty { return "uuid:" + uuid }
        guard let identifier, let created else { return nil }
        if isNetwork { return "fallback:\(identifier)|\(created.timeIntervalSince1970)" }
        guard let capacity else { return nil }
        return "fallback:\(identifier)|\(created.timeIntervalSince1970)|\(capacity)"
    }

    /// Free bytes of the volume holding `url`: the "important usage" figure when the system gives
    /// one, otherwise the plain one. Reads the file system.
    public static func freeBytes(of url: URL) -> Int64? {
        guard let values = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        else { return nil }
        return freeBytes(important: values.volumeAvailableCapacityForImportantUsage, plain: values.volumeAvailableCapacity)
    }

    /// `st_dev` of the nearest existing folder at or above `url`, following links, so that every spelling of a
    /// place (a link, another case) gives the device it lies on. Reads the file system: never on the main thread.
    public static func nearestFolderDevice(_ url: URL) -> Int32? {
        var path = url.standardizedFileURL.path
        while true {
            var info = stat()
            if stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { return info.st_dev }
            if path == "/" || path.isEmpty { return nil }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    static func freeBytes(important: Int64?, plain: Int?) -> Int64? {
        if let important, important > 0 { return important }
        return plain.map(Int64.init)
    }

    static func startupDeviceID() -> String? {
        diskInfo(for: URL(fileURLWithPath: "/", isDirectory: true))?.device
    }

    private static func diskInfo(for url: URL) -> (device: String?, isDiskImage: Bool)? {
        guard let session = DASessionCreate(nil),
            let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL),
            let bsdName = DADiskGetBSDName(disk)
        else { return nil }
        let description = DADiskCopyDescription(disk) as? [String: Any] ?? [:]
        let isImage = description[kDADiskDescriptionDeviceModelKey as String] as? String == "Disk Image"
        return (physicalDevice(bsdName: String(cString: bsdName)), isImage)
    }

    /// Walks the IORegistry upwards and returns the BSD name of the topmost whole disk, so a synthesized
    /// APFS disk and its physical store end up with the same name.
    private static func physicalDevice(bsdName: String) -> String? {
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsdName))
        var top: String?
        while entry != 0 {
            if IOObjectConformsTo(entry, "IOMedia") != 0,
                IORegistryEntryCreateCFProperty(entry, "Whole" as CFString, nil, 0)?.takeRetainedValue() as? Bool == true,
                let name = IORegistryEntryCreateCFProperty(entry, "BSD Name" as CFString, nil, 0)?.takeRetainedValue() as? String
            {
                top = name
            }
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            entry = result == KERN_SUCCESS ? parent : 0
        }
        return top
    }
}
