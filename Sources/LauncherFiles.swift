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

/// Coalesce the same file reached through different grants. These paths
/// are only for comparing visible results. They never confer access, enter
/// the title cache or replace the winning row's bookmark or learned ID.
struct FileSearchLocations: Sendable {
    var roots: [UUID: String] = [:]
    var pins: [String: String] = [:]

    private func path(_ row: SearchItem) -> String? {
        guard row.source == .files else { return nil }
        if let url = row.url, url.isFileURL { return url.standardizedFileURL.path }
        if let pin = pins[row.id] { return pin }
        guard let (grant, relative) = FolderCatalog.location(row.id), let root = roots[grant] else { return nil }
        if relative.isEmpty { return root }
        return (root.hasSuffix("/") ? root : root + "/") + relative
    }

    func unique(_ rows: [SearchItem], retaining id: String?) -> [SearchItem] {
        guard rows.count > 1, !pins.isEmpty || roots.count > 1 || rows.contains(where: {
            $0.source == .files && $0.url?.isFileURL == true
        }) else { return rows }
        var seen = Set<String>()
        if let id, let selected = rows.first(where: { $0.id == id }), let key = path(selected) {
            seen.insert(key)
        }
        return rows.filter { row in
            guard row.id != id, let key = path(row) else { return true }
            return seen.insert(key).inserted
        }
    }

    // A pin can outrank the same document in a shared folder. Handoff
    // needs the grant-relative breadcrumb, never the absolute pin path.
    // Only accept a unique, already indexed document from a current grant.
    func grantedCopy(of row: SearchItem, in index: SearchIndex) -> SearchItem? {
        guard !row.isFolder, row.id.hasPrefix("pin:") || row.id.hasPrefix("spotlight:"),
              let path = path(row) else { return nil }
        var match: SearchItem?
        for (grant, root) in roots {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            guard path.hasPrefix(prefix) else { continue }
            let relative = path.dropFirst(prefix.count)
            guard !relative.isEmpty, let file = index.item(withID: "file:\(grant):\(relative)"),
                  FolderCatalog.cachedLocation(file) != nil, file.title == row.title,
                  !file.isFolder, file.desktopDrive != true else { continue }
            guard match == nil else { return nil }
            match = file
        }
        return match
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
        var seen = Set<String>()
        return rows.filter { row in
            guard let location = FolderCatalog.cachedLocation(row) else { return false }
            return grants.contains(location.grant) && seen.insert(row.id).inserted
        }
    }

    func replace(with rows: [SearchItem], revision: Int) throws {
        guard revision >= generation else { return }
        generation = revision
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        let file = directory.appendingPathComponent(name)
        let titles = rows.filter { FolderCatalog.cachedLocation($0) != nil }
        guard !titles.isEmpty else {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(titles)
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
}
