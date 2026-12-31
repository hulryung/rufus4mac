import XCTest
import TestSupport
@testable import DiskDiscovery

final class DiskAttachmentTests: XCTestCase {
    func testReusedBSDNameDoesNotMatchPreviousAttachment() {
        let old = DiskInfo(bsdName: "disk4", model: "USB", sizeBytes: 1024, isRemovable: true, registryID: 10)
        let replacement = DiskInfo(bsdName: "disk4", model: "USB", sizeBytes: 1024, isRemovable: true, registryID: 11)
        XCTAssertEqual(old.id, replacement.id)
        XCTAssertNotEqual(old, replacement)
        XCTAssertFalse([replacement].contains(old))
        XCTAssertTrue([old].contains(old))
    }

    func testAChangedVolumeNameIsStillTheSameAttachment() {
        let a = DiskInfo(bsdName: "disk4", model: "USB", sizeBytes: 1, isRemovable: true, registryID: 1, volumeNames: ["A"])
        let b = DiskInfo(bsdName: "disk4", model: "USB", sizeBytes: 1, isRemovable: true, registryID: 1, volumeNames: ["B"])
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.hashValue, b.hashValue)
    }

    func testLargeAndBackupDisksNeedExtraConfirmation() {
        func disk(_ size: UInt64, backup: Bool = false) -> DiskInfo {
            DiskInfo(bsdName: "disk4", model: "USB", sizeBytes: size, isRemovable: true, isBackupDisk: backup)
        }
        XCTAssertFalse(disk(256_000_000_000).needsExtraConfirmation)
        XCTAssertTrue(disk(500_000_000_000).needsExtraConfirmation)
        XCTAssertTrue(disk(16_000_000_000, backup: true).needsExtraConfirmation)
    }

    /// Disk images are hidden from users. The attachment check fails after a detach.
    func testDiskImagesAreHiddenAndADetachedDiskIsNotAttached() throws {
        let device = try HdiutilDevice(sizeMB: 16)
        let name = String(device.bsdDiskPath.dropFirst("/dev/".count))
        XCTAssertFalse(DiskDiscovery.removableDisks().contains { $0.bsdName == name })
        let disk = DiskDiscovery.removableDisks(includingDiskImages: true).first { $0.bsdName == name }
        guard let disk else { device.detach(); return XCTFail("the test image is not in the full list") }
        XCTAssertTrue(DiskDiscovery.isStillAttached(disk, includingDiskImages: true))
        let other = DiskInfo(bsdName: disk.bsdName, model: disk.model, sizeBytes: disk.sizeBytes,
                             isRemovable: disk.isRemovable, registryID: (disk.registryID ?? 0) + 1)
        XCTAssertFalse(DiskDiscovery.isStillAttached(other, includingDiskImages: true))
        let unknown = DiskInfo(bsdName: disk.bsdName, model: disk.model, sizeBytes: disk.sizeBytes,
                               isRemovable: disk.isRemovable)
        XCTAssertFalse(DiskDiscovery.isStillAttached(unknown, includingDiskImages: true))
        device.detach()
        XCTAssertFalse(DiskDiscovery.isStillAttached(disk, includingDiskImages: true))
    }

    /// The volume of an APFS container is on a second whole disk. Show its name on the physical
    /// disk, and do not offer the container as a target.
    func testAPFSVolumesBelongToThePhysicalDisk() throws {
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("apfs-\(UUID().uuidString).dmg")
        defer { try? FileManager.default.removeItem(at: image) }
        func hdiutil(_ arguments: [String]) throws -> String {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = arguments; p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        _ = try hdiutil(["create", "-quiet", "-size", "60m", "-fs", "APFS", "-volname", "RUFUSAPFS", image.path])
        let output = try hdiutil(["attach", "-nobrowse", image.path])
        let devices = output.split(separator: "\n").compactMap { $0.split(separator: " ").first.map(String.init) }
        let physical = try XCTUnwrap(devices.first)
        defer { _ = try? hdiutil(["detach", "-force", physical]) }
        let disks = DiskDiscovery.removableDisks(includingDiskImages: true)
        let disk = try XCTUnwrap(disks.first { $0.devicePath == physical })
        XCTAssertEqual(disk.volumeNames, ["RUFUSAPFS"])
        XCTAssertEqual(disks.filter { devices.contains($0.devicePath) }.count, 1)
    }
}
