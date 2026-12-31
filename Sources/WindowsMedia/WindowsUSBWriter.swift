import Foundation
import SystemTools
import CryptoKit

public final class WindowsUSBWriter {
    let runner: ProcessRunner
    let wim: any WimSplitting
    /// install.wim larger than this (bytes) is split for FAT32.
    let splitThreshold: UInt64
    /// Part size handed to the splitter, in MiB. Stays under FAT32's 4 GiB file limit.
    let splitChunkMB: Int

    public init(runner: ProcessRunner, wim: any WimSplitting,
                splitThreshold: UInt64 = 4000 * 1024 * 1024, splitChunkMB: Int = 4000) {
        self.runner = runner
        self.wim = wim
        self.splitThreshold = splitThreshold
        self.splitChunkMB = splitChunkMB
    }

    /// Format the whole disk as MBR + a single FAT32 volume named `volumeName`.
    ///
    /// MBR, not GPT: on a disk of real USB size `diskutil eraseDisk ... GPT` prepends a 200 MB
    /// EFI System Partition, and Windows Setup can adopt *that* ESP — the one on the USB — as the
    /// boot volume instead of creating one on the target disk. Setup then finishes without error,
    /// but the installed machine boots only while the USB is attached and its internal disk never
    /// gets an ESP. UEFI firmware boots `\EFI\BOOT\BOOTX64.EFI` from an MBR FAT32 volume just as
    /// well, so nothing is lost by avoiding GPT here.
    ///
    /// The ESP is size-dependent — a GPT format of a small disk image produces none — so the
    /// hdiutil-backed integration tests cannot catch a regression here. `WindowsUSBWriterTests`
    /// asserts the argv instead.
    public func format(bsdName: String, volumeName: String) throws {
        let r = try runner.run("/usr/sbin/diskutil",
                               ["eraseDisk", "MS-DOS", volumeName, "MBR", "/dev/\(bsdName)"])
        if r.status != 0 {
            throw WimToolError(message: "diskutil eraseDisk failed (\(r.status)): \(r.stderr)")
        }
    }

    /// Copy ISO contents to the mounted USB, splitting install.wim when oversized.
    /// `progress(phase, fraction)`; phases: "copying" then (if split) "splitting".
    /// Returns a manifest with the hash of every byte that was read from the image.
    @discardableResult
    public func copyAndSplit(mountedISORoot: String, usbMountPoint: String,
                             installImageRelPath: String, installImageSizeBytes: UInt64,
                             progress: (String, Double) -> Void) throws -> ContentManifest {
        try Task.checkCancellation()
        var manifest = ContentManifest()
        let fm = FileManager.default
        let willSplit = installImageSizeBytes > splitThreshold
            && installImageRelPath.hasSuffix("install.wim")
        // Only .wim can be split for FAT32. A >4GB non-.wim install image (e.g. a large
        // install.esd) cannot fit and is not supported — fail clearly rather than letting
        // the copy fail cryptically on the FAT32 4GB limit.
        if installImageSizeBytes > splitThreshold && !willSplit {
            throw WimToolError(message: "Install image \(installImageRelPath) exceeds FAT32's 4 GB limit and only install.wim can be split; this image is not supported.")
        }

        let entries = try Self.fileList(root: mountedISORoot)
        var total: UInt64 = 0
        for e in entries where !(willSplit && e.rel == installImageRelPath) { total += e.size }
        var done: UInt64 = 0

        progress("copying", 0)
        for e in entries {
            try Task.checkCancellation()
            if willSplit && e.rel == installImageRelPath { continue }
            let dst = (usbMountPoint as NSString).appendingPathComponent(e.rel)
            try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent,
                                   withIntermediateDirectories: true)
            do {
                manifest.files[e.rel] = try Self.copyFile(from: (mountedISORoot as NSString).appendingPathComponent(e.rel),
                                  to: dst, size: e.size) { moved in
                    done += moved
                    progress("copying", total == 0 ? 1 : Double(done) / Double(total))
                }
            } catch {
                if error is CancellationError { throw error }
                // A bare Cocoa error names no file, which makes a copy failure unreadable
                // ("Error Domain=NSCocoaErrorDomain Code=513"). Say which file it was.
                throw WimToolError(message: "Could not copy \(e.rel) from the image: \(error.localizedDescription)")
            }
        }

        try verifyCopy(entries: entries, usbMountPoint: usbMountPoint, skipping: willSplit ? installImageRelPath : nil)

        try Task.checkCancellation()
        if willSplit {
            progress("splitting", 0)
            let srcWim = (mountedISORoot as NSString).appendingPathComponent(installImageRelPath)
            let outDir = (usbMountPoint as NSString).appendingPathComponent("sources")
            try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
            let outSWM = (outDir as NSString).appendingPathComponent("install.swm")
            try wim.split(wim: srcWim, outFirstSWM: outSWM, chunkMB: splitChunkMB,
                          progress: { progress("splitting", $0) })
            try Task.checkCancellation()
            try verifySplit(outDir: outDir, sourceSizeBytes: installImageSizeBytes)
            progress("splitting", 1)
            manifest.splitImageRelPath = installImageRelPath
        }
        return manifest
    }

    /// Check every copied file arrived at its full size. Same reasoning as `verifySplit`: a USB
    /// that stops accepting writes doesn't necessarily surface an error to `copyItem`.
    func verifyCopy(entries: [Entry], usbMountPoint: String, skipping: String?) throws {
        let fm = FileManager.default
        for e in entries where e.rel != skipping {
            let dst = (usbMountPoint as NSString).appendingPathComponent(e.rel)
            let size = ((try? fm.attributesOfItem(atPath: dst))?[.size] as? NSNumber)?.uint64Value
            guard let size else {
                throw WimToolError(message: "\(e.rel) is missing from the USB after copying.")
            }
            if size != e.size {
                throw WimToolError(message: """
                    \(e.rel) copied incompletely (\(size) of \(e.size) bytes). The USB may have \
                    disconnected during the write — try a port on the Mac itself rather than a hub \
                    or dock, then write again.
                    """)
            }
        }
    }

    /// FAT32's maximum file size, 4 GiB - 1.
    static let fat32MaxFileSize: UInt64 = 4 * 1024 * 1024 * 1024 - 1

    /// Check the split actually landed on the USB.
    ///
    /// `wimlib-imagex split` exits 0 even when the volume stopped accepting writes part-way: a USB
    /// that drops off the bus mid-split leaves a truncated `install.swm`, a "successful" write, and
    /// a stick that only fails hours later inside Windows Setup with 0x8007000D. Splitting rewrites
    /// each part's header and XML so the parts total slightly *under* the source (~0.5%); anything
    /// far below that means the write was cut short.
    func verifySplit(outDir: String, sourceSizeBytes: UInt64) throws {
        let fm = FileManager.default
        let parts = Self.splitParts(in: outDir).map { ($0 as NSString).lastPathComponent }
        guard !parts.isEmpty else {
            throw WimToolError(message: "Splitting install.wim produced no .swm parts on the USB.")
        }
        var total: UInt64 = 0
        for name in parts {
            let full = (outDir as NSString).appendingPathComponent(name)
            let size = ((try? fm.attributesOfItem(atPath: full))?[.size] as? NSNumber)?.uint64Value ?? 0
            if size > Self.fat32MaxFileSize {
                throw WimToolError(message: "\(name) is \(size) bytes, over FAT32's 4 GB file limit.")
            }
            total += size
            try wim.validatePart(at: full)   // catches a part whose tail never made it to the device
        }
        let minimum = sourceSizeBytes / 100 * 97
        if total < minimum {
            throw WimToolError(message: """
                The Windows image was not fully written: \(parts.count) part(s) totalling \(total) \
                bytes, expected at least \(minimum). The USB may have disconnected during the write \
                — try a port on the Mac itself rather than a hub or dock, then write again.
                """)
        }
    }

    /// Full paths of `install.swm`, `install2.swm` and so on, in part order.
    static func splitParts(in folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasPrefix("install") && $0.hasSuffix(".swm") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { (folder as NSString).appendingPathComponent($0) }
    }

    /// A file larger than this reports progress more than one time.
    static let chunkedCopyThreshold: UInt64 = 16 << 20
    static let copyChunkSize = 4 << 20

    /// Copy one file, report bytes as they move, and return the hash of the source bytes.
    ///
    /// `FileManager.copyItem` reports nothing until it returns, and a Windows ISO is mostly one
    /// enormous file. `install.wim` is often about 90% of the bytes. Copying it with `copyItem`
    /// holds the progress bar still for minutes, which looks like a hang.
    /// An existing item at the destination is removed first, so the copy never writes through a link.
    @discardableResult
    static func copyFile(from src: String, to dst: String, size: UInt64,
                         onCopied: (UInt64) -> Void) throws -> ContentManifest.Record {
        try Task.checkCancellation()
        let fm = FileManager.default
        if (try? fm.attributesOfItem(atPath: dst)) != nil { try fm.removeItem(atPath: dst) }
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: src))
        defer { try? input.close() }
        guard fm.createFile(atPath: dst, contents: nil) else {
            throw WimToolError(message: "could not create \(dst)")
        }
        let output = try FileHandle(forWritingTo: URL(fileURLWithPath: dst))
        defer { try? output.close() }
        var hasher = SHA256()
        var copied: UInt64 = 0
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: copyChunkSize), !chunk.isEmpty else { return false }
            try output.write(contentsOf: chunk)
            hasher.update(data: chunk)
            copied += UInt64(chunk.count)
            onCopied(UInt64(chunk.count))
            return true
        }) {}
        return .init(size: copied, sha256: Data(hasher.finalize()))
    }

    struct Entry { let rel: String; let size: UInt64 }

    /// El Torito boot catalogs, which are never copied.
    ///
    /// The boot catalog is an ISO 9660 structure that firmware reads from fixed sectors of an
    /// optical disc; nothing ever opens it by name, and it means nothing on a FAT32 USB, which
    /// boots from the MBR boot sector or `\EFI\BOOT\BOOTX64.EFI`. macOS exposes it mode 000, so
    /// copying it fails with NSFileWriteNoPermissionError — seen on UUP-generated Windows ISOs,
    /// which list it in the directory tree where Microsoft's retail ISOs do not.
    static let bootCatalogNames: Set<String> = ["boot.catalog", "boot.cat"]

    static func isBootCatalog(_ rel: String) -> Bool {
        bootCatalogNames.contains((rel as NSString).lastPathComponent.lowercased())
    }

    /// Recursively list files (relative paths) and sizes under `root`, skipping the boot catalog.
    /// The exclusion happens here so the file is left out of the byte total and of `verifyCopy`
    /// too, not just the copy loop.
    /// An image that contains a link is refused. A link can point to a file on this Mac, and a
    /// Windows image has no use for one.
    static func fileList(root: String) throws -> [Entry] {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: root) else { return [] }
        var out: [Entry] = []
        for case let rel as String in en {
            let full = (root as NSString).appendingPathComponent(rel)
            if isBootCatalog(rel) { continue }
            let attributes = try fm.attributesOfItem(atPath: full)
            let type = attributes[.type] as? FileAttributeType
            if type == .typeDirectory { continue }
            guard type == .typeRegular else {
                throw WimToolError(message: "The image contains \(rel), which is a link or a special file. This image is not supported.")
            }
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            out.append(Entry(rel: rel, size: size))
        }
        return out
    }
}
