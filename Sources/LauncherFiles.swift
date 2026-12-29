import Foundation

/// A Quick Look file normally disappears on dismissal. Handle an interrupted
/// preview at next launch. Never traverse a link or delete unfamiliar files.
enum PreviewFiles {
    private static let prefix = "keyline-preview-"

    static func create(in root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let folder = root.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    static func cleanInterrupted(before launch: Date, in root: URL = FileManager.default.temporaryDirectory) {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix(prefix) {
            guard let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                  name == prefix + id.uuidString else { continue }
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard let info = try? files.attributesOfItem(atPath: folder.path),
                  info[.type] as? FileAttributeType == .typeDirectory,
                  let modified = info[.modificationDate] as? Date, modified < launch,
                  let children = try? files.contentsOfDirectory(atPath: folder.path),
                  children.count <= 1 else { continue }
            if let filename = children.first {
                let path = folder.appendingPathComponent(filename)
                guard path.pathExtension == "txt",
                      let child = try? files.attributesOfItem(atPath: path.path),
                      child[.type] as? FileAttributeType == .typeRegular else { continue }
                try? files.removeItem(at: path)
            }
            _ = folder.withUnsafeFileSystemRepresentation { path in path.map { rmdir($0) } }
        }
    }
}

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
        return rows.removingDuplicates(retaining: id, by: path)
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
