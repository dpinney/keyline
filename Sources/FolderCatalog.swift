import Foundation
#if os(macOS)
import Darwin
#endif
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
        var desktopDrive = false

        func item(grant: UUID, rootName: String) -> SearchItem {
            var parents = [rootName] + pathComponents.dropLast()
            #if os(macOS)
            if desktopDrive, let start = parents.firstIndex(where: FolderCatalog.isDriveAccount) {
                parents.removeFirst(start)
            }
            #endif
            return SearchItem(
                id: "file:\(grant.uuidString):\(pathComponents.joined(separator: "/"))",
                title: pathComponents.last ?? rootName,
                detail: parents.joined(separator: " / "),
                url: nil, source: .files, icon: isFolder ? "folder" : "doc",
                desktopDrive: desktopDrive ? true : nil
            )
        }
    }

    static let scanLimit = 25_000

    struct Scan: Sendable {
        var entries: [Entry] = []
        var truncated = false
        var partial = false
        var unavailable = UnavailablePaths()
        #if os(macOS)
        var coveredRoots: Set<String> = []
        #endif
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

        mutating func include(_ other: Self, under prefix: String) {
            func path(_ suffix: String) -> String {
                if prefix.isEmpty { return suffix }
                return suffix.isEmpty ? prefix : prefix + "/" + suffix
            }
            for item in other.items { items.insert(path(item)) }
            for subtree in other.subtrees { subtrees.insert(path(subtree)) }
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

    // Only grant-relative file titles belong in the offline cache.
    static func cachedLocation(_ item: SearchItem) -> (grant: UUID, relativePath: String)? {
        guard item.source == .files, item.url == nil, item.keywords == nil,
              item.mailRowID == nil, item.mailMessageURL == nil else { return nil }
        return location(item.id)
    }

    static func merging(
        _ fresh: [SearchItem], cached: [SearchItem], unavailablePaths: [UUID: UnavailablePaths],
        limit: Int = scanLimit
    ) -> [SearchItem] {
        guard !unavailablePaths.isEmpty, !cached.isEmpty else { return fresh }
        var seen = Set(fresh.map(\.id))
        var counts: [UUID: Int] = [:]
        for row in fresh {
            if let (grant, path) = location(row.id), !path.isEmpty { counts[grant, default: 0] += 1 }
        }
        return fresh + cached.filter { row in
            guard let (grant, path) = cachedLocation(row), unavailablePaths[grant]?.contains(path) == true,
                  path.isEmpty || counts[grant, default: 0] < limit,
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

#if os(macOS)
extension FolderCatalog {
    static let macScanLimit = 100_000

    // A sandboxed app's homeDirectoryForCurrentUser points into its container.
    // Get the account's actual home for path comparison only. All enumeration
    // is rooted at a user-selected URL with an active security-scoped bookmark.
    static let accountHome: URL = {
        var record = passwd()
        var match: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        let path: String? = buffer.withUnsafeMutableBufferPointer { bytes in
            guard getpwuid_r(getuid(), &record, bytes.baseAddress!, bytes.count, &match) == 0,
                  match != nil, let home = record.pw_dir else { return nil }
            return String(cString: home)
        }
        return URL(fileURLWithPath: path ?? "/Users/" + NSUserName(), isDirectory: true)
    }()

    private static func isDriveAccount(_ name: String) -> Bool {
        let key = name.lowercased().replacingOccurrences(of: " ", with: "")
        return key == "googledrive" || key.hasPrefix("googledrive-")
    }

    // Spotlight covers ordinary files on broad grants. Jump straight to the
    // provider directory, including when Finder hides the Library ancestor.
    // Never walk the whole startup disk, the Users tree or the home directory.
    static func supportsSharedScan(in root: URL, home: URL) -> Bool {
        let parts = root.standardizedFileURL.pathComponents
        let storage = home.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        return parts.count > 2 && !(parts.count == 3 && parts[1] == "Users")
            && relativePath(at: storage, in: root) == nil
    }

    static func macTargets(in root: URL, home: URL) throws -> [URL] {
        let manager = FileManager.default
        let storage = home.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        guard let relative = relativePath(at: storage, in: root) else {
            let parts = root.standardizedFileURL.pathComponents
            guard parts.count > 2, !(parts.count == 3 && parts[1] == "Users") else { return [] }
            return [root]
        }
        let directory = relative.isEmpty ? root : root.appendingPathComponent(relative, isDirectory: true)
        let canonical = root.resolvingSymlinksInPath()
        let expected = relative.isEmpty ? canonical : canonical.appendingPathComponent(relative, isDirectory: true)
        guard directory.resolvingSymlinksInPath().standardizedFileURL.path == expected.standardizedFileURL.path
        else { throw CocoaError(.fileReadNoPermission) }
        let entries: [URL]
        do {
            entries = try manager.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        return try entries.compactMap { url -> URL? in
            let name = url.lastPathComponent
            // A direct CloudStorage grant also covers its other provider folders.
            guard isDriveAccount(name) || (relative.isEmpty && !name.hasPrefix(".")) else { return nil }
            let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { return nil }
            // Directory enumeration can rewrite a parent (/var to /private/var).
            // Keep the spelling and security scope of the original grant.
            return directory.appendingPathComponent(name, isDirectory: true)
        }.sorted { $0.path < $1.path }
    }

    static func macScan(
        in root: URL, home: URL, excluding covered: Set<String>,
        read: (URL, Int) throws -> Scan
    ) throws -> Scan {
        try Task.checkCancellation()
        var result = Scan()
        let targets = try macTargets(in: root, home: home)
        for target in targets {
            try Task.checkCancellation()
            let key = target.standardizedFileURL.path
            guard !covered.contains(where: { key == $0 || key.hasPrefix($0 + "/") }),
                  let relative = relativePath(at: target, in: root) else { continue }
            let prefix = relative.split(separator: "/").map(String.init)
            let drive = target.pathComponents.contains(where: isDriveAccount)
            do {
                let scan = try read(target, drive ? macScanLimit : scanLimit)
                try Task.checkCancellation()
                if !scan.partial && !scan.truncated { result.coveredRoots.insert(key) }
                if prefix.isEmpty {
                    result.entries = scan.entries
                    if drive {
                        for index in result.entries.indices { result.entries[index].desktopDrive = true }
                    }
                    result.truncated = scan.truncated
                    result.partial = scan.partial
                    result.unavailable = scan.unavailable
                    return result
                }
                result.entries.append(Entry(path: key, pathComponents: prefix, isFolder: true, desktopDrive: drive))
                for file in scan.entries {
                    try Task.checkCancellation()
                    result.entries.append(Entry(path: file.path, pathComponents: prefix + file.pathComponents,
                                                isFolder: file.isFolder, desktopDrive: drive))
                }
                result.truncated = result.truncated || scan.truncated
                result.partial = result.partial || scan.partial
                result.unavailable.include(scan.unavailable, under: relative)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // One offline account must not suppress the other accounts.
                if prefix.isEmpty { throw error }
                result.partial = true
                if isTransient(error) { result.unavailable.record(relative, subtree: true) }
            }
        }
        return result
    }
}
#endif
