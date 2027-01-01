import Foundation
import SystemTools

/// Builds a Windows installation USB from start to finish. The app and the tests use the same job.
public struct WindowsMediaJob: Sendable {
    public struct Request: Sendable {
        public var isoPath: String
        public var bsdName: String
        public var customization: WindowsCustomization
        public var driverRoot: String?
        public var driverProfiles: [String]
        /// Read the finished USB back and compare the contents of every file.
        public var verifyContents: Bool
        public init(isoPath: String, bsdName: String, customization: WindowsCustomization = .init(),
                    driverRoot: String? = nil, driverProfiles: [String] = [], verifyContents: Bool = true) {
            self.isoPath = isoPath; self.bsdName = bsdName; self.customization = customization
            self.driverRoot = driverRoot; self.driverProfiles = driverProfiles
            self.verifyContents = verifyContents
        }
    }

    static let volumeName = "WIN"
    let runner: any ProcessRunner
    let splitter: any WimSplitting

    public init(runner: any ProcessRunner, splitter: any WimSplitting) {
        self.runner = runner; self.splitter = splitter
    }

    /// `confirmTarget` runs immediately before the erase. It must throw if the disk changed.
    public func run(_ request: Request, confirmTarget: () throws -> Void,
                    progress: (String, Double) -> Void) throws {
        try Task.checkCancellation()
        let inspector = ISOInspector(runner: runner)
        let info = try inspector.mountAndInspect(isoPath: request.isoPath)
        defer { inspector.detach(mountPoint: info.mountPoint) }
        guard info.isWindows, let imageRel = info.installImageRelPath else {
            throw WimToolError(message: "Not a Windows ISO.")
        }
        // Find problems in the image before the erase, not after it.
        _ = try WindowsUSBWriter.fileList(root: info.mountPoint)
        try Task.checkCancellation()

        let writer = WindowsUSBWriter(runner: runner, wim: splitter)
        progress("formatting", 0)
        try confirmTarget()
        try writer.format(bsdName: request.bsdName, volumeName: Self.volumeName)
        try Task.checkCancellation()
        var volume = try findVolume(on: request.bsdName)

        var manifest = try writer.copyAndSplit(mountedISORoot: info.mountPoint, usbMountPoint: volume.mountPoint,
                                               installImageRelPath: imageRel,
                                               installImageSizeBytes: info.installImageSizeBytes,
                                               progress: progress)
        try Task.checkCancellation()
        if !request.customization.isEmpty {
            progress("customizing", 1)
            let changed = try WindowsCustomizer.apply(usbRoot: volume.mountPoint, options: request.customization,
                                                      architecture: info.architecture)
            for (rel, contents) in changed {
                // FAT32 ignores case, so the image can use another spelling of the same name.
                for key in manifest.files.keys where key.lowercased() == rel.lowercased() {
                    manifest.files[key] = nil
                }
                manifest.files[rel] = .init(contents: contents)
            }
        }
        if let root = request.driverRoot, !request.driverProfiles.isEmpty {
            progress("drivers", 0)
            let copied = try DriverStore.copy(profileNames: request.driverProfiles, from: root,
                                              to: volume.mountPoint, progress: { progress("drivers", $0) })
            try DriverStore.verify(profiles: copied, root: root, usbRoot: volume.mountPoint)
            for profile in copied {
                for file in profile.files {
                    let source = "\(root)/\(profile.name)/\(file)"
                    manifest.files["\(DriverStore.usbFolderName)/\(profile.name)/\(file)"]
                        = try ContentVerifier.record(ofFileAt: source)
                }
            }
        }
        if request.verifyContents {
            volume = try remount(volume, on: request.bsdName)
            try verify(manifest, usbRoot: volume.mountPoint, isoRoot: info.mountPoint,
                       splitBytes: info.installImageSizeBytes, progress: progress)
        }
        // Eject writes all remaining data. If it fails, the USB can still be incomplete.
        try Task.checkCancellation()
        let eject = try runner.run("/usr/sbin/diskutil", ["eject", "/dev/\(request.bsdName)"])
        guard eject.status == 0 else {
            throw WimToolError(message: "The USB was written but could not be ejected: \(eject.stderr) Eject it in Finder before unplugging.")
        }
    }

    private func verify(_ manifest: ContentManifest, usbRoot: String, isoRoot: String, splitBytes: UInt64,
                        progress: (String, Double) -> Void) throws {
        let total = manifest.totalBytes + (manifest.splitImageRelPath == nil ? 0 : splitBytes)
        var done: UInt64 = 0
        func report(_ bytes: UInt64) {
            done += bytes
            progress("verifying", total == 0 ? 1 : min(1, Double(done) / Double(total)))
        }
        progress("verifying", 0)
        try ContentVerifier.verify(manifest, at: usbRoot, onRead: report)
        if let rel = manifest.splitImageRelPath {
            let sources = (usbRoot as NSString).appendingPathComponent("sources")
            try splitter.verifyParts(WindowsUSBWriter.splitParts(in: sources),
                                     source: (isoRoot as NSString).appendingPathComponent(rel), onRead: report)
        }
    }

    struct Volume { let device: String; let mountPoint: String }

    /// Find the mounted volume by name. The slice number is not fixed.
    func findVolume(on bsdName: String) throws -> Volume {
        for slice in 1...6 {
            let device = "/dev/\(bsdName)s\(slice)"
            guard let result = try? runner.run("/usr/sbin/diskutil", ["info", "-plist", device]),
                  result.status == 0,
                  let info = try? PropertyListSerialization.propertyList(
                    from: Data(result.stdout.utf8), options: [], format: nil) as? [String: Any],
                  info["VolumeName"] as? String == Self.volumeName,
                  let mount = info["MountPoint"] as? String, !mount.isEmpty else { continue }
            return Volume(device: device, mountPoint: mount)
        }
        throw WimToolError(message: "Could not locate the formatted volume.")
    }

    /// Unmount and mount the volume. This removes its files from the memory cache, so the check
    /// reads what the device stored.
    private func remount(_ volume: Volume, on bsdName: String) throws -> Volume {
        var failure = ""
        for attempt in 0..<5 {
            try Task.checkCancellation()
            // Spotlight can keep a new volume busy for a short time.
            if attempt > 0 { Thread.sleep(forTimeInterval: 2) }
            let result = try runner.run("/usr/sbin/diskutil", ["unmount", volume.device])
            if result.status == 0 {
                let mount = try runner.run("/usr/sbin/diskutil", ["mount", volume.device])
                guard mount.status == 0 else {
                    throw WimToolError(message: "Could not mount the USB again to check it: \(mount.stderr)")
                }
                return try findVolume(on: bsdName)
            }
            failure = result.stderr + result.stdout
        }
        throw WimToolError(message: "Could not unmount the USB to check it. Close the apps that use it. \(failure)")
    }
}
