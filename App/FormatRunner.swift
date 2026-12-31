import Foundation
import Combine
import DiskDiscovery
import SystemTools
import DiskFormat

@MainActor
final class FormatRunner: NSObject, ObservableObject {
    @Published var phase: String = ""
    @Published var fraction: Double = 0
    @Published var finished: Bool = false
    @Published var isRunning: Bool = false
    @Published var errorText: String?

    func start(disk: DiskInfo, options: FormatOptions) {
        phase = "formatting"; fraction = 0; finished = false; isRunning = true; errorText = nil
        Task.detached { [weak self] in await self?.run(disk: disk, options: options) }
    }

    private nonisolated func run(disk: DiskInfo, options: FormatOptions) async {
        do {
            guard DiskDiscovery.isStillAttached(disk) else { throw TargetChangedError() }
            try DiskFormatter(runner: SystemProcessRunner()).format(bsdName: disk.bsdName, options: options)
            await MainActor.run { self.fraction = 1; self.finished = true; self.isRunning = false }
        } catch {
            await MainActor.run { self.errorText = "\(error)"; self.finished = true; self.isRunning = false }
        }
    }
}
