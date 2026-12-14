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
        return files.values.map { $0.searchItem(accountID: accountID, files: files, paths: &paths) }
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
                url: files[driveID]?.openURL ?? Self.folderURL(driveID)
            )
        }.sorted(by: Self.compare)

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

    func children(of id: String) -> [SearchItem] {
        if id == groupPrefix + "shared-drives" { return sharedDrives }
        let folderID = resolvedFolder(id) ?? id
        var paths: [String: String] = [:]
        return (childIDs[folderID] ?? []).compactMap { entryID in
            files[entryID]?.searchItem(accountID: accountID, files: files, paths: &paths)
        }.sorted(by: Self.compare)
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

    private static func compare(_ left: SearchItem, _ right: SearchItem) -> Bool {
        if (left.icon == "folder") != (right.icon == "folder") { return left.icon == "folder" }
        let titleOrder = left.title.localizedStandardCompare(right.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        return left.id < right.id
    }
}

actor DriveSync {
    private let session: URLSession
    // The user feed doesn't cover every change in a shared drive. Rescan
    // periodically without requesting the broader scope to list member drives.
    private let fullIndexInterval: TimeInterval = 3_600

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    func searchFullText(_ query: String, snapshot: DriveSnapshot, accessToken: String) async throws -> DriveTextMatches {
        try Task.checkCancellation()
        guard query.utf8.count <= 1_024 else { throw DriveSyncError.searchQueryTooLong }
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return DriveTextMatches(items: [], coverageIsPartial: false) }
        guard terms.count <= 24 else { throw DriveSyncError.searchQueryTooLong }
        let predicates = terms.map { term in
            let escaped = term
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
            return "fullText contains '\(escaped)'"
        }
        let expression = (["trashed = false"] + predicates).joined(separator: " and ")
        let resultLimit = 200
        let broad = try await listFiles(corpus: "allDrives", query: expression, maxResults: resultLimit,
                                        token: accessToken)
        var files = broad.files

        if broad.partial && files.count < resultLimit {
            let user = try await listFiles(corpus: "user", query: expression, maxResults: resultLimit,
                                            token: accessToken)
            files.merge(user.files) { _, latest in latest }
            let knownDrives = Set(snapshot.files.values.compactMap(\.driveId))
                .union(files.values.compactMap(\.driveId))
            for id in knownDrives.sorted().prefix(16) where files.count < resultLimit {
                do {
                    let shared = try await listFiles(corpus: "drive", driveID: id, query: expression,
                                                      maxResults: resultLimit, token: accessToken)
                    files.merge(shared.files) { _, latest in latest }
                } catch let error as DriveSyncError where error.isDriveUnavailable {
                    // A file shared individually need not grant membership of the whole drive.
                }
            }
        }
        try Task.checkCancellation()
        var paths: [String: String] = [:]
        let items = files.values.sorted { $0.id < $1.id }.prefix(resultLimit).map {
            $0.searchItem(accountID: snapshot.accountID, files: snapshot.files, paths: &paths)
        }
        return DriveTextMatches(items: items,
                                coverageIsPartial: broad.partial || broad.truncated || files.count > resultLimit)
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
        if !forceFullScan, let current, !current.isProvisional, !current.coverageIsPartial,
           Date().timeIntervalSince(current.lastFullIndex) < fullIndexInterval {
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
        let index = try await fullIndex(previous: current, accessToken, firstPage: preview)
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

    private func fullIndex(
        previous: DriveSnapshot?, _ token: String,
        firstPage: (@Sendable ([String: DriveFile]) async -> Void)?
    ) async throws -> (files: [String: DriveFile], partial: Bool) {
        var index = try await listFiles(corpus: "allDrives", token: token, firstPage: firstPage)
        guard index.partial else { return (index.files, false) }

        // An allDrives query can omit entire drives. Independently enumerate the
        // user corpus and every shared drive we have identified, while keeping the
        // partial coverage flag because some drives may still be undiscovered.
        let user = try await listFiles(corpus: "user", token: token)
        index.files.merge(user.files) { _, latest in latest }
        var knownDrives = Set(index.files.values.compactMap(\.driveId))
        if let previous {
            knownDrives.formUnion(previous.files.values.compactMap(\.driveId))
        }
        for id in knownDrives.sorted() {
            do {
                let shared = try await listFiles(corpus: "drive", driveID: id, token: token)
                index.files.merge(shared.files) { _, latest in latest }
            } catch let error as DriveSyncError where error.isDriveUnavailable {
                // Files shared individually may expose a drive ID without giving
                // the user membership of the whole drive.
            }
        }
        return (index.files, true)
    }

    private func listFiles(
        corpus: String, driveID: String? = nil, query: String = "trashed = false",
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
                continue
            }
            partial = partial || page.incompleteSearch == true
            for file in page.files ?? [] where file.trashed != true {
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
                if change.changeType == "drive", let drive = change.driveId {
                    membershipChanged = true
                    if change.removed == true {
                        files = files.filter { $0.value.driveId != drive }
                        indexChanged = true
                    }
                } else if let file = change.file, file.trashed != true {
                    // includeCorpusRemovals supplies a file when it moved between
                    // corpora and the account still has access.
                    if files[file.id] != file {
                        files[file.id] = file
                        indexChanged = true
                    }
                } else if let id = change.fileId ?? change.file?.id, files[id] != nil {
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
    let files: [DriveFile]?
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
    private func folderPath(in files: [String: DriveFile], paths: inout [String: String]) -> String {
        guard let parentID = parents?.first else { return "" }
        if let cached = paths[parentID] { return cached }
        var folders: [String] = []
        var parent: String? = parentID
        while folders.count < 5, let folderID = parent, let folder = files[folderID], folderID != id {
            folders.append(folder.name)
            parent = folder.parents?.first
        }
        let path = folders.reversed().joined(separator: " / ")
        paths[parentID] = path
        return path
    }

    func searchItem(accountID: String, files: [String: DriveFile], paths: inout [String: String]) -> SearchItem {
        let target = shortcutDetails.flatMap { files[$0.targetId] }
        let appearance = Self.appearance(for: shortcutDetails?.targetMimeType ?? target?.mimeType ?? mimeType)
        let kind = shortcutDetails == nil ? appearance.label : "Shortcut to \(appearance.label)"
        let path = folderPath(in: files, paths: &paths)
        let detail = path.isEmpty ? kind : kind + " / " + path
        return SearchItem(id: "drive:\(accountID):\(id)", title: name, detail: detail, url: openURL, source: .drive, icon: appearance.icon)
    }

    var openURL: URL? {
        if let webViewLink, webViewLink.scheme == "https", webViewLink.host != nil {
            return webViewLink
        }
        let target = shortcutDetails?.targetId ?? id
        let type = shortcutDetails?.targetMimeType ?? mimeType
        let key = shortcutDetails?.targetResourceKey ?? resourceKey

        var components = URLComponents()
        components.scheme = "https"
        components.host = "drive.google.com"
        components.path = "/open"
        components.queryItems = [URLQueryItem(name: "id", value: target)]
        switch type {
        case "application/vnd.google-apps.folder":
            components.path = "/drive/folders/\(target)"
            components.queryItems = nil
        case "application/vnd.google-apps.document":
            components.host = "docs.google.com"
            components.path = "/document/d/\(target)/edit"
            components.queryItems = nil
        case "application/vnd.google-apps.spreadsheet":
            components.host = "docs.google.com"
            components.path = "/spreadsheets/d/\(target)/edit"
            components.queryItems = nil
        case "application/vnd.google-apps.presentation":
            components.host = "docs.google.com"
            components.path = "/presentation/d/\(target)/edit"
            components.queryItems = nil
        default:
            break
        }
        if let key {
            components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "resourcekey", value: key)]
        }
        return components.url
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
