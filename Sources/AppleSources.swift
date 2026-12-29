import Darwin
import EventKit
import Foundation

struct CalendarEventDetail: Identifiable, Sendable {
    let identity: CalendarOccurrence
    var id: String { identity.searchID }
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
    private var revision = 0
    private var details: [String: CalendarEventDetail] = [:]
    private(set) var hasWritableCalendar: Bool?

    var status: EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: .event)
    }

    func requestAccess() async throws -> Bool {
        if status == .fullAccess { return true }
        return try await reader.requestAccess()
    }

    func items() async -> [SearchItem] {
        revision += 1
        let request = revision
        guard status == .fullAccess else {
            details.removeAll()
            hasWritableCalendar = nil
            return []
        }

        let snapshot = await reader.snapshot()
        guard !Task.isCancelled, revision == request else { return [] }
        guard status == .fullAccess else {
            details.removeAll()
            hasWritableCalendar = nil
            return []
        }
        details = snapshot.details
        hasWritableCalendar = snapshot.writable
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

    func snapshot() -> (items: [SearchItem], details: [String: CalendarEventDetail], writable: Bool) {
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
        return (items, details, store.calendars(for: .event).contains(where: \.allowsContentModifications))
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

            return CalendarEventDetail(
                identity: CalendarOccurrence(eventID: identifier, itemID: event.calendarItemIdentifier,
                                             occurrence: event.occurrenceDate),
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

    // A provider may have a perfectly good filename and file size but no local
    // bytes. SF_DATALESS also covers Files providers that aren't iCloud Drive.
    static func hasLocalData(_ url: URL) -> Bool {
        var info = stat()
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path, lstat(path, &info) == 0 else { return false }
            return info.st_flags & UInt32(SF_DATALESS) == 0
        }
    }

    func contains(_ url: URL) -> Bool {
        let root = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if fileURL.standardizedFileURL == rootURL.standardizedFileURL { return path == root }
        return path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static let accessQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Keyline.FileAccess"
        queue.qualityOfService = .userInitiated
        return queue
    }()

    // Keep registration and cancellation on one actor. Cancellation can
    // arrive between checking the task and submitting the provider request.
    private actor FileRead {
        private let coordinator = NSFileCoordinator()

        func cancel() { coordinator.cancel() }

        func read(_ file: AppleFolderFile) async throws -> URL {
            try Task.checkCancellation()
            let intent = NSFileAccessIntent.readingIntent(with: file.fileURL, options: .withoutChanges)
            return try await withCheckedThrowingContinuation { continuation in
                coordinator.coordinate(with: [intent], queue: AppleFolderFile.accessQueue) { error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    let url = intent.url
                    guard file.contains(url) else {
                        continuation.resume(throwing: FolderAccessError.outsideGrant)
                        return
                    }
                    guard FileManager.default.isReadableFile(atPath: url.path) else {
                        continuation.resume(throwing: FolderAccessError.unavailable(
                            "Can’t read “\(url.lastPathComponent)”. Download it in Files and try again."
                        ))
                        return
                    }
                    continuation.resume(returning: url)
                }
            }
        }
    }

    // Call only from an explicit open or preview. A coordinated read waits for
    // Files to fetch the selected document without blocking the UI or a scan.
    func preparedForAccess() async throws -> AppleFolderFile {
        try Task.checkCancellation()
        let scoped = rootURL.startAccessingSecurityScopedResource()
        defer { if scoped { rootURL.stopAccessingSecurityScopedResource() } }
        guard contains(fileURL) else { throw FolderAccessError.outsideGrant }
        let values = try fileURL.resourceValues(forKeys: FolderCatalog.resourceKeys)
        guard FolderCatalog.isSearchable(fileURL, metadata: values) else {
            throw FolderAccessError.unavailable("This item is no longer available. Refresh Files and try again.")
        }
        if values.isDirectory == true && values.isPackage != true { return self }
        let request = FileRead()
        let deadline = Task {
            try await Task.sleep(for: .seconds(45))
            await request.cancel()
        }
        defer { deadline.cancel() }
        do {
            let ready: URL = try await withTaskCancellationHandler {
                try await request.read(self)
            } onCancel: {
                Task { await request.cancel() }
            }
            try Task.checkCancellation()
            return AppleFolderFile(rootURL: rootURL, fileURL: ready)
        } catch {
            try Task.checkCancellation()
            if (error as NSError).code == NSUserCancelledError {
                throw FolderAccessError.unavailable("Waiting for “\(fileURL.lastPathComponent)” timed out. Check your connection and retry.")
            }
            throw error
        }
    }
}

actor AppleFolderSource {
    private struct FolderBookmark: Codable, Sendable {
        let id: UUID
        var path: String
        var name: String
        var bookmark: Data
        // Missing in existing bookmarks, which were granted for search and browsing.
        var allowsWrites: Bool?
    }

    private typealias FolderEntry = FolderCatalog.Entry
    private static let storageKey = "keyline.appleFolders.bookmarks.v1"
    private static let resourceKeys = FolderCatalog.resourceKeys
    private var bookmarks: [FolderBookmark]?
    private var activeScan: Task<FolderCatalog.Scan, Error>?
    private var scanRevision: UInt64 = 0
    private(set) var scanWarning: String?
    #if os(macOS)
    private(set) var localDriveCount = 0
    #endif
    // Retain the resolved bookmark URLs so presenters use the original
    // security scopes. Never watch a path reconstructed from the cache.
    private(set) var observedFolders: [UUID: URL] = [:]
    private(set) var unavailablePaths: [UUID: FolderCatalog.UnavailablePaths] = [:]

    private func invalidateScan() {
        scanRevision &+= 1
        activeScan?.cancel()
        activeScan = nil
    }

    typealias Roots = (rows: [SearchItem], paths: [UUID: String])

    func rootSnapshot() -> Roots {
        let folders = savedFolders()
        return (folders.map { rootItem(for: $0) },
                Dictionary(folders.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first }))
    }

    @discardableResult
    func add(_ url: URL, writable: Bool = false) throws -> Roots {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw FolderAccessError.expectedDirectory
        }
        let path = url.standardizedFileURL.path
        var folders = savedFolders()
        let existing = folders.firstIndex { $0.path == path } ?? folders.firstIndex {
            // A provider may have remounted a saved grant at a new URL.
            guard let resolved = try? resolveBookmark($0.bookmark) else { return false }
            return resolved.url.standardizedFileURL.path == path
        }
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
        invalidateScan()
        return rootSnapshot()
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
        guard !writableIDs.isEmpty else { return [] }
        return candidates.filter { item in
            guard item.source == .files, item.icon == "folder",
                  let (id, _) = FolderCatalog.location(item.id) else { return false }
            return writableIDs.contains(id)
        }
    }

    func remove(_ grant: UUID) throws {
        try save(savedFolders().filter { $0.id != grant })
        invalidateScan()
        observedFolders.removeValue(forKey: grant)
        unavailablePaths.removeValue(forKey: grant)
        scanWarning = nil
    }

    func removeAll() {
        invalidateScan()
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
        bookmarks = []
        observedFolders.removeAll()
        unavailablePaths.removeAll()
        scanWarning = nil
    }

    func scan(platformExtras: Bool = false) async throws -> [SearchItem] {
        invalidateScan()
        let revision = scanRevision
        defer { if revision == scanRevision { activeScan = nil } }
        var folders = savedFolders()
        var items: [SearchItem] = []
        var seenPaths: Set<String> = []
        #if os(macOS)
        var coveredRoots = Set<String>()
        var driveCount = 0
        var skippedBroadGrant = false
        #endif
        var failedFolders: [String] = []
        var boundedFolders: [String] = []
        var partialFolders: [String] = []
        var staleFolders: [String] = []
        var watching: [UUID: URL] = [:]
        var unavailable: [UUID: FolderCatalog.UnavailablePaths] = [:]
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
                let currentPath = root.standardizedFileURL.path
                if stale || folders[index].path != currentPath {
                    do {
                        folders[index].bookmark = try makeBookmark(for: root, writable: folders[index].allowsWrites == true)
                        refreshedBookmark = true
                    } catch {
                        // An old bookmark can still be usable for this session.
                        staleFolders.append(folders[index].name)
                    }
                }
                if folders[index].path != currentPath {
                    folders[index].path = currentPath
                    folders[index].name = root.lastPathComponent
                    refreshedBookmark = true
                }

                // Keep the actor free for browsing, opens and revocation while
                // the provider enumerates a large tree in the background.
                #if os(macOS)
                if !platformExtras && !FolderCatalog.supportsSharedScan(in: root, home: FolderCatalog.accountHome) {
                    // A previous broad grant was for provider discovery only.
                    // Disabling discovery must never expand the indexed scope.
                    skippedBroadGrant = true
                    if seenPaths.insert(currentPath).inserted { items.append(rootItem(for: folders[index])) }
                    continue
                }
                let work = Task.detached(priority: .utility) { [coveredRoots] in
                    guard platformExtras else { return try Self.readFolder(root, limit: FolderCatalog.scanLimit) }
                    return try FolderCatalog.macScan(in: root, home: FolderCatalog.accountHome,
                                              excluding: coveredRoots, read: Self.readFolder)
                }
                #else
                let work = Task.detached(priority: .utility) {
                    try Self.readFolder(root, limit: FolderCatalog.scanLimit)
                }
                #endif
                activeScan = work
                let scan = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard revision == scanRevision else { throw CancellationError() }
                #if os(macOS)
                // A discovery grant may be an entire home folder or disk.
                // Never monitor unrelated activity across such a grant.
                if FolderCatalog.supportsSharedScan(in: root, home: FolderCatalog.accountHome) {
                    watching[folders[index].id] = root
                }
                #else
                watching[folders[index].id] = root
                #endif
                if scan.truncated { boundedFolders.append(folders[index].name) }
                if scan.partial { partialFolders.append(folders[index].name) }
                if !scan.unavailable.isEmpty { unavailable[folders[index].id] = scan.unavailable }
                #if os(macOS)
                coveredRoots.formUnion(scan.coveredRoots)
                #endif
                if seenPaths.insert(currentPath).inserted { items.append(rootItem(for: folders[index])) }
                for file in scan.entries {
                    try Task.checkCancellation()
                    guard seenPaths.insert(file.path).inserted else { continue }
                    #if os(macOS)
                    if file.desktopDrive { driveCount += 1 }
                    #endif
                    items.append(item(for: file, in: folders[index]))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard revision == scanRevision else { throw CancellationError() }
                failedFolders.append(folders[index].name)
                if FolderCatalog.isTransient(error) { unavailable[folders[index].id] = .entireGrant }
            }
        }

        try Task.checkCancellation()
        if refreshedBookmark { try save(folders) }
        observedFolders = watching
        unavailablePaths = unavailable
        #if os(macOS)
        localDriveCount = driveCount
        #endif
        var warnings: [String] = []
        if !failedFolders.isEmpty {
            warnings.append("Couldn’t scan \(failedFolders.joined(separator: ", ")). Check your connection or add the folder again.")
        }
        if !staleFolders.isEmpty {
            warnings.append("Add \(staleFolders.joined(separator: ", ")) again to renew access.")
        }
        if !partialFolders.isEmpty {
            warnings.append("Some items in \(partialFolders.joined(separator: ", ")) couldn’t be read.")
        }
        if !boundedFolders.isEmpty {
            warnings.append("Scan limit reached in \(boundedFolders.joined(separator: ", ")). Add a smaller folder for complete results.")
        }
        #if os(macOS)
        if skippedBroadGrant {
            warnings.append("Choose a specific folder to index its contents on both devices.")
        }
        if platformExtras && (!failedFolders.isEmpty || !partialFolders.isEmpty) {
            warnings.append("For missing Google Drive files, add My Drive or a specific shared folder from Finder.")
        }
        #endif
        scanWarning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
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
        guard let entry = try FolderCatalog.entry(at: resolved.fileURL, components: components) else {
            throw FolderAccessError.unavailable("This item is no longer available.")
        }
        return item(for: entry, in: folder)
    }

    // A folder grant may have been added after this abbreviation was learned.
    // Check access through the grant, retaining the original learned ID for ranking.
    func learnedSpotlightItem(at url: URL) -> SearchItem? {
        guard url.isFileURL else { return nil }
        let candidate = SpotlightFileSearch.item(for: url, isFolder: false)
        if let match = matchSpotlightItems([candidate]).first, match.id != candidate.id {
            guard let current = try? itemAtFileID(match.id) else { return nil }
            return SpotlightFileSearch.item(for: url, isFolder: current.isFolder)
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else { return nil }
        return SpotlightFileSearch.item(for: url, isFolder: directory.boolValue)
    }

    // Activate saved grants before starting the system query. Restore them
    // off the main actor, without prompting or mounting a disconnected volume.
    private func spotlightRoots(_ scope: SpotlightScope) -> [(FolderBookmark, URL)] {
        var roots: [(FolderBookmark, URL)] = []
        for folder in savedFolders() {
            if Task.isCancelled { break }
            var stale = false
            guard let root = try? URL(resolvingBookmarkData: folder.bookmark,
                options: [.withSecurityScope, .withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale),
                  scope.overlaps(root) else { continue }
            roots.append((folder, root))
        }
        return roots
    }

    func spotlightResults(_ search: SpotlightFileSearch, query: String,
                          scope: SpotlightScope) async throws -> SpotlightFileSearch.Result {
        try Task.checkCancellation()
        guard scope != .off else { return .init(items: [], partial: false) }
        let roots = spotlightRoots(scope)
        let active = roots.map { $0.1 }.filter { $0.startAccessingSecurityScopedResource() }
        defer { for root in active { root.stopAccessingSecurityScopedResource() } }
        let result = try await search.search(query, scope: scope)
        try Task.checkCancellation()
        return .init(items: matchSpotlightItems(result.items, roots: roots), partial: result.partial)
    }

    func matchSpotlightItems(_ items: [SearchItem]) -> [SearchItem] {
        guard !items.isEmpty else { return items }
        let roots = spotlightRoots(.computer)
        let active = roots.map { $0.1 }.filter { $0.startAccessingSecurityScopedResource() }
        defer { for root in active { root.stopAccessingSecurityScopedResource() } }
        return matchSpotlightItems(items, roots: roots)
    }

    private func matchSpotlightItems(_ items: [SearchItem], roots: [(FolderBookmark, URL)]) -> [SearchItem] {
        guard !items.isEmpty else { return items }
        var matched = items
        var mappedIndices: Set<Int> = []
        for (folder, root) in roots {
            if Task.isCancelled { break }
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
                    guard let entry = try? FolderCatalog.entry(at: file, components: parents + [file.lastPathComponent]) else { return nil }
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

    // Only explicit writable grants can be sources. Move a regular file
    // on one volume with no replacement or copy-and-delete fallback.
    func moveFile(_ id: String, into folderID: String) throws -> URL {
        let (path, grant) = try findLocation(id)
        let (target, destinationGrant) = try findLocation(folderID)
        guard !path.isEmpty, grant.allowsWrites == true, destinationGrant.allowsWrites == true
        else { throw FolderAccessError.outsideGrant }
        let source = try resolve(path, in: grant)
        let destination = try resolve(target, in: destinationGrant)
        let a = source.rootURL.startAccessingSecurityScopedResource()
        let b = destination.rootURL.startAccessingSecurityScopedResource()
        defer {
            if a { source.rootURL.stopAccessingSecurityScopedResource() }
            if b { destination.rootURL.stopAccessingSecurityScopedResource() }
        }
        try validateCopy(from: source.fileURL, into: destination.fileURL)
        let targetURL = destination.fileURL.appendingPathComponent(source.fileURL.lastPathComponent)
        let coordinator = NSFileCoordinator()
        var error: NSError?
        var result: Result<URL, Error>?
        coordinator.coordinate(writingItemAt: source.fileURL, options: .forMoving,
                               writingItemAt: targetURL, options: [], error: &error) { from, to in
            result = Result {
                try Task.checkCancellation()
                let values = try from.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .volumeURLKey])
                let parent = to.deletingLastPathComponent()
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      canonicalPath(from).hasPrefix(pathPrefix(canonicalPath(source.rootURL))),
                      canonicalPath(parent) == canonicalPath(destination.fileURL),
                      let volume = values.volume, volume == (try parent.resourceValues(forKeys: [.volumeURLKey])).volume,
                      !FileManager.default.fileExists(atPath: to.path) else {
                    throw FolderAccessError.unavailable("Choose an empty destination on the same volume, or use Copy here.")
                }
                coordinator.item(at: from, willMoveTo: to)
                try FileManager.default.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
                return to
            }
        }
        if let error { throw error }
        guard let result else { throw FolderAccessError.outsideGrant }
        return try result.get()
    }

    func copy(_ source: AppleFolderFile, to destinationID: String) throws -> URL {
        let (relativePath, folder) = try findLocation(destinationID)
        guard folder.allowsWrites == true else {
            throw FolderAccessError.unavailable("Choose Add a writable folder to allow copies and moves.")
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

    private func findLocation(_ id: String) throws -> (relativePath: String, folder: FolderBookmark) {
        guard let (folderID, relativePath) = FolderCatalog.location(id),
              let folder = savedFolders().first(where: { $0.id == folderID }) else {
            throw FolderAccessError.unavailable("This item is no longer in a selected folder.")
        }
        return (relativePath, folder)
    }

    private func resolve(_ relativePath: String, in folder: FolderBookmark) throws -> AppleFolderFile {
        try Task.checkCancellation()
        guard let (root, _) = try? resolveBookmark(folder.bookmark) else {
            throw FolderAccessError.unavailable("Add “\(folder.name)” again in Settings to restore access.")
        }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }

        let file = relativePath.isEmpty ? root : root.appendingPathComponent(relativePath)
        let rootPath = canonicalPath(root)
        let filePath = canonicalPath(file)
        guard filePath.hasPrefix(pathPrefix(rootPath)) || (filePath == rootPath && relativePath.isEmpty) else {
            throw FolderAccessError.outsideGrant
        }
        let metadata = try file.resourceValues(forKeys: Self.resourceKeys)
        guard FolderCatalog.isSearchable(file, metadata: metadata) else {
            throw FolderAccessError.unavailable("This item is no longer available. Refresh Files and try again.")
        }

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
        file.item(grant: folder.id, rootName: folder.name)
    }

    private static func readFolder(_ root: URL, limit: Int) throws -> FolderCatalog.Scan {
        try Task.checkCancellation()
        var coordinationError: NSError?
        var result: Result<FolderCatalog.Scan, Error>?
        NSFileCoordinator().coordinate(
            readingItemAt: root,
            options: [.immediatelyAvailableMetadataOnly, .withoutChanges],
            error: &coordinationError
        ) { coordinatedRoot in
            result = Result { try FolderCatalog.enumerate(in: coordinatedRoot, limit: limit) }
        }
        try Task.checkCancellation()
        if let coordinationError { throw coordinationError }
        guard let result else {
            throw FolderAccessError.unavailable("This folder is no longer available.")
        }
        return try result.get()
    }

    private func savedFolders() -> [FolderBookmark] {
        if let bookmarks { return bookmarks }
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey) else { return [] }
        let loaded = (try? JSONDecoder().decode([FolderBookmark].self, from: data)) ?? []
        bookmarks = loaded
        return loaded
    }

    private func save(_ folders: [FolderBookmark]) throws {
        let data = try JSONEncoder().encode(folders)
        UserDefaults.standard.set(data, forKey: Self.storageKey)
        bookmarks = folders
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
    case outsideGrant
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .expectedDirectory:
            "Choose a folder to search."
        case .outsideGrant:
            "This item moved outside its selected folder."
        case .unavailable(let message):
            message
        }
    }
}
