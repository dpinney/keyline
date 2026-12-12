import Foundation
#if canImport(FileProvider)
import FileProvider
#endif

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

    static let scanLimit = 25_000

    struct Scan: Sendable {
        var entries: [Entry] = []
        var truncated = false
        var partial = false
        var unavailable = UnavailablePaths()
    }

    // A file metadata error only covers that item. An enumeration failure can
    // cover a whole subtree, provided the scan didn't see children inside it.
    struct UnavailablePaths: Sendable {
        private var items = Set<String>()
        private var subtrees = Set<String>()

        static var entireGrant: Self { Self(subtrees: [""]) }
        var isEmpty: Bool { items.isEmpty && subtrees.isEmpty }

        mutating func record(_ path: String, subtree: Bool) {
            if subtree { subtrees.insert(path) }
            else { items.insert(path) }
        }

        mutating func excludeObservedParents(of path: String) {
            guard !subtrees.isEmpty else { return }
            if !path.isEmpty { subtrees.remove("") }
            for separator in path.indices where path[separator] == "/" {
                subtrees.remove(String(path[..<separator]))
            }
        }

        func contains(_ path: String) -> Bool {
            if items.contains(path) || subtrees.contains(path) || subtrees.contains("") { return true }
            guard !subtrees.isEmpty else { return false }
            for separator in path.indices where path[separator] == "/" {
                if subtrees.contains(String(path[..<separator])) { return true }
            }
            return false
        }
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

    static func merging(
        _ fresh: [SearchItem], cached: [SearchItem], unavailablePaths: [UUID: UnavailablePaths]
    ) -> [SearchItem] {
        guard !unavailablePaths.isEmpty, !cached.isEmpty else { return fresh }
        var seen = Set(fresh.map(\.id))
        var counts: [UUID: Int] = [:]
        for row in fresh {
            if let (grant, path) = location(row.id), !path.isEmpty { counts[grant, default: 0] += 1 }
        }
        return fresh + cached.filter { row in
            guard row.source == .files, row.url == nil, row.keywords == nil,
                  let (grant, path) = location(row.id), unavailablePaths[grant]?.contains(path) == true,
                  path.isEmpty || counts[grant, default: 0] < scanLimit,
                  seen.insert(row.id).inserted else { return false }
            if !path.isEmpty { counts[grant, default: 0] += 1 }
            return true
        }
    }

    // Unknown, deleted and access-denied items must disappear from the index.
    // Only unwrap generic read and sync failures to find an underlying outage.
    static func isTransient(_ error: Error) -> Bool {
        var failure = error as NSError
        for _ in 0..<5 {
            #if canImport(FileProvider)
            if failure.domain == NSFileProviderErrorDomain {
                if failure.code == NSFileProviderError.Code.serverUnreachable.rawValue { return true }
                if #available(iOS 17.1, macOS 14.1, *),
                   failure.code == NSFileProviderError.Code.providerDomainTemporarilyUnavailable.rawValue {
                    return true
                }
                guard failure.code == NSFileProviderError.Code.cannotSynchronize.rawValue,
                      let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
                failure = cause
                continue
            }
            #endif
            if failure.domain == NSURLErrorDomain {
                return [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                        NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet].contains(failure.code)
            }
            if failure.domain == NSPOSIXErrorDomain {
                return [ETIMEDOUT, ENETDOWN, ENETUNREACH, EHOSTUNREACH, ECONNRESET].contains(Int32(clamping: failure.code))
            }
            guard failure.domain == NSCocoaErrorDomain, failure.code == CocoaError.Code.fileReadUnknown.rawValue,
                  let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
            failure = cause
        }
        return false
    }

    static func relativePath(at url: URL, in root: URL) -> String? {
        guard url.isFileURL, root.isFileURL else { return nil }
        let base = root.standardizedFileURL.pathComponents
        let path = url.standardizedFileURL.pathComponents
        guard path.starts(with: base) else { return nil }
        let components = path.dropFirst(base.count)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else { return nil }
        return components.joined(separator: "/")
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
    static func enumerate(in root: URL, directoriesOnly: Bool = false, limit: Int = scanLimit) throws -> Scan {
        try Task.checkCancellation()
        var failures: [(path: String, offline: Bool, subtree: Bool)] = []
        var rootFailure: Error?
        var unidentifiedFailure = false
        func failed(_ file: URL, _ error: Error, subtree: Bool) {
            if let path = relativePath(at: file, in: root) {
                let offline = isTransient(error)
                if path.isEmpty && !offline { rootFailure = error }
                failures.append((path, offline, subtree))
            } else {
                unidentifiedFailure = true
            }
        }
        guard let entries = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { file, error in
                failed(file, error, subtree: true)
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
                failed(file, error, subtree: false)
            }
        }
        try Task.checkCancellation()
        if let rootFailure { throw rootFailure }
        scan.partial = unidentifiedFailure || !failures.isEmpty
        guard scan.partial, !unidentifiedFailure else { return scan }
        var blocked = UnavailablePaths()
        for failure in failures where !failure.offline { blocked.record(failure.path, subtree: true) }
        for failure in failures where failure.offline && !blocked.contains(failure.path) {
            scan.unavailable.record(failure.path, subtree: failure.subtree)
        }
        for failure in failures { scan.unavailable.excludeObservedParents(of: failure.path) }
        for entry in scan.entries {
            if scan.unavailable.isEmpty { break }
            scan.unavailable.excludeObservedParents(of: entry.pathComponents.joined(separator: "/"))
        }
        return scan
    }
}
