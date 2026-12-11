import Foundation

// Grant-relative IDs survive a new bookmark, a moved root, and changes to the
// absolute mount point a Files provider chooses between launches.
enum FolderCatalog {
    struct Entry: Sendable {
        let path: String
        let pathComponents: [String]
        let isFolder: Bool

        func item(grant: UUID, rootName: String) -> SearchItem {
            SearchItem(
                id: "file:\(grant.uuidString):\(pathComponents.joined(separator: "/"))",
                title: pathComponents.last ?? rootName,
                detail: ([rootName] + pathComponents.dropLast()).joined(separator: " / "),
                url: nil, source: .files, icon: isFolder ? "folder" : "doc"
            )
        }
    }

    struct Scan: Sendable {
        var entries: [Entry] = []
        var truncated = false
        var partial = false
    }

    static func location(_ id: String) -> (grant: UUID, relativePath: String)? {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "file", let grant = UUID(uuidString: String(parts[1])) else { return nil }
        let path = parts[2]
        guard !path.utf8.contains(0), path.isEmpty || path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) })
        else { return nil }
        return (grant, String(path))
    }

    static func grantID(for item: SearchItem) -> UUID? {
        guard item.source == .files else { return nil }
        return location(item.id)?.grant
    }

    // Only carry over rows from grants whose provider could not be reached.
    // Successful empty scans represent deletions. Removed grants must stay gone.
    static func merging(_ fresh: [SearchItem], cached: [SearchItem], unavailable: Set<UUID>) -> [SearchItem] {
        guard !unavailable.isEmpty, !cached.isEmpty else { return fresh }
        var seen = Set(fresh.map(\.id))
        return fresh + cached.filter { row in
            guard let grant = grantID(for: row), unavailable.contains(grant), row.url == nil else { return false }
            return seen.insert(row.id).inserted
        }
    }

    static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .isRegularFileKey, .isSymbolicLinkKey
    ]

    static func isSearchable(_ url: URL, metadata: URLResourceValues) -> Bool {
        guard metadata.isSymbolicLink != true else { return false }
        if metadata.isDirectory == true || metadata.isRegularFile == true || metadata.isPackage == true { return true }
        #if canImport(Darwin)
        // Some providers have the title before they can supply a regular-file bit.
        let cloud = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        return cloud?.ubiquitousItemDownloadingStatus == .notDownloaded
        #else
        return false
        #endif
    }

    static func entry(at url: URL, components: [String]) throws -> Entry? {
        #if os(iOS)
        // URLs returned by a Files provider can themselves carry a scope.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        let metadata = try url.resourceValues(forKeys: resourceKeys)
        guard isSearchable(url, metadata: metadata) else { return nil }
        return Entry(
            path: url.standardizedFileURL.path,
            pathComponents: components,
            isFolder: metadata.isDirectory == true && metadata.isPackage != true
        )
    }

    // The caller holds the root's security scope and coordinates metadata access.
    // Do not open files or request thumbnails during a title scan.
    static func enumerate(in root: URL, directoriesOnly: Bool = false, limit: Int = 25_000) throws -> Scan {
        try Task.checkCancellation()
        var firstFailure: Error?
        guard let entries = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in
                if firstFailure == nil { firstFailure = error }
                return !Task.isCancelled
            }
        ) else { throw CocoaError(.fileReadUnknown) }

        var scan = Scan()
        var visited = 0
        for case let file as URL in entries {
            try Task.checkCancellation()
            if visited >= limit {
                scan.truncated = true
                break
            }
            visited += 1
            do {
                // The enumerator can canonicalize an ancestor (e.g. /var
                // becomes /private/var). Its level is relative to the selected
                // folder and remains correct across aliases and provider mounts.
                let components = Array(file.pathComponents.suffix(entries.level))
                // DirectoryEnumerator never follows symbolic links. Calling
                // skipDescendants on a non-directory can skip the next real
                // directory's children, depending on enumeration order.
                guard !components.isEmpty, let value = try entry(at: file, components: components) else { continue }
                if !directoriesOnly || value.isFolder { scan.entries.append(value) }
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        try Task.checkCancellation()
        if let firstFailure {
            if visited == 0 || (!directoriesOnly && scan.entries.isEmpty) { throw firstFailure }
            scan.partial = true
        }
        return scan
    }
}
