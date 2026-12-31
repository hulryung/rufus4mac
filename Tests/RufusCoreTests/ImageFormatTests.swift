import XCTest
@testable import RufusCore

final class ImageFormatTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fmt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("root"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: dir.appendingPathComponent("root/a.txt"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func hdiutil(_ arguments: String...) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "\(arguments)")
    }

    func testACompressedDiskImageIsAProblemAndARawConversionIsNot() throws {
        let dmg = dir.appendingPathComponent("a.dmg"), raw = dir.appendingPathComponent("raw")
        try hdiutil("create", "-quiet", "-srcfolder", dir.appendingPathComponent("root").path, "-format", "UDZO", dmg.path)
        XCTAssertEqual(try ImageFormat.problem(at: dmg), .compressedDiskImage)
        try hdiutil("convert", "-quiet", dmg.path, "-format", "UDTO", "-o", raw.path)
        XCTAssertNil(try ImageFormat.problem(at: raw.appendingPathExtension("cdr")))
    }

    func testEncryptedImagesAreFoundByTheirSignature() throws {
        let new = dir.appendingPathComponent("new.dmg"), old = dir.appendingPathComponent("old.dmg")
        try (Data("encrcdsa".utf8) + Data(count: 1000)).write(to: new)
        try (Data(count: 1000) + Data("cdsaencr".utf8)).write(to: old)
        XCTAssertEqual(try ImageFormat.problem(at: new), .encryptedDiskImage)
        XCTAssertEqual(try ImageFormat.problem(at: old), .encryptedDiskImage)
    }

    func testOnlyAUDFImageHasUDF() throws {
        let root = dir.appendingPathComponent("root").path
        let udf = dir.appendingPathComponent("udf.iso"), iso = dir.appendingPathComponent("plain.iso")
        try hdiutil("makehybrid", "-quiet", "-udf", "-iso", "-o", udf.path, root)
        try hdiutil("makehybrid", "-quiet", "-iso", "-o", iso.path, root)
        XCTAssertTrue(try ImageFormat.hasUDF(at: udf))
        XCTAssertFalse(try ImageFormat.hasUDF(at: iso))
        XCTAssertNil(try ImageFormat.problem(at: iso))
    }

    func testAShortFileIsNotAProblem() throws {
        let file = dir.appendingPathComponent("short.img")
        try Data([1, 2]).write(to: file)
        XCTAssertNil(try ImageFormat.problem(at: file))
        XCTAssertFalse(try ImageFormat.hasUDF(at: file))
    }
}
