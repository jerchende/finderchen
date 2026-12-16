import DiskArbitration
import Foundation
import IOKit

/// A mounted volume as the sidebar shows it.
public struct Volume: Equatable {
    public let url: URL
    public let name: String
    public let isEjectable: Bool
    public let isNetwork: Bool
    public let freeBytes: Int64?
    /// Identifies the physical device, also across APFS containers. `nil` for network volumes.
    public let deviceID: String?

    public init(
        url: URL, name: String, isEjectable: Bool, isNetwork: Bool, freeBytes: Int64?, deviceID: String?
    ) {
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
    static func isEjectable(
        removable: Bool, ejectable: Bool, internal isInternal: Bool, network: Bool, diskImage: Bool,
        isStartup: Bool, sharesDeviceWithStartup: Bool
    ) -> Bool {
        if isStartup || sharesDeviceWithStartup { return false }
        return removable || ejectable || !isInternal || network || diskImage
    }

    /// Describes the volume mounted at `url`, also when it is not listed by `mounted()` (for example `-nobrowse`).
    static func volume(at url: URL, startupDeviceID: String? = nil) -> Volume? {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey,
            .volumeIsLocalKey, .volumeIsRootFileSystemKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        let isNetwork = values.volumeIsLocal == false
        let isStartup = values.volumeIsRootFileSystem == true
        let disk = isNetwork ? nil : diskInfo(for: url)
        let device = disk?.device
        let name = values.volumeName ?? url.lastPathComponent
        let shares = device != nil && device == startupDeviceID
        return Volume(
            url: url,
            name: name,
            isEjectable: isEjectable(
                removable: values.volumeIsRemovable ?? false, ejectable: values.volumeIsEjectable ?? false,
                internal: values.volumeIsInternal ?? true, network: isNetwork, diskImage: disk?.isDiskImage ?? false,
                isStartup: isStartup, sharesDeviceWithStartup: shares),
            isNetwork: isNetwork,
            freeBytes: freeBytes(important: values.volumeAvailableCapacityForImportantUsage, plain: values.volumeAvailableCapacity),
            deviceID: device)
    }

    static func freeBytes(important: Int64?, plain: Int?) -> Int64? {
        if let important, important > 0 { return important }
        return plain.map(Int64.init)
    }

    private static func startupDeviceID() -> String? {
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
