// WimSplit is MIT licensed. See LICENSE in this directory.

import Foundation

extension WimSplitter {
    /// Check that the parts form one complete set and hold every resource of the source image.
    /// This reads only the headers and tables. It does not check the data of the resources.
    public static func checkResources(parts: [String], withSource source: String) throws {
        let original = try FileHandle(forReadingFrom: URL(fileURLWithPath: source))
        defer { try? original.close() }
        let wanted = Set(try index(of: original).1.map(\.sha1))
        var found = Set<[UInt8]>()
        var numbers = Set<UInt16>()
        var guid: [UInt8]?
        for path in parts {
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? file.close() }
            let (header, blobs) = try index(of: file)
            guard Int(header.totalParts) == parts.count, numbers.insert(header.partNumber).inserted,
                  guid == nil || guid == header.guid else {
                throw WimError("\((path as NSString).lastPathComponent) does not belong to this set of parts")
            }
            guid = header.guid
            found.formUnion(blobs.map(\.sha1))
        }
        guard found == wanted else {
            throw WimError("the parts do not have the same resources as the source image")
        }
    }

    /// Compare split parts with the image they came from.
    ///
    /// `WimSplitter` copies each resource without a change. Thus each resource in a part must have
    /// the same bytes as the resource with the same SHA-1 in the source. No decompression is needed.
    /// This is not true for wimlib, which compresses resources that the source does not compress.
    /// `onRead` receives the number of bytes read from the parts.
    public static func compare(parts: [String], withSource source: String,
                               onRead: (UInt64) -> Void = { _ in }) throws {
        let original = try FileHandle(forReadingFrom: URL(fileURLWithPath: source))
        defer { try? original.close() }
        let (sourceHeader, sourceBlobs) = try index(of: original)
        try rejectSolid(header: sourceHeader, blobs: sourceBlobs)
        let wanted = Dictionary(sourceBlobs.map { ($0.sha1, $0) }, uniquingKeysWith: { first, _ in first })
        try checkResources(parts: parts, withSource: source)

        for path in parts {
            let name = (path as NSString).lastPathComponent
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? file.close() }
            _ = fcntl(file.fileDescriptor, F_NOCACHE, 1)
            let (header, blobs) = try index(of: file)
            for blob in blobs {
                guard let expected = wanted[blob.sha1], expected.resource.size == blob.resource.size,
                      expected.resource.uncompressedSize == blob.resource.uncompressedSize else {
                    throw WimError("\(name) has a resource that is not in the source image")
                }
                try compareBytes(file, at: blob.resource.offset, original, at: expected.resource.offset,
                                 count: blob.resource.size, name: name, onRead: onRead)
            }
            _ = try read(file, at: header.xmlData.offset, count: header.xmlData.size)
        }
    }

    private static func index(of file: FileHandle) throws -> (WimHeader, [BlobEntry]) {
        let header = try WimHeader(parsing: try read(file, at: 0, count: UInt64(WimHeader.byteCount)))
        return (header, try parseBlobTable(try read(file, at: header.blobTable.offset, count: header.blobTable.size)))
    }

    private static func compareBytes(_ a: FileHandle, at aOffset: UInt64, _ b: FileHandle, at bOffset: UInt64,
                                     count: UInt64, name: String, onRead: (UInt64) -> Void) throws {
        try a.seek(toOffset: aOffset)
        try b.seek(toOffset: bOffset)
        var remaining = count
        while remaining > 0 {
            try Task.checkCancellation()
            let size = Int(min(remaining, 4 << 20))
            try autoreleasepool {
                guard let x = try a.read(upToCount: size), let y = try b.read(upToCount: size),
                      x.count == size, x == y else {
                    throw WimError("\(name) is different from the source image")
                }
            }
            remaining -= UInt64(size)
            onRead(UInt64(size))
        }
    }
}
