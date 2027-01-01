import Foundation
import CryptoKit

/// The expected contents of a finished USB. The copy fills it while it reads the source.
public struct ContentManifest: Sendable {
    public struct Record: Sendable, Equatable {
        public let size: UInt64
        public let sha256: Data
        public init(size: UInt64, sha256: Data) { self.size = size; self.sha256 = sha256 }
        init(contents: Data) { self.init(size: UInt64(contents.count), sha256: Data(SHA256.hash(data: contents))) }
    }
    public internal(set) var files: [String: Record] = [:]
    /// The install image, if it was split. Its parts are compared with the source image.
    public internal(set) var splitImageRelPath: String?
    public var totalBytes: UInt64 { files.values.reduce(0) { $0 + $1.size } }
}

public enum ContentVerifier {
    /// Read each file and compare it with the manifest. `onRead` receives the byte count of each chunk.
    public static func verify(_ manifest: ContentManifest, at root: String, onRead: (UInt64) -> Void) throws {
        for (rel, expected) in manifest.files.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            let path = (root as NSString).appendingPathComponent(rel)
            let found: ContentManifest.Record
            do { found = try record(ofFileAt: path, onRead: onRead) } catch {
                if error is CancellationError { throw error }
                throw WimToolError(message: "Could not read \(rel) from the USB: \(error.localizedDescription)")
            }
            guard found == expected else {
                throw WimToolError(message: "\(rel) on the USB is different from the source. The USB is not reliable. Try another port or another drive.")
            }
        }
    }

    static func record(ofFileAt path: String, onRead: (UInt64) -> Void = { _ in }) throws -> ContentManifest.Record {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        // Read from the device, not from the memory cache.
        _ = fcntl(file.fileDescriptor, F_NOCACHE, 1)
        var hasher = SHA256()
        var size: UInt64 = 0
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let chunk = try file.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            size += UInt64(chunk.count)
            onRead(UInt64(chunk.count))
            return true
        }) {}
        return .init(size: size, sha256: Data(hasher.finalize()))
    }
}
