import Foundation

/// Identifying information for a candidate target disk.
public struct DiskInfo: Identifiable, Hashable, Sendable {
    public let bsdName: String          // e.g. "disk4"
    public let model: String            // e.g. "SanDisk Ultra"
    public let sizeBytes: UInt64
    public let registryID: UInt64? // Identifies this attachment, even when a BSD name is reused.
    public let isRemovable: Bool
    public let volumeNames: [String]    // Includes the volumes of an APFS container on this disk.
    public let isBackupDisk: Bool

    public var id: String { bsdName }
    public var devicePath: String { "/dev/\(bsdName)" }
    public var rawDevicePath: String { "/dev/r\(bsdName)" }

    public init(bsdName: String, model: String, sizeBytes: UInt64, isRemovable: Bool, registryID: UInt64? = nil,
                volumeNames: [String] = [], isBackupDisk: Bool = false) {
        self.volumeNames = volumeNames
        self.isBackupDisk = isBackupDisk
        self.registryID = registryID
        self.bsdName = bsdName
        self.model = model
        self.sizeBytes = sizeBytes
        self.isRemovable = isRemovable
    }

    /// Installation sticks are rarely this large. Backup and storage drives often are.
    public static let largeDiskBytes: UInt64 = 300_000_000_000
    public var isLarge: Bool { sizeBytes >= Self.largeDiskBytes }
    public var needsExtraConfirmation: Bool { isLarge || isBackupDisk }

    /// Two values are equal if they describe the same attachment. Volume names can change while a
    /// disk stays connected, so they are not part of its identity.
    public static func == (a: DiskInfo, b: DiskInfo) -> Bool {
        a.bsdName == b.bsdName && a.registryID == b.registryID && a.model == b.model
            && a.sizeBytes == b.sizeBytes && a.isRemovable == b.isRemovable
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(bsdName)
        hasher.combine(registryID)
    }

    public var displaySize: String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .decimal
        fmt.allowedUnits = [.useGB, .useMB]
        return fmt.string(fromByteCount: Int64(sizeBytes))
    }
}
