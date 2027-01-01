import Foundation
import Combine
import DiskDiscovery
import SystemTools
import WindowsMedia

/// Runs `WindowsMediaJob` off the main actor and publishes its progress.
@MainActor
final class WindowsWriter: NSObject, ObservableObject {
    @Published var phase: String = ""
    @Published var fraction: Double = 0
    @Published var finished: Bool = false
    @Published var isRunning: Bool = false
    @Published var errorText: String?

    private var work: Task<Void, Never>?
    @Published var cancellationRequested = false
    func cancel() { guard isRunning else { return }; cancellationRequested = true; work?.cancel() }

    func start(disk: DiskInfo, request: WindowsMediaJob.Request, useNativeSplitter: Bool = false) {
        phase = "preparing"; fraction = 0; finished = false; isRunning = true; errorText = nil
        cancellationRequested = false
        work = Task.detached { [weak self] in
            guard let self else { return }
            do {
                let runner = SystemProcessRunner()
                try WindowsMediaJob(runner: runner, splitter: Self.splitter(native: useNativeSplitter, runner: runner))
                    .run(request, confirmTarget: {
                        guard DiskDiscovery.isStillAttached(disk) else { throw TargetChangedError() }
                    }, progress: { phase, fraction in Task { await self.set(phase, fraction) } })
                await self.finish(error: nil)
            } catch {
                await self.finish(error: Task.isCancelled || error is CancellationError
                                  ? ElevatedWriter.cancelledText : "\(error)")
            }
        }
    }

    private func set(_ phase: String, _ fraction: Double) {
        if isRunning { self.phase = phase; self.fraction = fraction }
    }
    private func finish(error: String?) {
        errorText = error
        if error == nil { fraction = 1 }
        finished = true; isRunning = false
    }

    /// The MIT-licensed splitter needs no external binary; wimlib is only located when it is the
    /// one actually being used, so a missing bundle can't block the native path.
    private nonisolated static func splitter(native: Bool, runner: SystemProcessRunner) throws -> any WimSplitting {
        if native { return NativeWimSplitter() }
        #if DEBUG
        let allowHomebrew = true
        #else
        let allowHomebrew = false
        #endif
        let folder = Bundle.main.resourceURL?.appendingPathComponent("wimlib").path
        guard let imagex = WimTool.locateImagex(bundledDir: folder, allowHomebrew: allowHomebrew) else {
            throw AuthorizedDeviceError(message: "Bundled wimlib-imagex not found.")
        }
        return WimTool(runner: runner, imagexPath: imagex)
    }
}
