import Foundation

/// A valid catalog that is not installed yet. The user can review what it changes first.
public struct CatalogCandidate: Sendable, Identifiable {
    public let id = UUID()
    public let catalog: DriverCatalog
    /// True if a file is already at the destination.
    public let replacesExisting: Bool
    /// One line for each difference from the installed catalog.
    public let changes: [String]
    let data: Data
    let path: String
}

extension CatalogStore {
    /// No useful catalog is near this size.
    public static let maximumCatalogBytes = 5 * 1024 * 1024

    /// Validate `data` and compare it with the catalog it would replace. This writes nothing.
    /// `path` is the installed file for an update, or nil for a new catalog.
    public static func prepare(data: Data, named suggestedName: String, into userDirectory: String,
                               replacing path: String? = nil) throws -> CatalogCandidate {
        guard data.count <= maximumCatalogBytes else {
            throw WimToolError(message: "\(suggestedName) is too large to be a driver catalog.")
        }
        let catalog = try DriverCatalog.decode(data, source: suggestedName)
        let base = safeFileName(catalog.name ?? (suggestedName as NSString).deletingPathExtension)
        let target = path ?? (userDirectory as NSString).appendingPathComponent("\(base).\(fileExtension)")
        let installed = (try? Data(contentsOf: URL(fileURLWithPath: target)))
            .flatMap { try? DriverCatalog.decode($0, source: suggestedName) }
        return CatalogCandidate(catalog: catalog,
                                replacesExisting: FileManager.default.fileExists(atPath: target),
                                changes: installed.map { catalog.changes(from: $0) } ?? [],
                                data: data, path: target)
    }

    /// Write a candidate. The caller must get confirmation first if `replacesExisting` is true.
    @discardableResult
    public static func commit(_ candidate: CatalogCandidate) throws -> String {
        let folder = (candidate.path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try candidate.data.write(to: URL(fileURLWithPath: candidate.path), options: .atomic)
        return candidate.path
    }
}

extension DriverCatalog {
    /// The differences that affect which files a user downloads. "+" is new, "-" is removed,
    /// and "~" is changed.
    func changes(from old: DriverCatalog) -> [String] {
        var lines: [String] = []
        if old.displayName != displayName { lines.append("~ \(old.displayName) → \(displayName)") }
        if old.updateURL != updateURL {
            lines.append("~ updateURL: \(old.updateURL?.absoluteString ?? "none") → \(updateURL?.absoluteString ?? "none")")
        }
        let before = Dictionary(uniqueKeysWithValues: old.packages.map { ($0.id, $0) })
        let after = Dictionary(uniqueKeysWithValues: packages.map { ($0.id, $0) })
        for package in packages {
            guard let previous = before[package.id] else {
                lines.append("+ \(package.displayName) (\(package.downloadHost))"); continue
            }
            if previous.url != package.url || previous.sha256.lowercased() != package.sha256.lowercased()
                || previous.displayName != package.displayName {
                lines.append("~ \(previous.displayName) (\(previous.downloadHost)) → \(package.displayName) (\(package.downloadHost))")
            }
        }
        for package in old.packages where after[package.id] == nil {
            lines.append("- \(package.displayName) (\(package.downloadHost))")
        }
        let oldModels = Dictionary(uniqueKeysWithValues: old.models.map { ($0.name, $0) })
        let newNames = Set(models.map(\.name))
        for model in models where oldModels[model.name] != model {
            lines.append((oldModels[model.name] == nil ? "+ " : "~ ") + model.name)
        }
        for model in old.models where !newNames.contains(model.name) { lines.append("- \(model.name)") }
        return lines
    }
}
