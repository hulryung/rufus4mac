import Foundation
import SystemTools
import WindowsMedia

/// The catalogs rufus4mac offers devices from: the bundled one, plus any the user installed.
///
/// Catalogs are plain JSON files in one folder, so sharing a device list is sending a file and
/// updating one is re-fetching it. Everything that lands here is validated first — a catalog names
/// executables that will be run on a freshly installed machine, and once catalogs come from other
/// people that is the whole of the trust story.
@MainActor
final class CatalogLibrary: ObservableObject {
    @Published private(set) var catalogs: [LoadedCatalog] = []
    /// Files that failed to load, reported rather than silently dropped.
    @Published private(set) var problems: [String] = []

    /// ~/Library/Application Support/rufus4mac/Catalogs
    static let rootURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("rufus4mac/Catalogs", isDirectory: true)
    }()

    init() { refresh() }

    var entries: [CatalogEntry] { CatalogStore.entries(in: catalogs) }

    func catalog(for entry: CatalogEntry) -> DriverCatalog? {
        CatalogStore.catalog(for: entry, in: catalogs)
    }

    func refresh() {
        try? FileManager.default.createDirectory(at: Self.rootURL, withIntermediateDirectories: true)
        let result = CatalogStore.loadAll(userDirectory: Self.rootURL.path)
        catalogs = result.catalogs
        problems = result.problems
    }

    /// Read a catalog file. This installs nothing. Call `install` with the result.
    func candidate(fromFile url: URL) throws -> CatalogCandidate {
        try CatalogStore.prepare(data: Data(contentsOf: url), named: url.lastPathComponent,
                                 into: Self.rootURL.path)
    }

    /// Fetch a catalog and remember where it came from, so it can be updated later.
    func candidate(from url: URL) async throws -> CatalogCandidate {
        let data = try stampUpdateURL(url, into: try await fetch(url))
        return try CatalogStore.prepare(data: data, named: url.lastPathComponent, into: Self.rootURL.path)
    }

    /// Fetch the new version of an installed catalog. The installed file stays until `install`.
    func update(for loaded: LoadedCatalog) async throws -> CatalogCandidate {
        guard let source = loaded.catalog.updateURL, let path = loaded.origin.path else {
            throw CatalogLibraryError.notUpdatable
        }
        let data = try stampUpdateURL(source, into: try await fetch(source))
        return try CatalogStore.prepare(data: data, named: loaded.name, into: Self.rootURL.path, replacing: path)
    }

    func install(_ candidate: CatalogCandidate) throws {
        try CatalogStore.commit(candidate)
        refresh()
    }

    func remove(_ loaded: LoadedCatalog) {
        guard let path = loaded.origin.path else { return }
        try? FileManager.default.removeItem(atPath: path)
        refresh()
    }

    private func fetch(_ url: URL) async throws -> Data {
        guard url.scheme?.lowercased() == "https" else { throw CatalogLibraryError.notHTTPS }
        let (file, _) = try await DownloadClient.download(
            url, maximumBytes: Int64(CatalogStore.maximumCatalogBytes), progress: { _, _ in })
        defer { try? FileManager.default.removeItem(at: file) }
        return try Data(contentsOf: file)
    }

    private func stampUpdateURL(_ url: URL, into data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CatalogLibraryError.notACatalog
        }
        if object["updateURL"] == nil { object["updateURL"] = url.absoluteString }
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }
}

enum CatalogLibraryError: LocalizedError {
    case notHTTPS, notUpdatable, notACatalog
    var errorDescription: String? {
        switch self {
        case .notHTTPS: return "Catalogs are fetched over https only."
        case .notUpdatable: return "This catalog does not say where to update from."
        case .notACatalog: return "That file is not a driver catalog."
        }
    }
}
