import EventKit
import Foundation

struct CalendarEventDetail: Identifiable, Sendable {
    let id: String
    let title: String
    let calendar: String
    let start: Date
    let end: Date
    let isAllDay: Bool
    let location: String?
    let notes: String?
    let url: URL?
}

@MainActor
final class AppleCalendarSource {
    private let reader = CalendarEventReader()
    private var details: [String: CalendarEventDetail] = [:]

    var status: EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: .event)
    }

    func requestAccess() async throws -> Bool {
        if status == .fullAccess { return true }
        return try await reader.requestAccess()
    }

    func items() async -> [SearchItem] {
        guard status == .fullAccess else {
            details.removeAll()
            return []
        }

        let snapshot = await reader.snapshot()
        guard !Task.isCancelled else { return [] }
        guard status == .fullAccess else {
            details.removeAll()
            return []
        }
        details = snapshot.details
        return snapshot.items
    }

    func detail(for id: String) -> CalendarEventDetail? {
        guard status == .fullAccess else { return nil }
        return details[id]
    }
}

private actor CalendarEventReader {
    private lazy var store = EKEventStore()

    func requestAccess() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            store.requestFullAccessToEvents { granted, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func snapshot() -> (items: [SearchItem], details: [String: CalendarEventDetail]) {
        let events = events(around: .now)
        let details = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let items = details.values.map { event in
            let date = event.start.formatted(
                date: .abbreviated,
                time: event.isAllDay ? .omitted : .shortened
            )
            return SearchItem(
                id: event.id,
                title: event.title,
                detail: "\(event.calendar) · \(date)",
                url: nil,
                source: .calendar,
                icon: "calendar",
                keywords: [
                    event.calendar, date, event.location,
                    event.notes.map { String($0.prefix(16_000)) }, event.url?.absoluteString
                ].compactMap { $0 }
            )
        }
        return (items, details)
    }

    private func events(around now: Date) -> [CalendarEventDetail] {
        let calendar = Calendar.current
        guard let start = calendar.date(byAdding: .day, value: -90, to: now),
              let end = calendar.date(byAdding: .year, value: 1, to: now)
        else { return [] }

        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).compactMap { event in
            guard let identifier = event.eventIdentifier,
                  let start = event.startDate,
                  let end = event.endDate,
                  event.status != .canceled
            else { return nil }

            // EventKit can return the same identifier for multiple occurrences of a series.
            let id = if let occurrence = event.occurrenceDate {
                "calendar:\(identifier):\(occurrence.timeIntervalSinceReferenceDate)"
            } else {
                "calendar:\(identifier)"
            }
            return CalendarEventDetail(
                id: id,
                title: event.title ?? "Untitled event",
                calendar: event.calendar?.title ?? "Calendar",
                start: start,
                end: end,
                isAllDay: event.isAllDay,
                location: event.location,
                notes: event.notes,
                url: event.url
            )
        }
    }
}

struct AppleFolderFile: Sendable {
    let rootURL: URL
    let fileURL: URL
}

actor AppleFolderSource {
    private struct FolderBookmark: Codable {
        let id: UUID
        var path: String
        var name: String
        var bookmark: Data
        // Missing in existing bookmarks, which were granted for search and browsing.
        var allowsWrites: Bool?
    }

    private struct FolderEntry {
        let path: String
        let pathComponents: [String]
        let isFolder: Bool
    }

    private static let storageKey = "keyline.appleFolders.bookmarks.v1"
    private static let scanLimit = 25_000
    private static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .isRegularFileKey, .isSymbolicLinkKey
    ]

    private(set) var scanWarning: String?

    func add(_ url: URL, writable: Bool = false) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw FolderAccessError.expectedDirectory
        }
        let path = url.standardizedFileURL.path
        var folders = savedFolders()
        let existing = folders.firstIndex { $0.path == path }
        let allowsWrites = writable || existing.flatMap { folders[$0].allowsWrites } == true
        let folder = FolderBookmark(
            id: existing.map { folders[$0].id } ?? UUID(),
            path: path,
            name: url.lastPathComponent,
            bookmark: try makeBookmark(for: url, writable: allowsWrites),
            allowsWrites: allowsWrites
        )
        if let existing {
            folders[existing] = folder
        } else {
            folders.append(folder)
        }
        try save(folders)
    }

    func folderNames() -> [String] {
        savedFolders().map(\.name)
    }

    func roots(writableOnly: Bool = false) -> [SearchItem] {
        savedFolders().compactMap { folder in
            guard !writableOnly || folder.allowsWrites == true else { return nil }
            return rootItem(for: folder)
        }
    }

    func canCopy(to folderID: String) -> Bool {
        (try? findLocation(folderID).folder.allowsWrites) == true
    }

    func writableFolders(_ candidates: [SearchItem]) -> [SearchItem] {
        let writableIDs = Set(savedFolders().filter { $0.allowsWrites == true }.map(\.id))
        return candidates.filter { item in
            guard item.source == .files, item.icon == "folder",
                  let (id, _) = splitItemID(item.id) else { return false }
            return writableIDs.contains(id)
        }
    }

    func removeAll() {
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
        scanWarning = nil
    }

    func scan(writableFoldersOnly: Bool = false) throws -> [SearchItem] {
        var folders = savedFolders()
        var items: [SearchItem] = []
        var seenPaths: Set<String> = []
        var failedFolders: [String] = []
        var boundedFolders: [String] = []
        var refreshedBookmark = false

        for index in folders.indices {
            try Task.checkCancellation()
            do {
                let (root, stale) = try resolveBookmark(folders[index].bookmark)
                let scoped = root.startAccessingSecurityScopedResource()
                defer { if scoped { root.stopAccessingSecurityScopedResource() } }

                guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    throw FolderAccessError.expectedDirectory
                }
                if stale {
                    folders[index].bookmark = try makeBookmark(for: root, writable: folders[index].allowsWrites == true)
                    refreshedBookmark = true
                }
                let currentPath = root.standardizedFileURL.path
                if folders[index].path != currentPath {
                    folders[index].path = currentPath
                    folders[index].name = root.lastPathComponent
                    refreshedBookmark = true
                }

                if writableFoldersOnly && folders[index].allowsWrites != true {
                    items.append(rootItem(for: folders[index]))
                    continue
                }

                let (files, truncated) = try readFolder(root, directoriesOnly: writableFoldersOnly)
                if truncated { boundedFolders.append(folders[index].name) }
                items.append(rootItem(for: folders[index]))

                for file in files {
                    guard seenPaths.insert(file.path).inserted else { continue }
                    items.append(item(for: file, in: folders[index]))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedFolders.append(folders[index].name)
            }
        }

        if refreshedBookmark { try save(folders) }
        try Task.checkCancellation()
        var warnings: [String] = []
        if !failedFolders.isEmpty {
            warnings.append("Couldn’t scan \(failedFolders.joined(separator: ", ")). Add the folder again if access changed.")
        }
        if !boundedFolders.isEmpty {
            warnings.append("Scan limit reached in \(boundedFolders.joined(separator: ", ")). Add a smaller folder for complete results.")
        }
        scanWarning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
        if !folders.isEmpty, failedFolders.count == folders.count {
            throw FolderAccessError.unavailable(scanWarning ?? "Couldn’t read the selected folders.")
        }
        return items
    }

    func resolve(_ id: String) throws -> AppleFolderFile {
        let (relativePath, folder) = try findLocation(id)
        return try resolve(relativePath, in: folder)
    }

    #if os(macOS)
    func itemAtFileID(_ id: String) throws -> SearchItem {
        let (relativePath, folder) = try findLocation(id)
        let resolved = try resolve(relativePath, in: folder)
        let scoped = resolved.rootURL.startAccessingSecurityScopedResource()
        defer { if scoped { resolved.rootURL.stopAccessingSecurityScopedResource() } }
        if relativePath.isEmpty { return rootItem(for: folder) }

        let components = relativePath.split(separator: "/").map(String.init)
        guard let entry = entry(at: resolved.fileURL, components: components) else {
            throw FolderAccessError.unavailable("This item is no longer available.")
        }
        return item(for: entry, in: folder)
    }

    func matchSpotlightItems(_ items: [SearchItem]) -> [SearchItem] {
        guard !items.isEmpty else { return items }
        var matched = items
        var mappedIndices: Set<Int> = []
        for folder in savedFolders() {
            if Task.isCancelled { break }
            guard let (root, _) = try? resolveBookmark(folder.bookmark) else { continue }
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            let rootPath = root.standardizedFileURL.path
            let rootPrefix = pathPrefix(rootPath)
            let canonicalRoot = canonicalPath(root)
            let canonicalPrefix = pathPrefix(canonicalRoot)

            for (index, item) in items.enumerated() where !mappedIndices.contains(index) {
                guard item.source == .files, let url = item.url, url.isFileURL else { continue }
                let path = url.standardizedFileURL.path
                let isRoot = path == rootPath
                guard isRoot || path.hasPrefix(rootPrefix) else { continue }
                let canonical = canonicalPath(url)
                guard isRoot ? canonical == canonicalRoot : canonical.hasPrefix(canonicalPrefix) else { continue }
                let relative = isRoot ? "" : String(path.dropFirst(rootPrefix.count))
                matched[index] = SearchItem(
                    id: "file:\(folder.id.uuidString):\(relative)", title: item.title, detail: item.detail,
                    url: url, source: item.source, icon: item.icon, keywords: item.keywords
                )
                mappedIndices.insert(index)
            }
        }
        return matched
    }

    func children(at url: URL) throws -> [SearchItem] {
        guard url.isFileURL else { throw FolderAccessError.expectedDirectory }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let rows = try readChildren(of: url, parents: []).map { child in
            SpotlightFileSearch.item(for: child.url, isFolder: child.entry.isFolder)
        }
        return matchSpotlightItems(rows)
    }
    #endif

    func children(of folderID: String) throws -> [SearchItem] {
        let (relativePath, folder) = try findLocation(folderID)
        let directory = try resolve(relativePath, in: folder)
        let scoped = directory.rootURL.startAccessingSecurityScopedResource()
        defer { if scoped { directory.rootURL.stopAccessingSecurityScopedResource() } }
        let parents = relativePath.split(separator: "/").map(String.init)
        return try readChildren(of: directory.fileURL, parents: parents).map { child in
            item(for: child.entry, in: folder)
        }
    }

    private func readChildren(of url: URL, parents: [String]) throws -> [(url: URL, entry: FolderEntry)] {
        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw FolderAccessError.expectedDirectory
        }
        var coordinationError: NSError?
        var result: Result<[(url: URL, entry: FolderEntry)], Error>?
        NSFileCoordinator().coordinate(
            readingItemAt: url,
            options: [.immediatelyAvailableMetadataOnly, .withoutChanges],
            error: &coordinationError
        ) { coordinated in
            result = Result {
                try FileManager.default.contentsOfDirectory(
                    at: coordinated, includingPropertiesForKeys: Array(Self.resourceKeys), options: .skipsHiddenFiles
                ).compactMap { file in
                    try Task.checkCancellation()
                    guard let entry = entry(at: file, components: parents + [file.lastPathComponent]) else { return nil }
                    return (file, entry)
                }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else {
            throw FolderAccessError.unavailable("This folder is no longer available.")
        }
        return try result.get()
    }

    func copy(_ source: AppleFolderFile, to destinationID: String) throws -> URL {
        let (relativePath, folder) = try findLocation(destinationID)
        guard folder.allowsWrites == true else {
            throw FolderAccessError.unavailable("Add this folder again as a copy destination to allow writing.")
        }
        let destination = try resolve(relativePath, in: folder)
        let sourceScoped = source.rootURL.startAccessingSecurityScopedResource()
        defer { if sourceScoped { source.rootURL.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        guard FileManager.default.isReadableFile(atPath: source.fileURL.path) else {
            throw FolderAccessError.unavailable("Add the source folder in Keyline Settings to allow copying this item.")
        }
        #endif
        let destinationScoped = destination.rootURL.startAccessingSecurityScopedResource()
        defer { if destinationScoped { destination.rootURL.stopAccessingSecurityScopedResource() } }
        try validateCopy(from: source.fileURL, into: destination.fileURL)

        var coordinationError: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(
            readingItemAt: source.fileURL, options: .withoutChanges,
            writingItemAt: destination.fileURL, options: [],
            error: &coordinationError
        ) { coordinatedSource, coordinatedDestination in
            result = Result {
                try validateCopy(from: coordinatedSource, into: coordinatedDestination)
                let manager = FileManager.default
                let finalURL = coordinatedDestination.appendingPathComponent(source.fileURL.lastPathComponent)
                guard !manager.fileExists(atPath: finalURL.path) else {
                    throw FolderAccessError.unavailable("“\(source.fileURL.lastPathComponent)” already exists in this folder.")
                }
                try Task.checkCancellation()
                let staging = coordinatedDestination.appendingPathComponent(".keyline-copy-\(UUID().uuidString)", isDirectory: true)
                try manager.createDirectory(at: staging, withIntermediateDirectories: false)
                defer { try? manager.removeItem(at: staging) }
                let staged = staging.appendingPathComponent("item")
                try manager.copyItem(at: coordinatedSource, to: staged)
                try Task.checkCancellation()
                // Foundation's move rejects an existing destination and both URLs are on the same volume.
                try manager.moveItem(at: staged, to: finalURL)
                return destination.fileURL.appendingPathComponent(source.fileURL.lastPathComponent)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else {
            throw FolderAccessError.unavailable("Couldn’t copy to this folder.")
        }
        return try result.get()
    }

    private func validateCopy(from source: URL, into destination: URL) throws {
        guard try destination.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw FolderAccessError.expectedDirectory
        }
        let sourcePath = canonicalPath(source)
        let destinationPath = canonicalPath(destination)
        guard destinationPath != sourcePath, !destinationPath.hasPrefix(pathPrefix(sourcePath)) else {
            throw FolderAccessError.unavailable("Choose a destination outside the folder you are copying.")
        }
    }

    private func splitItemID(_ id: String) -> (UUID, String)? {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "file", let folderID = UUID(uuidString: String(parts[1])) else { return nil }
        return (folderID, String(parts[2]))
    }

    private func findLocation(_ id: String) throws -> (relativePath: String, folder: FolderBookmark) {
        guard let (folderID, relativePath) = splitItemID(id),
              let folder = savedFolders().first(where: { $0.id == folderID }) else {
            throw FolderAccessError.unavailable("This item is no longer in a selected folder.")
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard relativePath.isEmpty || components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw FolderAccessError.unavailable("The item has an invalid path.")
        }
        return (relativePath, folder)
    }

    private func resolve(_ relativePath: String, in folder: FolderBookmark) throws -> AppleFolderFile {
        let (root, _) = try resolveBookmark(folder.bookmark)
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }

        let file = relativePath.isEmpty ? root : root.appendingPathComponent(relativePath)
        let rootPath = canonicalPath(root)
        let filePath = canonicalPath(file)
        guard filePath.hasPrefix(pathPrefix(rootPath)) || (filePath == rootPath && relativePath.isEmpty) else {
            throw FolderAccessError.unavailable("This item moved outside its selected folder.")
        }
        let metadata = try file.resourceValues(forKeys: Self.resourceKeys)
        guard metadata.isSymbolicLink != true,
              metadata.isRegularFile == true || metadata.isPackage == true || metadata.isDirectory == true
        else { throw FolderAccessError.unavailable("This item is no longer available.") }

        // The caller holds the root’s security scope while opening or previewing the file.
        return AppleFolderFile(rootURL: root, fileURL: file)
    }

    private func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func pathPrefix(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }

    private func rootItem(for folder: FolderBookmark) -> SearchItem {
        SearchItem(
            id: "file:\(folder.id.uuidString):", title: folder.name,
            detail: folder.allowsWrites == true ? "Granted folder · Copy destination" : "Granted folder",
            url: nil, source: .files, icon: "folder"
        )
    }

    private func item(for file: FolderEntry, in folder: FolderBookmark) -> SearchItem {
        SearchItem(
            id: "file:\(folder.id.uuidString):\(file.pathComponents.joined(separator: "/"))",
            title: file.pathComponents.last ?? file.path,
            detail: ([folder.name] + file.pathComponents.dropLast()).joined(separator: " / "),
            url: nil, source: .files, icon: file.isFolder ? "folder" : "doc"
        )
    }

    private func readFolder(_ root: URL, directoriesOnly: Bool) throws -> ([FolderEntry], Bool) {
        var coordinationError: NSError?
        var result: Result<([FolderEntry], Bool), Error>?
        NSFileCoordinator().coordinate(
            readingItemAt: root,
            options: [.immediatelyAvailableMetadataOnly, .withoutChanges],
            error: &coordinationError
        ) { coordinatedRoot in
            result = Result { try enumerateFiles(in: coordinatedRoot, directoriesOnly: directoriesOnly) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else {
            throw FolderAccessError.unavailable("This folder is no longer available.")
        }
        return try result.get()
    }

    private func enumerateFiles(in root: URL, directoriesOnly: Bool) throws -> ([FolderEntry], Bool) {
        guard let entries = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(Self.resourceKeys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { throw FolderAccessError.unavailable("Couldn’t enumerate the selected folder.") }

        let rootDepth = root.pathComponents.count
        var files: [FolderEntry] = []
        for (index, entry) in entries.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            if index >= Self.scanLimit { return (files, true) }
            guard let file = entry as? URL else { continue }
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            guard let fileEntry = self.entry(at: file, components: Array(file.pathComponents.dropFirst(rootDepth))),
                  !directoriesOnly || fileEntry.isFolder else { continue }
            files.append(fileEntry)
        }
        return (files, false)
    }

    private func entry(at url: URL, components: [String]) -> FolderEntry? {
        guard let metadata = try? url.resourceValues(forKeys: Self.resourceKeys),
              metadata.isSymbolicLink != true,
              metadata.isRegularFile == true || metadata.isPackage == true || metadata.isDirectory == true
        else { return nil }
        return FolderEntry(
            path: url.standardizedFileURL.path,
            pathComponents: components,
            isFolder: metadata.isDirectory == true && metadata.isPackage != true
        )
    }

    private func savedFolders() -> [FolderBookmark] {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey) else { return [] }
        return (try? JSONDecoder().decode([FolderBookmark].self, from: data)) ?? []
    }

    private func save(_ folders: [FolderBookmark]) throws {
        let data = try JSONEncoder().encode(folders)
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }

    private func makeBookmark(for url: URL, writable: Bool) throws -> Data {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = writable ? .withSecurityScope : [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func resolveBookmark(_ data: Data) throws -> (url: URL, stale: Bool) {
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: options, bookmarkDataIsStale: &stale)
        return (url, stale)
    }
}

private enum FolderAccessError: LocalizedError {
    case expectedDirectory
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .expectedDirectory:
            "Choose a folder to search."
        case .unavailable(let message):
            message
        }
    }
}
