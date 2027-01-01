import Foundation
import DiskArbitration
import IOKit

public enum DiskDiscovery {
    /// Enumerate whole disks that are removable/ejectable (USB sticks, SD cards),
    /// excluding internal/system disks. Returns whole-disk entries only (no slices).
    /// Disk images are not USB drives, so they are left out unless a test asks for them.
    public static func removableDisks(includingDiskImages: Bool = false) -> [DiskInfo] {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }

        var results: [DiskInfo] = []
        let matching = IOServiceMatching("IOMedia")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }

            guard boolProperty(service, "Whole") == true else { continue }

            guard let bsdName = stringProperty(service, "BSD Name"),
                  let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
                  let desc = DADiskCopyDescription(disk) as? [String: Any]
            else { continue }

            let removable = (desc[kDADiskDescriptionMediaRemovableKey as String] as? Bool) ?? false
            let ejectable = (desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool) ?? false
            let isInternal = (desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? false
            guard (removable || ejectable) && !isInternal else { continue }
            guard includingDiskImages || !isDiskImage(desc) else { continue }
            // An APFS container appears as a second whole disk. The physical disk is the target.
            guard !hasParentMedia(service) else { continue }

            let size = (desc[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value ?? 0
            let vendor = (desc[kDADiskDescriptionDeviceVendorKey as String] as? String) ?? ""
            let modelName = (desc[kDADiskDescriptionDeviceModelKey as String] as? String) ?? "Disk"
            let model = [vendor, modelName].filter { !$0.isEmpty }.joined(separator: " ")

            var registryID: UInt64 = 0
            let hasRegistryID = IORegistryEntryGetRegistryEntryID(service, &registryID) == KERN_SUCCESS
            let contents = volumes(on: service, session: session)
            results.append(DiskInfo(bsdName: bsdName, model: model.isEmpty ? "Disk" : model,
                                    sizeBytes: size, isRemovable: removable,
                                    registryID: hasRegistryID ? registryID : nil,
                                    volumeNames: contents.names, isBackupDisk: contents.isBackup))
        }
        return results
    }

    /// True if `disk` is still the same attachment. macOS can give its BSD name to another disk.
    /// Call this immediately before an erase or a raw write.
    public static func isStillAttached(_ disk: DiskInfo, includingDiskImages: Bool = false) -> Bool {
        disk.registryID != nil && removableDisks(includingDiskImages: includingDiskImages).contains(disk)
    }

    private static func isDiskImage(_ description: [String: Any]) -> Bool {
        let bus = description[kDADiskDescriptionDeviceProtocolKey as String] as? String
        let model = description[kDADiskDescriptionDeviceModelKey as String] as? String
        return bus == "Virtual Interface" || bus == "Disk Image" || model == "Disk Image"
    }

    private static func hasParentMedia(_ service: io_object_t) -> Bool {
        var found = false
        forEachRelative(of: service, options: kIORegistryIterateRecursively | kIORegistryIterateParents) {
            if IOObjectConformsTo($0, "IOMedia") != 0 { found = true }
        }
        return found
    }

    /// Volume names below a whole disk, and whether one of them is a Time Machine backup.
    private static func volumes(on whole: io_object_t, session: DASession) -> (names: [String], isBackup: Bool) {
        var names: [String] = []
        var isBackup = false
        let hiddenRoles: Set<String> = ["Preboot", "Recovery", "VM", "Update"]
        forEachRelative(of: whole, options: kIORegistryIterateRecursively) { child in
            guard let bsdName = stringProperty(child, "BSD Name") else { return }
            let roles = IORegistryEntryCreateCFProperty(child, "Role" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String] ?? []
            if roles.contains("Backup") { isBackup = true }
            guard hiddenRoles.isDisjoint(with: roles),
                  let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
                  let description = DADiskCopyDescription(disk) as? [String: Any],
                  let name = description[kDADiskDescriptionVolumeNameKey as String] as? String,
                  !name.isEmpty, name != "EFI" else { return }
            if !names.contains(name) { names.append(name) }
            if let mount = description[kDADiskDescriptionVolumePathKey as String] as? URL,
               FileManager.default.fileExists(atPath: mount.appendingPathComponent("Backups.backupdb").path) {
                isBackup = true
            }
        }
        return (names, isBackup)
    }

    private static func forEachRelative(of service: io_object_t, options: Int, _ body: (io_object_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(service, kIOServicePlane, IOOptionBits(options), &iterator)
            == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            body(entry)
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
    }

    private static func stringProperty(_ service: io_object_t, _ key: String) -> String? {
        guard let cf = IORegistryEntryCreateCFProperty(
            service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        else { return nil }
        if let s = cf as? String { return s }
        if let d = cf as? Data { return String(data: d, encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0 ")) }
        return nil
    }

    private static func boolProperty(_ service: io_object_t, _ key: String) -> Bool? {
        (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()) as? Bool
    }
}

// MARK: - Unmount

public enum UnmountError: Error { case sessionFailed, diskFailed, unmountFailed(String) }

extension DiskDiscovery {
    /// Unmount all volumes on the whole disk identified by `bsdName`.
    /// Blocks until the operation completes (or fails). Safe to call when nothing
    /// is mounted (returns immediately/succeeds).
    public static func unmountDisk(bsdName: String, timeout: TimeInterval = 30) throws {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { throw UnmountError.sessionFailed }
        let queue = DispatchQueue(label: "rufus4mac.unmount")
        DASessionSetDispatchQueue(session, queue)
        defer { DASessionSetDispatchQueue(session, nil) }

        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else {
            throw UnmountError.diskFailed
        }

        let box = UnmountBox()
        // passRetained (+1) is balanced by takeRetainedValue in the callback. This keeps
        // `box` alive for a late callback even after a timeout: if `sema.wait` times out and
        // we unwind, the caller's local ref drops but DA still holds the +1 via this pointer,
        // so the deferred callback runs on a live object (no use-after-free) and consumes the
        // retain. Tearing down the session queue does not synchronously drain an already-
        // dispatched callback, so the retain is what guarantees safety.
        let ctx = Unmanaged.passRetained(box).toOpaque()

        DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), unmountCallback, ctx)

        if box.sema.wait(timeout: .now() + timeout) == .timedOut {
            throw UnmountError.unmountFailed("timed out")
        }
        if let failure = box.failureMessage { throw UnmountError.unmountFailed(failure) }
    }
}

private func unmountCallback(
    _ disk: DADisk?,
    _ dissenter: DADissenter?,
    _ context: UnsafeMutableRawPointer?
) {
    let box = Unmanaged<UnmountBox>.fromOpaque(context!).takeRetainedValue()
    if let dissenter {
        let status = DADissenterGetStatus(dissenter)
        box.failureMessage = "unmount dissented (status \(status))"
    }
    box.sema.signal()
}

// Class-based box avoids Swift 6 strict-concurrency issues with mutable captures:
// writes happen on the DA dispatch queue; reads happen after the semaphore signals
// (happens-before), so no data race. The C context pointer holds a +1 retain
// (passRetained / takeRetainedValue) so the object stays alive for a late callback.
private final class UnmountBox {
    let sema = DispatchSemaphore(value: 0)
    var failureMessage: String?
}

/// A mounted, writable volume on an eligible external disk. Unlike a whole-disk write target,
/// this identifies the exact filesystem that receives additional files without formatting.
public struct USBVolume: Identifiable, Hashable, Sendable {
    public let mountPath: String
    public let name: String
    public let bsdName: String
    public let diskName: String
    public let availableBytes: UInt64
    public let fileSystem: String
    public var id: String { bsdName }
}

extension DiskDiscovery {
    public static func writableUSBVolumes() -> [USBVolume] {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
        let eligible = Set(removableDisks().map(\.bsdName))
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsReadOnlyKey, .volumeAvailableCapacityKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                         options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url -> USBVolume? in
            guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
                  let whole = DADiskCopyWholeDisk(disk),
                  let wholeName = DADiskGetBSDName(whole),
                  eligible.contains(String(cString: wholeName)),
                  let name = DADiskGetBSDName(disk),
                  let description = DADiskCopyDescription(disk) as? [String: Any],
                  let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsReadOnly == false,
                  let available = values.volumeAvailableCapacity else { return nil }
            return USBVolume(mountPath: url.path, name: values.volumeName ?? url.lastPathComponent,
                             bsdName: String(cString: name), diskName: String(cString: wholeName),
                             availableBytes: UInt64(max(0, available)),
                             fileSystem: description[kDADiskDescriptionVolumeKindKey as String] as? String ?? "unknown")
        }.sorted { $0.mountPath.localizedStandardCompare($1.mountPath) == .orderedAscending }
    }
}
