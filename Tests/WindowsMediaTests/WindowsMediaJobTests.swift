import XCTest
import SystemTools
import TestSupport
@testable import WindowsMedia

/// These tests run the complete job of the app on a disk image. They do not use a real drive.
final class WindowsMediaJobTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("job-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func makeISO() throws -> String {
        let root = dir.appendingPathComponent("root")
        for (name, size) in [("sources/install.wim", 3_000_000), ("sources/appraiserres.dll", 5000),
                             ("efi/boot/bootaa64.efi", 700), ("setup.exe", 100)] {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7) }).write(to: url)
        }
        let iso = dir.appendingPathComponent("w.iso").path
        let made = try SystemProcessRunner().run("/usr/bin/hdiutil", ["makehybrid", "-iso", "-udf", "-o", iso, root.path])
        XCTAssertEqual(made.status, 0, made.stderr)
        return iso
    }
    private func attachTarget(sizeMB: Int) throws -> (HdiutilDevice, String) {
        let device = try HdiutilDevice(sizeMB: sizeMB)
        return (device, String(device.bsdDiskPath.dropFirst("/dev/".count)))
    }

    func testTheCompleteJobPassesItsOwnContentCheck() throws {
        let iso = try makeISO()
        let library = dir.appendingPathComponent("lib")
        try FileManager.default.createDirectory(at: library.appendingPathComponent("PC"), withIntermediateDirectories: true)
        try Data("driver".utf8).write(to: library.appendingPathComponent("PC/wifi.exe"))
        let (device, name) = try attachTarget(sizeMB: 256)
        defer { device.detach() }
        var phases: [String] = []
        var confirmed = 0
        try WindowsMediaJob(runner: SystemProcessRunner(), splitter: NativeWimSplitter()).run(
            .init(isoPath: iso, bsdName: name, customization: .init(bypassWin11: true),
                  driverRoot: library.path, driverProfiles: ["PC"]),
            confirmTarget: { confirmed += 1 },
            progress: { phase, _ in if phases.last != phase { phases.append(phase) } })
        XCTAssertEqual(confirmed, 1)
        XCTAssertEqual(phases, ["formatting", "copying", "customizing", "drivers", "verifying"])
    }

    /// If the disk changed, the job must stop before the erase.
    func testNothingIsErasedWhenTheTargetChanged() throws {
        struct Changed: Error {}
        let iso = try makeISO()
        final class Recorder: ProcessRunner, @unchecked Sendable {
            var calls: [[String]] = []
            func run(_ executable: String, _ arguments: [String]) throws -> ProcessResult {
                calls.append(arguments)
                return try SystemProcessRunner().run(executable, arguments)
            }
        }
        let runner = Recorder()
        XCTAssertThrowsError(try WindowsMediaJob(runner: runner, splitter: NativeWimSplitter()).run(
            .init(isoPath: iso, bsdName: "disk999"), confirmTarget: { throw Changed() }, progress: { _, _ in })) {
            XCTAssertTrue($0 is Changed)
        }
        XCTAssertFalse(runner.calls.contains { $0.first == "eraseDisk" })
        XCTAssertEqual(runner.calls.last?.first, "detach", "the image must not stay mounted")
    }

    func testTheContentCheckFindsDamageOfTheSameSize() throws {
        let file = dir.appendingPathComponent("a.bin")
        try Data(repeating: 1, count: 100).write(to: file)
        var manifest = ContentManifest()
        manifest.files["a.bin"] = try ContentVerifier.record(ofFileAt: file.path)
        XCTAssertNoThrow(try ContentVerifier.verify(manifest, at: dir.path, onRead: { _ in }))
        try (Data(repeating: 1, count: 99) + [2]).write(to: file)
        XCTAssertThrowsError(try ContentVerifier.verify(manifest, at: dir.path, onRead: { _ in }))
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try ContentVerifier.verify(manifest, at: dir.path, onRead: { _ in }))
    }

    /// wimlib compresses resources that the source does not compress. The Windows 11 26H2 image has
    /// thousands of them. The check must accept such parts and still find one changed byte.
    func testWimlibPartsAreAcceptedAndDamageIsFound() throws {
        guard let imagex = ProcessInfo.processInfo.environment["RUFUS_WIMLIB"]
            ?? WimTool.locateImagex(bundledDir: nil, allowHomebrew: true) else {
            throw XCTSkip("wimlib-imagex not installed")
        }
        let folder = dir.appendingPathComponent("capture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for i in 0..<6 {
            let bytes = (0..<700_000).map { _ in UInt8.random(in: 0...255) }
            try Data(bytes).write(to: folder.appendingPathComponent("\(i).bin"))
        }
        let runner = SystemProcessRunner()
        let tool = WimTool(runner: runner, imagexPath: imagex)
        let source = dir.appendingPathComponent("install.wim").path
        XCTAssertEqual(try runner.run(imagex, ["capture", folder.path, source, "--compress=LZX"]).status, 0)
        try tool.split(wim: source, outFirstSWM: dir.appendingPathComponent("install.swm").path, chunkMB: 2)
        let parts = WindowsUSBWriter.splitParts(in: dir.path)
        XCTAssertGreaterThan(parts.count, 1)
        XCTAssertNoThrow(try tool.verifyParts(parts, source: source, onRead: { _ in }))

        let file = try FileHandle(forUpdating: URL(fileURLWithPath: parts[1]))
        try file.seek(toOffset: 300_000)
        let old = try XCTUnwrap(try file.read(upToCount: 1))
        try file.seek(toOffset: 300_000)
        try file.write(contentsOf: Data([old[0] ^ 1]))
        try file.close()
        XCTAssertThrowsError(try tool.verifyParts(parts, source: source, onRead: { _ in })) {
            XCTAssertTrue("\($0)".contains("damaged"), "\($0)")
        }
    }

    /// Optional test with a real image. It needs about 10 GB of free space and some minutes.
    /// RUFUS_WINDOWS_ISO is the path of the ISO. RUFUS_WIMLIB is the path of wimlib-imagex. Without
    /// RUFUS_WIMLIB the test uses the built-in splitter.
    func testARealWindowsImage() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let iso = environment["RUFUS_WINDOWS_ISO"] else { throw XCTSkip("RUFUS_WINDOWS_ISO is not set") }
        let runner = SystemProcessRunner()
        let splitter: any WimSplitting = environment["RUFUS_WIMLIB"].map { WimTool(runner: runner, imagexPath: $0) }
            ?? NativeWimSplitter()
        let (device, name) = try attachTarget(sizeMB: 16_000)
        defer { device.detach() }
        var phase = "", started = Date()
        try WindowsMediaJob(runner: runner, splitter: splitter).run(
            .init(isoPath: iso, bsdName: name, customization: .init(bypassWin11: true, skipPrivacy: true,
                                                                   regionLocale: "en-US")),
            confirmTarget: {}, progress: { new, _ in
                guard new != phase else { return }
                if !phase.isEmpty { print("\(splitter.name) \(phase): \(Int(Date().timeIntervalSince(started))) s") }
                phase = new; started = Date()
            })
        print("\(splitter.name) \(phase): \(Int(Date().timeIntervalSince(started))) s")
    }
}
