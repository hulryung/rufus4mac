import Foundation

/// File names that come from a catalog or a server. They must stay in the folder the app chose.
public enum SafeFileName {
    /// Return `raw` if it is one plain file name. Return nil for a path, a hidden file or an empty name.
    public static func validated(_ raw: String) -> String? {
        guard !raw.isEmpty, !raw.hasPrefix("."), raw.utf8.count <= 255,
              !raw.unicodeScalars.contains(where: { "/\\:".unicodeScalars.contains($0) || $0.value < 32 })
        else { return nil }
        return raw
    }

    /// The URL of `name` in `folder`. This throws if the result is not directly in `folder`.
    public static func destination(for name: String, in folder: URL) throws -> URL {
        let result = folder.appendingPathComponent(name).standardizedFileURL
        guard validated(name) != nil,
              result.deletingLastPathComponent().path == folder.standardizedFileURL.path else {
            throw WimToolError(message: "\"\(name)\" is not a safe file name. The file was not saved.")
        }
        return result
    }
}
