import XCTest
@testable import WimSplit

/// These tests build a small image in memory, so they do not need wimlib.
final class SplitComparisonTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cmp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func makeImage() throws -> String {
        var body: [UInt8] = [], table: [UInt8] = []
        for i in 0..<6 {
            let bytes = (0..<5000).map { UInt8(truncatingIfNeeded: $0 &* (i + 3)) }
            let resource = ResourceHeader(size: 5000, flags: i == 0 ? ResourceHeader.flagMetadata : 0,
                                          offset: UInt64(WimHeader.byteCount + body.count), uncompressedSize: 5000)
            table += BlobEntry(resource: resource, partNumber: 1, refCount: 1,
                               sha1: [UInt8](repeating: UInt8(i + 1), count: 20)).serialized()
            body += bytes
        }
        let xml = [UInt8]("<WIM/>".utf8)
        var header = WimHeaderTests.sample()
        header.version = 0x0001_0D00; header.partNumber = 1; header.totalParts = 1
        let tableAt = UInt64(WimHeader.byteCount + body.count)
        header.blobTable = .init(size: UInt64(table.count), flags: 0, offset: tableAt, uncompressedSize: UInt64(table.count))
        header.xmlData = .init(size: UInt64(xml.count), flags: 0, offset: tableAt + UInt64(table.count), uncompressedSize: UInt64(xml.count))
        header.bootMetadata = .init(size: 0, flags: 0, offset: 0, uncompressedSize: 0)
        let path = dir.appendingPathComponent("install.wim").path
        try Data(header.serialized() + body + table + xml).write(to: URL(fileURLWithPath: path))
        return path
    }
    private func split(_ image: String) throws -> [String] {
        let parts = try WimSplitter(partSizeBytes: 12_000)
            .split(wimPath: image, firstPartPath: dir.appendingPathComponent("install.swm").path)
        XCTAssertGreaterThan(parts.count, 2)
        return parts
    }

    func testAGoodSplitIsAccepted() throws {
        let image = try makeImage(), parts = try split(image)
        var read: UInt64 = 0
        XCTAssertNoThrow(try WimSplitter.compare(parts: parts, withSource: image) { read += $0 })
        XCTAssertEqual(read, 30_000)
    }

    /// The size check cannot find this problem.
    func testOneChangedByteIsFound() throws {
        let image = try makeImage(), parts = try split(image)
        let file = try FileHandle(forUpdating: URL(fileURLWithPath: parts[1]))
        try file.seek(toOffset: 4000)
        let old = try XCTUnwrap(try file.read(upToCount: 1))
        try file.seek(toOffset: 4000)
        try file.write(contentsOf: Data([old[0] ^ 1]))
        try file.close()
        XCTAssertThrowsError(try WimSplitter.compare(parts: parts, withSource: image))
    }

    func testAMissingPartIsFound() throws {
        let image = try makeImage(), parts = try split(image)
        XCTAssertNoThrow(try WimSplitter.checkResources(parts: parts, withSource: image))
        XCTAssertThrowsError(try WimSplitter.checkResources(parts: Array(parts.dropLast()), withSource: image))
        XCTAssertThrowsError(try WimSplitter.checkResources(parts: parts + [parts[0]], withSource: image))
        XCTAssertThrowsError(try WimSplitter.compare(parts: Array(parts.dropLast()), withSource: image))
    }

    /// The sizes in a header come from the file. A false size must not cause a large allocation.
    func testAFalseTableSizeIsRefused() throws {
        let image = try makeImage()
        var bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: image)))
        var header = try WimHeader(parsing: bytes)
        header.blobTable.size = 1 << 40
        bytes.replaceSubrange(0..<WimHeader.byteCount, with: header.serialized())
        try Data(bytes).write(to: URL(fileURLWithPath: image))
        XCTAssertThrowsError(try WimSplitter.checkResources(parts: [], withSource: image)) {
            XCTAssertTrue("\($0)".contains("not valid"), "\($0)")
        }
    }
}
