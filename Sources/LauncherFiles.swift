import Foundation

/// A launch request only seeds a title search. A URL must never opt the user
/// into sending a query to connected accounts, or cause a file to be opened.
struct LauncherRequest: Equatable, Sendable {
    let query: String

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "keyline", parts.host?.lowercased() == "search",
              parts.path.isEmpty || parts.path == "/", parts.user == nil, parts.password == nil,
              parts.port == nil else { return nil }
        let raw = parts.queryItems?.first { $0.name == "q" }?.value ?? ""
        guard raw.utf8.count <= 1024, !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Derived, device-only metadata. Each load intersects the snapshot with the
/// current grants. All file operations still have to resolve a live bookmark.
actor FolderTitleCache {
    private let directory: URL?
    private var generation = 0
    private let name = "folder-titles-v1.json"

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("Keyline", isDirectory: true)
    }

    func load(grants: Set<UUID>) -> [SearchItem] {
        guard !grants.isEmpty, let file = directory?.appendingPathComponent(name),
              let data = try? Data(contentsOf: file),
              let rows = try? JSONDecoder().decode([SearchItem].self, from: data) else { return [] }
        return rows.filter { row in
            guard row.source == .files, row.url == nil, row.keywords == nil,
                  let id = FolderCatalog.grantID(for: row) else { return false }
            return grants.contains(id)
        }
    }

    func replace(with rows: [SearchItem], revision: Int) throws {
        guard revision >= generation else { return }
        generation = revision
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        let file = directory.appendingPathComponent(name)
        guard !rows.isEmpty else {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(rows.filter { row in
            row.source == .files && row.url == nil && row.keywords == nil && FolderCatalog.grantID(for: row) != nil
        })
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
}
