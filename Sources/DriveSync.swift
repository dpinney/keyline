import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct DriveSnapshot: Codable, Sendable {
    let accountID: String
    let email: String?
    let updatedAt: Date
    let coverageIsPartial: Bool
    fileprivate let lastFullIndex: Date
    fileprivate let cursor: String
    fileprivate let files: [String: DriveFile]
    fileprivate let rootFolderID: String?

    // The same in-memory index can outlive many change cursors. Don't rebuild
    // its search entries or folder tree just because a refresh succeeded.
    fileprivate var indexRevision = UUID()
    private enum CodingKeys: String, CodingKey {
        case accountID, email, updatedAt, coverageIsPartial, lastFullIndex, cursor, files, rootFolderID
    }

    var count: Int { files.count }
    var isProvisional: Bool { cursor.isEmpty }

    func hasSameIndex(as previous: DriveSnapshot?) -> Bool {
        guard let previous else { return false }
        return previous.accountID == accountID && previous.indexRevision == indexRevision
    }

    var items: [SearchItem] {
        var paths: [String: String] = [:]
        return files.values.map { $0.searchItem(accountID: accountID, paths: &paths) { files[$0] } }
    }

    var browser: DriveBrowser {
        DriveBrowser(accountID: accountID, rootFolderID: rootFolderID, files: files)
    }

    func browseRoots() -> [SearchItem] { browser.browseRoots() }
    func children(of id: String) -> [SearchItem] { browser.children(of: id) }
    func containsFolder(id: String) -> Bool { browser.containsFolder(id: id) }
}

struct DriveCache: Codable, Sendable {
    let owner: String
    let snapshot: DriveSnapshot

    func restored(for newOwner: String, verifiedPermissionID: String?) -> Self? {
        guard !snapshot.isProvisional else { return nil }
        if let verifiedPermissionID {
            // The older SDK saved the Google user ID as owner. A verified
            // Drive permission ID also identifies the cached files themselves.
            guard verifiedPermissionID == snapshot.accountID else { return nil }
        } else if owner != newOwner {
            return nil
        }
        return Self(owner: newOwner, snapshot: snapshot)
    }
}

struct DriveTextMatches: Sendable {
    let items: [SearchItem]
    let coverageIsPartial: Bool
}

struct DriveBrowser: Sendable {
    private let accountID: String
    private let rootFolderID: String?
    private let files: [String: DriveFile]
    private let roots: [SearchItem]
    private let sharedDrives: [SearchItem]
    private let childIDs: [String: [String]]
    private let sharedFolderIDs: Set<String>

    private var itemPrefix: String { "drive:\(accountID):" }
    private var groupPrefix: String { "drive-browse:\(accountID):" }

    fileprivate init(accountID: String, rootFolderID: String?, files: [String: DriveFile]) {
        self.accountID = accountID
        self.rootFolderID = rootFolderID
        self.files = files
        let itemPrefix = "drive:\(accountID):"
        let groupPrefix = "drive-browse:\(accountID):"
        let myDrive = groupPrefix + "my-drive"
        let shared = groupPrefix + "shared-drives"
        let other = groupPrefix + "other-items"
        var knownDrives = Set<String>()
        var members: [String: [String]] = [:]

        for file in files.values {
            if let driveID = file.driveId {
                knownDrives.insert(driveID)
                if file.id == driveID { continue }
            }
            if file.id == rootFolderID { continue }
            let parent = file.parents?.first
            let folder: String
            if parent == "root" || (rootFolderID != nil && parent == rootFolderID) {
                folder = myDrive
            } else if let parent, parent != file.id, parent != file.driveId, files[parent]?.isFolder == true {
                folder = itemPrefix + parent
            } else if let driveID = file.driveId {
                folder = groupPrefix + "shared:" + driveID
            } else {
                folder = other
            }
            members[folder, default: []].append(file.id)
        }

        let unnamedCount = knownDrives.filter { files[$0] == nil }.count
        self.sharedDrives = knownDrives.map { driveID in
            let title = files[driveID]?.name ?? (unnamedCount == 1 ? "Shared drive" : "Shared drive \(driveID.suffix(6))")
            return Self.folder(
                id: groupPrefix + "shared:" + driveID, title: title,
                url: files[driveID]?.openURL() ?? Self.folderURL(driveID)
            )
        }.sorted(by: SearchItem.folderOrder)

        var roots = [Self.folder(id: myDrive, title: "My Drive", url: Self.folderURL(rootFolderID ?? "root"))]
        if !knownDrives.isEmpty { roots.append(Self.folder(id: shared, title: "Shared drives")) }
        if members[other] != nil { roots.append(Self.folder(id: other, title: "Shared and other items")) }
        self.roots = roots
        self.childIDs = members
        self.sharedFolderIDs = knownDrives
    }

    func browseRoots() -> [SearchItem] { roots }

    func containsFolder(id: String) -> Bool {
        if roots.contains(where: { $0.id == id }) || sharedDrives.contains(where: { $0.id == id }) { return true }
        return resolvedFolder(id) != nil
    }

    // Resolve a history entry using the current name and shortcut target.
    func currentFolder(id: String) -> SearchItem? {
        if let root = roots.first(where: { $0.id == id }) ?? sharedDrives.first(where: { $0.id == id }) {
            return root
        }
        guard resolvedFolder(id) != nil, let file = files[String(id.dropFirst(itemPrefix.count))] else { return nil }
        var paths: [String: String] = [:]
        return file.searchItem(accountID: accountID, paths: &paths) { files[$0] }
    }

    func children(of id: String) -> [SearchItem] {
        if id == groupPrefix + "shared-drives" { return sharedDrives }
        let folderID = resolvedFolder(id) ?? id
        var paths: [String: String] = [:]
        return (childIDs[folderID] ?? []).compactMap { entryID in
            files[entryID]?.searchItem(accountID: accountID, paths: &paths) { files[$0] }
        }.sorted(by: SearchItem.folderOrder)
    }

    private func resolvedFolder(_ id: String) -> String? {
        guard id.hasPrefix(itemPrefix),
              let file = files[String(id.dropFirst(itemPrefix.count))] else { return nil }
        let targetID = file.shortcutDetails?.targetId ?? file.id
        if targetID == rootFolderID { return groupPrefix + "my-drive" }
        if sharedFolderIDs.contains(targetID) { return groupPrefix + "shared:" + targetID }
        guard files[targetID]?.isFolder == true else { return nil }
        return itemPrefix + targetID
    }

    private static func folder(id: String, title: String, url: URL? = nil) -> SearchItem {
        SearchItem(id: id, title: title, detail: "Google Drive", url: url, source: .drive, icon: "folder")
    }

    private static func folderURL(_ id: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "drive.google.com"
        components.path = "/drive/folders/\(id)"
        return components.url
    }
}

actor DriveSync {
    // Creating an ephemeral session also initializes the networking stack.
    // Offline launches and title-only lookups can use the cache without it.
    private let suppliedSession: URLSession?
    private lazy var session = suppliedSession ?? URLSession(configuration: .ephemeral)
    // The user feed doesn't cover every change in a shared drive. Rescan
    // periodically without requesting the broader scope to list member drives.
    private let fullIndexInterval: TimeInterval = 3_600

    init(session: URLSession? = nil) {
        suppliedSession = session
    }

    /// Lookups never wait for a complete snapshot or write a partial listing
    /// to disk. Use the same account namespace as the index being built.
    func search(_ query: String, fullText: Bool, snapshot: DriveSnapshot?,
                expectedPermissionID: String?, accessToken: String) async throws -> DriveTextMatches {
        try Task.checkCancellation()
        guard query.utf8.count <= 1_024,
              SearchInput.allowsExplicitText(query)
        else { throw DriveSyncError.searchQueryTooLong }
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return DriveTextMatches(items: [], coverageIsPartial: false) }
        guard terms.count <= 24 else { throw DriveSyncError.searchQueryTooLong }
        let accountID: String
        if let snapshot {
            accountID = snapshot.accountID
        } else {
            let about: DriveAbout = try await get("about", ["fields": "user(permissionId)"], accessToken)
            accountID = about.user.permissionId
        }
        guard !accountID.isEmpty else { throw DriveSyncError.invalidResponse }
        if let expectedPermissionID, accountID != expectedPermissionID { throw DriveSyncError.accountChanged }

        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        }
        let tokens = terms.map { "fullText contains '\(escape(String($0)))'" }.joined(separator: " and ")
        // Drive's name operator only matches prefixes. Include word matches
        // for “Budget” in “Annual Budget”, then require a local title match.
        let predicate = fullText ? tokens : "(name contains '\(escape(query))' or (\(tokens)))"
        let expression = "trashed = false and " + predicate
        let resultLimit = 200
        let titles = fullText ? nil : "trashed = false and name contains '\(escape(query))'"
        let search = try await listAcrossDrives(previous: snapshot, token: accessToken,
                                                query: expression, titles: titles, maxResults: resultLimit)
        try Task.checkCancellation()
        var paths: [String: String] = [:]
        // Live results can contain a newer parent or shortcut target. Consult the
        // offline catalog only for missing IDs, without copying it for each query.
        func lookup(_ id: String) -> DriveFile? { search.files[id] ?? snapshot?.files[id] }
        // File IDs are opaque. Rank the merged candidates by filename before
        // applying the display limit, so a late shared-drive hit can win.
        let candidates = search.files.values.map {
            $0.searchItem(accountID: accountID, paths: &paths, lookup: lookup)
        }
        let items = fullText ? Array(candidates.sorted { $0.id < $1.id }.prefix(resultLimit))
            : SearchIndex(items: candidates).search(query, limit: resultLimit)
        try Task.checkCancellation()
        return DriveTextMatches(items: items, coverageIsPartial: search.partial)
    }

    func sync(
        previous: DriveSnapshot?, accessToken: String, expectedPermissionID: String? = nil,
        forceFullScan: Bool = false,
        firstPage: (@Sendable (DriveSnapshot) async -> Void)? = nil
    ) async throws -> DriveSnapshot {
        let about: DriveAbout = try await get("about", ["fields": "user(permissionId,emailAddress)"], accessToken)
        guard !about.user.permissionId.isEmpty else { throw DriveSyncError.invalidResponse }
        if let expectedPermissionID, about.user.permissionId != expectedPermissionID {
            throw DriveSyncError.accountChanged
        }
        let current = previous.flatMap { $0.accountID == about.user.permissionId ? $0 : nil }
        let rootFolderID: String?
        if let cachedID = current?.rootFolderID {
            rootFolderID = cachedID
        } else {
            do {
                let root: DriveRootFolder = try await get("files/root", ["fields": "id"], accessToken)
                rootFolderID = root.id.isEmpty ? nil : root.id
            } catch let error as DriveSyncError where error.isDriveUnavailable {
                // Preserve accessible items even if the account's root metadata is unavailable.
                rootFolderID = nil
            }
        }

        // An unchanged file missing from a listing will never appear in a
        // delta. Repair partial indexes and explicit refreshes by listing
        // again, retaining the old snapshot until all pages and replay finish.
        // A clock correction can put a saved scan in the future. Repair it once.
        if !forceFullScan, let current, !current.isProvisional, !current.coverageIsPartial,
           (0..<fullIndexInterval).contains(Date().timeIntervalSince(current.lastFullIndex)) {
            do {
                let delta = try await applyChanges(after: current.cursor, to: current.files, accessToken)
                if !delta.driveMembershipMayHaveChanged {
                    return DriveSnapshot(
                        accountID: about.user.permissionId, email: about.user.emailAddress,
                        updatedAt: Date(), coverageIsPartial: current.coverageIsPartial,
                        lastFullIndex: current.lastFullIndex, cursor: delta.cursor,
                        files: delta.files, rootFolderID: rootFolderID,
                        indexRevision: delta.indexChanged || current.rootFolderID != rootFolderID
                            ? UUID() : current.indexRevision
                    )
                }
            } catch let error as DriveSyncError where error.isRejectedCursor {
                // A full index replaces a rejected change cursor atomically.
            }
        }

        // Capture the cursor before listing to include changes that occur during pagination.
        let indexedAt = Date()
        let start: DriveStartToken = try await get("changes/startPageToken", [
            "supportsAllDrives": "true", "fields": "startPageToken",
        ], accessToken)
        guard !start.startPageToken.isEmpty else { throw DriveSyncError.invalidResponse }
        // Only publish provisional items on first connection. Never overwrite a
        // usable offline catalog with the first page of a background rescan.
        let preview: (@Sendable ([String: DriveFile]) async -> Void)?
        if let firstPage, current == nil || current?.isProvisional == true {
            preview = { files in
                await firstPage(DriveSnapshot(
                    accountID: about.user.permissionId, email: about.user.emailAddress,
                    updatedAt: Date(), coverageIsPartial: true, lastFullIndex: .distantPast,
                    cursor: "", files: files, rootFolderID: rootFolderID
                ))
            }
        } else {
            preview = nil
        }
        let index = try await listAcrossDrives(previous: current, token: accessToken, firstPage: preview)
        let delta = try await applyChanges(after: start.startPageToken, to: index.files, accessToken)
        try Task.checkCancellation()

        // Hourly rescans and cursor recovery can return exactly the same files.
        // Compare after replay so changes during pagination always invalidate the
        // index. Reuse only the index revision, never the old cursor or coverage.
        let revision: UUID
        if let current, !current.isProvisional, current.rootFolderID == rootFolderID,
           current.files == delta.files {
            revision = current.indexRevision
        } else {
            revision = UUID()
        }
        try Task.checkCancellation()
        return DriveSnapshot(
            accountID: about.user.permissionId, email: about.user.emailAddress,
            updatedAt: Date(), coverageIsPartial: index.partial,
            lastFullIndex: delta.driveMembershipMayHaveChanged ? .distantPast : indexedAt,
            cursor: delta.cursor, files: delta.files, rootFolderID: rootFolderID, indexRevision: revision
        )
    }

    // A partial allDrives page can omit entire drives. Use the same recovery
    // for indexing and content search, bounding the work for a typed query.
    private func listAcrossDrives(
        previous: DriveSnapshot?, token: String, query: String = "trashed = false",
        titles: String? = nil, maxResults: Int? = nil,
        firstPage: (@Sendable ([String: DriveFile]) async -> Void)? = nil
    ) async throws -> (files: [String: DriveFile], partial: Bool) {
        let broad = try await listFiles(corpus: "allDrives", query: query, maxResults: maxResults,
                                        token: token, firstPage: firstPage)
        guard broad.partial || (broad.truncated && titles != nil) else {
            return (broad.files, broad.truncated)
        }

        var files = broad.files
        // A common word may match hundreds of document bodies before the
        // first filename. Spend an extra request only on a bounded listing.
        let recoveryQuery = broad.truncated ? titles ?? query : query
        do {
            if broad.truncated, let titles {
                let named = try await listFiles(corpus: "allDrives", query: titles, maxResults: maxResults, token: token)
                files.merge(named.files) { _, latest in latest }
                if !broad.partial, !named.partial { return (files, true) }
            }
            let user = try await listFiles(corpus: "user", query: recoveryQuery, maxResults: maxResults, token: token)
            files.merge(user.files) { _, latest in latest }
            var knownDrives = Set(files.values.compactMap(\.driveId))
            if let previous { knownDrives.formUnion(previous.files.values.compactMap(\.driveId)) }
            // Keep each known drive eligible even if the user corpus filled
            // its page with unrelated text hits. Full scans visit every drive.
            for id in knownDrives.sorted().prefix(maxResults == nil ? knownDrives.count : 16) {
                do {
                    let shared = try await listFiles(corpus: "drive", driveID: id, query: recoveryQuery,
                                                     maxResults: maxResults, token: token)
                    files.merge(shared.files) { _, latest in latest }
                } catch let error as DriveSyncError where error.isDriveUnavailable {
                    // A single shared file need not grant membership of its drive.
                }
            }
        } catch {
            // A failed supplemental lookup mustn't discard valid live results.
            // Never commit an interrupted scan or hide expired credentials.
            try Task.checkCancellation()
            guard maxResults != nil, !files.isEmpty, !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled,
                  (error as? DriveSyncError)?.isUnauthorized != true else { throw error }
        }
        // Even a successful recovery may miss drives we have never seen.
        return (files, true)
    }

    private func listFiles(
        corpus: String, driveID: String? = nil, query: String,
        maxResults: Int? = nil, token: String,
        firstPage: (@Sendable ([String: DriveFile]) async -> Void)? = nil
    ) async throws -> (files: [String: DriveFile], partial: Bool, truncated: Bool) {
        var parameters = [
            "corpora": corpus,
            "q": query,
            "spaces": "drive",
            "pageSize": maxResults.map { String(min(100, $0)) } ?? "1000",
            "includeItemsFromAllDrives": "true",
            "supportsAllDrives": "true",
            "fields": "nextPageToken,incompleteSearch,files(\(DriveFile.fields))",
        ]
        parameters["driveId"] = driveID
        // Give a new install useful results while the rest of Drive downloads.
        if firstPage != nil { parameters["orderBy"] = "modifiedTime desc" }
        var files: [String: DriveFile] = [:]
        var partial = false
        var seen = Set<String>()
        var restarted = false
        var sentPreview = false

        while true {
            let page: DriveFilePage
            do {
                page = try await get("files", parameters, token)
            } catch let error as DriveSyncError where error.isRejectedCursor
                && parameters["pageToken"] != nil && !restarted {
                // A provider can invalidate a continuation token mid-list.
                // Restart this corpus once and discard every stale page.
                restarted = true
                files.removeAll()
                seen.removeAll()
                partial = false
                parameters["pageToken"] = nil
                if sentPreview, let firstPage {
                    // The first page is invalid too. Withdraw it even if the
                    // restarted listing later fails before returning any files.
                    await firstPage([:])
                    sentPreview = false
                }
                continue
            }
            partial = partial || page.incompleteSearch == true
            for file in page.files where file.trashed != true {
                files[file.id] = file
            }
            if let next = page.nextPageToken, next.isEmpty || !seen.insert(next).inserted {
                throw DriveSyncError.invalidResponse
            }
            if let firstPage, !sentPreview, !files.isEmpty, page.nextPageToken != nil || partial {
                sentPreview = true
                try Task.checkCancellation()
                await firstPage(files)
            }
            if let maxResults, files.count >= maxResults || seen.count >= 3 {
                return (files, partial, page.nextPageToken != nil || files.count > maxResults)
            }
            guard let next = page.nextPageToken else { return (files, partial, false) }
            parameters["pageToken"] = next
        }
    }

    private func applyChanges(after cursor: String, to original: [String: DriveFile], _ token: String) async throws -> DriveDelta {
        guard !cursor.isEmpty else { throw DriveSyncError.invalidResponse }
        var files = original
        var membershipChanged = false
        var indexChanged = false
        var pageToken = cursor
        var seen: Set<String> = [pageToken]

        while true {
            let page: DriveChangePage = try await get("changes", [
                "pageToken": pageToken,
                "spaces": "drive",
                "pageSize": "1000",
                "includeItemsFromAllDrives": "true",
                "supportsAllDrives": "true",
                "includeRemoved": "true",
                "includeCorpusRemovals": "true",
                "fields": "nextPageToken,newStartPageToken,changes(changeType,driveId,fileId,removed,file(\(DriveFile.fields)))",
            ], token)

            for change in page.changes ?? [] {
                if change.changeType == "drive" {
                    guard let drive = change.driveId, !drive.isEmpty else { throw DriveSyncError.invalidResponse }
                    membershipChanged = true
                    if change.removed == true {
                        files = files.filter { $0.value.driveId != drive }
                        indexChanged = true
                    }
                    continue
                }

                // A missing file is only a deletion when Drive explicitly says so.
                // Reject an inconsistent page before committing its new cursor.
                guard let id = change.fileId ?? change.file?.id, !id.isEmpty,
                      change.file != nil || change.removed == true else {
                    throw DriveSyncError.invalidResponse
                }
                if let file = change.file, file.id != id { throw DriveSyncError.invalidResponse }
                if let file = change.file, file.trashed != true {
                    // includeCorpusRemovals supplies a file when it moved between
                    // corpora and the account still has access.
                    if files[file.id] != file {
                        files[file.id] = file
                        indexChanged = true
                    }
                } else if files[id] != nil {
                    files.removeValue(forKey: id)
                    indexChanged = true
                }
            }

            if let next = page.nextPageToken {
                guard !next.isEmpty, seen.insert(next).inserted else { throw DriveSyncError.invalidResponse }
                pageToken = next
            } else {
                guard let next = page.newStartPageToken, !next.isEmpty else { throw DriveSyncError.invalidResponse }
                try Task.checkCancellation()
                return DriveDelta(files: files, cursor: next, driveMembershipMayHaveChanged: membershipChanged,
                                  indexChanged: indexChanged)
            }
        }
    }

    private func get<Response: Decodable>(_ endpoint: String, _ parameters: [String: String], _ token: String) async throws -> Response {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.googleapis.com"
        components.path = "/drive/v3/\(endpoint)"
        components.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw DriveSyncError.invalidResponse }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        for attempt in 0..<3 {
            try Task.checkCancellation()
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as URLError where error.code == .networkConnectionLost && attempt == 0 {
                // A network handoff can interrupt a page mid-download. All requests
                // here are GETs. Retry that page once, without restarting the scan.
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse else { throw DriveSyncError.invalidResponse }
            if (200..<300).contains(response.statusCode) {
                return try JSONDecoder().decode(Response.self, from: data)
            }

            let body = try? JSONDecoder().decode(DriveAPIError.self, from: data)
            let reasons = (body?.error.errors ?? []).compactMap(\.reason)
            let location = body?.error.errors?.compactMap(\.location).first { $0 == "pageToken" }
            let error = DriveSyncError.http(
                status: response.statusCode,
                reasons: reasons,
                pageTokenRejected: location != nil,
                message: body?.error.message
            )
            guard attempt < 2, error.isRetriable else { throw error }
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 0
            let delay = min(10, max(retryAfter, pow(2, Double(attempt)) + Double.random(in: 0..<0.5)))
            try await Task.sleep(for: .seconds(delay))
        }
        throw DriveSyncError.invalidResponse
    }
}

enum DriveSyncError: LocalizedError {
    case invalidResponse
    case accountChanged
    case searchQueryTooLong
    case http(status: Int, reasons: [String], pageTokenRejected: Bool, message: String?)

    var isUnauthorized: Bool {
        if case .http(status: 401, reasons: _, pageTokenRejected: _, message: _) = self { return true }
        return false
    }

    fileprivate var isRejectedCursor: Bool {
        guard case let .http(status, reasons, pageTokenRejected, message) = self else { return false }
        let text = (message ?? "").lowercased()
        return status == 410 || (status == 400 && (
            pageTokenRejected || reasons.contains("invalidPageToken") || text.contains("page token") || text.contains("pagetoken")
        ))
    }

    fileprivate var isRetriable: Bool {
        guard case let .http(status, reasons, _, _) = self else { return false }
        return status == 429 || (500..<600).contains(status) || (
            status == 403 && reasons.contains { $0 == "rateLimitExceeded" || $0 == "userRateLimitExceeded" }
        )
    }

    fileprivate var isDriveUnavailable: Bool {
        guard case let .http(status, _, _, _) = self else { return false }
        return status == 404 || (status == 403 && !isRetriable)
    }

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Google Drive returned an incomplete response."
        case .accountChanged:
            return "The Drive account changed. Reconnect to refresh these files."
        case .searchQueryTooLong:
            return "Shorten the query to search Google Drive contents."
        case let .http(status, _, _, message):
            return message.map { "Google Drive: \($0)" } ?? "Google Drive returned HTTP \(status)."
        }
    }
}

private struct DriveAbout: Decodable {
    struct User: Decodable {
        let permissionId: String
        let emailAddress: String?
    }

    let user: User
}

private struct DriveStartToken: Decodable {
    let startPageToken: String
}

private struct DriveRootFolder: Decodable {
    let id: String
}

private struct DriveFilePage: Decodable {
    let nextPageToken: String?
    let incompleteSearch: Bool?
    let files: [DriveFile]
}

private struct DriveChangePage: Decodable {
    struct Change: Decodable {
        let changeType: String?
        let driveId: String?
        let fileId: String?
        let removed: Bool?
        let file: DriveFile?
    }

    let nextPageToken: String?
    let newStartPageToken: String?
    let changes: [Change]?
}

private struct DriveDelta {
    let files: [String: DriveFile]
    let cursor: String
    let driveMembershipMayHaveChanged: Bool
    let indexChanged: Bool
}

private struct DriveAPIError: Decodable {
    struct Details: Decodable {
        struct Item: Decodable {
            let reason: String?
            let location: String?
        }

        let message: String?
        let errors: [Item]?
    }

    let error: Details
}

fileprivate struct DriveFile: Codable, Sendable, Equatable {
    static let fields = "id,name,mimeType,webViewLink,resourceKey,driveId,parents,trashed,shortcutDetails(targetId,targetMimeType,targetResourceKey)"

    struct Shortcut: Codable, Sendable, Equatable {
        let targetId: String
        let targetMimeType: String?
        let targetResourceKey: String?
    }

    let id: String
    let name: String
    let mimeType: String
    let webViewLink: URL?
    let resourceKey: String?
    let driveId: String?
    let parents: [String]?
    let trashed: Bool?
    let shortcutDetails: Shortcut?

    var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }

    // Share each breadcrumb across siblings for this one snapshot, folder
    // listing or text search. No path survives a rename or account switch.
    private func folderPath(paths: inout [String: String], lookup: (String) -> DriveFile?) -> String {
        guard let parentID = parents?.first else { return "" }
        if let cached = paths[parentID] { return cached }
        var folders: [String] = []
        var parent: String? = parentID
        while folders.count < 5, let folderID = parent, let folder = lookup(folderID), folderID != id {
            folders.append(folder.name)
            parent = folder.parents?.first
        }
        let path = folders.reversed().joined(separator: " / ")
        paths[parentID] = path
        return path
    }

    func searchItem(accountID: String, paths: inout [String: String], lookup: (String) -> DriveFile?) -> SearchItem {
        let target = shortcutDetails.flatMap { lookup($0.targetId) }
        let appearance = Self.appearance(for: shortcutDetails?.targetMimeType ?? target?.mimeType ?? mimeType)
        let kind = shortcutDetails == nil ? appearance.label : "Shortcut to \(appearance.label)"
        let path = folderPath(paths: &paths, lookup: lookup)
        let detail = path.isEmpty ? kind : kind + " / " + path
        return SearchItem(id: "drive:\(accountID):\(id)", title: name, detail: detail,
                          url: openURL(target: target), source: .drive, icon: appearance.icon)
    }

    private static let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    func openURL(target: DriveFile? = nil) -> URL? {
        // Keep the link and access key on the same file. A shortcut can
        // have a web link and key of its own even when its target isn't indexed.
        let file = shortcutDetails == nil ? self : target
        let key = shortcutDetails?.targetResourceKey ?? file?.resourceKey
        var parts = URLComponents()
        if let link = file?.webViewLink,
           link.scheme?.lowercased() == "https", let host = link.host?.lowercased(), !host.isEmpty,
           link.user == nil, link.password == nil {
            // Most links are already complete. Only parse the query when adding a key.
            guard key?.isEmpty == false, host == "drive.google.com" || host == "docs.google.com",
                  let web = URLComponents(url: link, resolvingAgainstBaseURL: false),
                  !((web.queryItems ?? []).contains { $0.name.lowercased() == "resourcekey" }) else { return link }
            parts = web
        } else {
            let destination = shortcutDetails?.targetId ?? id
            parts.scheme = "https"
            parts.host = "docs.google.com"
            switch shortcutDetails?.targetMimeType ?? target?.mimeType ?? mimeType {
            case "application/vnd.google-apps.document": parts.path = "/document/d/\(destination)/edit"
            case "application/vnd.google-apps.spreadsheet": parts.path = "/spreadsheets/d/\(destination)/edit"
            case "application/vnd.google-apps.presentation": parts.path = "/presentation/d/\(destination)/edit"
            case "application/vnd.google-apps.folder":
                parts.host = "drive.google.com"
                parts.path = "/drive/folders/\(destination)"
            default:
                parts.host = "drive.google.com"
                parts.path = "/open"
                parts.queryItems = [URLQueryItem(name: "id", value: destination)]
            }
        }
        if let key, !key.isEmpty {
            // Rebuilding the other items would turn escapes such as %2B into literal plus signs.
            let original = parts.percentEncodedQuery ?? ""
            guard let encoded = key.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else { return nil }
            parts.percentEncodedQuery = (original.isEmpty ? "" : original + "&") + "resourcekey=" + encoded
        }
        return parts.url
    }

    private static func appearance(for mimeType: String) -> (label: String, icon: String) {
        switch mimeType {
        case "application/vnd.google-apps.folder": ("Folder", "folder")
        case "application/vnd.google-apps.document", "application/vnd.openxmlformats-officedocument.wordprocessingml.document": ("Document", "doc.text")
        case "application/vnd.google-apps.spreadsheet", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": ("Spreadsheet", "tablecells")
        case "application/vnd.google-apps.presentation", "application/vnd.openxmlformats-officedocument.presentationml.presentation": ("Presentation", "rectangle.on.rectangle")
        case "application/vnd.google-apps.form": ("Form", "list.bullet.rectangle")
        case "application/pdf": ("PDF", "doc.richtext")
        case _ where mimeType.hasPrefix("image/"): ("Image", "photo")
        case _ where mimeType.hasPrefix("video/"): ("Video", "play.rectangle")
        case _ where mimeType.hasPrefix("audio/"): ("Audio", "waveform")
        default: ("File", "doc")
        }
    }
}
