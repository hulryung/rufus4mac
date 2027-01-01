import Foundation
import Combine
import DiskDiscovery
import RufusCore
import SystemTools

/// Writes an image to a removable disk. Apple's `authopen` (setuid-root, entitled to open removable
/// volumes on behalf of the responsible app) opens the device and passes the descriptor to the app.
/// This avoids a persistent privileged helper and Full Disk Access: the app is the responsible
/// process, so the user gets an inline authorization prompt rather than a manual settings step.
@MainActor
final class ElevatedWriter: NSObject, ObservableObject {
    @Published var phase: String = ""
    @Published var fraction: Double = 0
    @Published var finished: Bool = false
    @Published var isRunning: Bool = false
    @Published var errorText: String?

    private var work: Task<Void, Never>?
    @Published var cancellationRequested = false
    func cancel() { guard isRunning else { return }; cancellationRequested = true; work?.cancel() }

    nonisolated static let cancelledText = "Task cancelled. The USB may be incomplete. Eject it in Finder before unplugging, and recreate the media before using it."

    func startWrite(imagePath: String, disk: DiskInfo, sha256Base64: String, verify: Bool) {
        phase = "preparing"; fraction = 0; finished = false; isRunning = true; errorText = nil
        cancellationRequested = false
        work = Task.detached { [weak self] in
            guard let self else { return }
            do {
                try await self.run(imagePath: imagePath, disk: disk,
                                   expectedBase64: sha256Base64, verify: verify)
                await self.finish(error: nil)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError || error as? WriteError == .cancelled
                await self.finish(error: cancelled ? Self.cancelledText : Self.describe(error))
            }
        }
    }

    private nonisolated static func describe(_ error: Error) -> String {
        switch error as? WriteError {
        case .verificationMismatch: return "Verification failed (data mismatch)."
        case .writeFailed(let code): return "Write failed: \(String(cString: strerror(code)))"
        case .readFailed(let code): return "Read failed: \(String(cString: strerror(code)))"
        default: return "\(error)"
        }
    }

    private func finish(error: String?) {
        errorText = error
        if error == nil { fraction = 1 }
        finished = true; isRunning = false
    }

    private func set(phase: String, fraction: Double) {
        guard isRunning else { return }
        self.phase = phase; self.fraction = fraction
    }

    private nonisolated func run(imagePath: String, disk: DiskInfo, expectedBase64: String, verify: Bool) async throws {
        try Task.checkCancellation()
        let source = try FileImageSource(url: URL(fileURLWithPath: imagePath))
        defer { source.close() }

        // 1) Unmount the whole disk (removable media unmounts without root).
        guard DiskDiscovery.isStillAttached(disk) else { throw TargetChangedError() }
        let unmount = try SystemProcessRunner().run("/usr/sbin/diskutil", ["unmountDisk", disk.devicePath])
        guard unmount.status == 0 else {
            throw AuthorizedDeviceError(message: "Could not unmount disk: \(unmount.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        // 2) Open the device. The password prompt can stay open for a long time, so check the disk
        //    again before the first byte. An open descriptor cannot move to another disk.
        let descriptor = try AuthorizedDevice.open(path: disk.rawDevicePath, isCancelled: { Task.isCancelled })
        guard AuthorizedDevice.descriptor(descriptor, matches: disk.rawDevicePath),
              DiskDiscovery.isStillAttached(disk) else {
            close(descriptor)
            throw TargetChangedError()
        }
        // The writer closes its copy. The original stays open for the check, so macOS cannot mount
        // the new volumes and change them first.
        let writerDescriptor = dup(descriptor)
        let reader = try DeviceBlockReader(fileDescriptor: descriptor)
        defer { reader.close() }
        guard writerDescriptor >= 0 else { throw WriteError.deviceOpenFailed(errno: errno) }
        let writer = DeviceBlockWriter(fileDescriptor: writerDescriptor)

        // 3) Write.
        await set(phase: "writing", fraction: 0)
        let engine = WriteEngine()
        try engine.write(source: source, to: writer, isCancelled: { Task.isCancelled }) { p in
            Task { await self.set(phase: "writing", fraction: p.fraction) }
        }

        // 4) Verify (optional): read the image back and compare SHA-256.
        guard verify else { return }
        guard let expected = Data(base64Encoded: expectedBase64) else { throw WriteError.invalidExpectedHash }
        await set(phase: "verifying", fraction: 0)
        try reader.rewind()
        try engine.verify(reader: reader, imageSize: source.size, expectedHash: expected,
                          isCancelled: { Task.isCancelled }) { p in
            Task { await self.set(phase: "verifying", fraction: p.fraction) }
        }
    }
}

/// The disk changed between the review and the erase step.
struct TargetChangedError: Error, CustomStringConvertible {
    var description: String { "The selected USB changed before the erase step. No data was erased. Select the USB again." }
}
