import Foundation

/// Checks for image files that a byte-for-byte copy cannot make into a usable USB.
public enum ImageFormat {
    public enum Problem: Error, Equatable, Sendable { case compressedDiskImage, encryptedDiskImage }

    /// Find a macOS disk image container. Its bytes are not disk sectors.
    public static func problem(at url: URL) throws -> Problem? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let head = try file.read(upToCount: 8) ?? Data()
        if head == Data("encrcdsa".utf8) { return .encryptedDiskImage }
        let size = try file.seekToEnd()
        guard size >= 512 else { return nil }
        // An encrypted image of the older type keeps its signature at the end.
        try file.seek(toOffset: size - 8)
        if try file.read(upToCount: 8) == Data("cdsaencr".utf8) { return .encryptedDiskImage }
        // A UDIF image ends with a 512-byte block that starts with "koly".
        try file.seek(toOffset: size - 512)
        return try file.read(upToCount: 4) == Data("koly".utf8) ? .compressedDiskImage : nil
    }

    /// True if the image has a UDF file system. Windows installers use UDF. Most Linux images do not.
    public static func hasUDF(at url: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        // The volume recognition sequence starts at sector 16. Each entry uses one sector.
        for sector in UInt64(16)..<48 {
            try file.seek(toOffset: sector * 2048 + 1)
            guard let id = try file.read(upToCount: 5), id.count == 5 else { return false }
            if id == Data("NSR02".utf8) || id == Data("NSR03".utf8) { return true }
        }
        return false
    }
}
