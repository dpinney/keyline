import Foundation

/// Some Files providers let users pick a document but decline folder access.
/// Store one read-only bookmark per selection. Listing pins never contacts a provider.
actor PinnedFiles {
    // The document identifier survives renames and safe saves on supported
    // volumes, but is unique only within that volume.
    private struct DocumentID: Codable, Equatable, Sendable {
        let volume: String
        let number: Int

        init?(_ url: URL) {
            guard let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .documentIdentifierKey]),
                  let volume = values.volumeUUIDString, !volume.isEmpty,
                  let number = values.documentIdentifier, number > 0 else { return nil }
            self.volume = volume
            self.number = number
        }
    }

    private struct Pin: Codable, Equatable, Sendable {
        let id: UUID
        let path: String
        let bookmark: Data
        // Absent on pins made before document identity was recorded.
        let documentID: DocumentID?

        var key: String { "pin:" + id.uuidString }
        var item: SearchItem {
            let file = path as NSString
            var parent = (file.deletingLastPathComponent as NSString).lastPathComponent
            #if os(iOS)
            // Files exposes this internal directory for documents at a
            // provider's root. It isn't a folder the user can navigate to.
            if parent == "File Provider Storage" { parent = "" }
            #endif
            return SearchItem(id: key, title: file.lastPathComponent,
                              detail: parent.isEmpty ? "Pinned file" : "Pinned · \(parent)",
                              url: nil, source: .files, icon: "pin")
        }
    }

    private var cached: [Pin]?
    // File resource identifiers are only comparable during this system boot.
    // Keep these in memory for providers without persistent document IDs.
    private var resourceIDs: [UUID: NSObject] = [:]

    func items() -> [SearchItem] {
        (try? load().map(\.item)) ?? []
    }

    func snapshot() -> (rows: [SearchItem], paths: [String: String]) {
        let pins = (try? load()) ?? []
        return (pins.map(\.item), Dictionary(pins.map { ($0.key, $0.path) }, uniquingKeysWith: { first, _ in first }))
    }

    func add(_ urls: [URL]) throws {
        guard !urls.isEmpty else { return }
        var pins = try load()
        var identifiers = resourceIDs
        for url in urls {
            try Task.checkCancellation()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try Self.validate(url)
            let path = url.standardizedFileURL.path
            let documentID = DocumentID(url)
            let resourceID = (try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject
            // Re-picking a moved document should renew its grant without
            // changing its learned ID. Only probe the newly selected URLs.
            let index = pins.firstIndex { pin in
                if let documentID, let existing = pin.documentID { return existing == documentID }
                if let resourceID, identifiers[pin.id]?.isEqual(resourceID) == true { return true }
                return pin.path == path
            }
            let id = index.map { pins[$0].id } ?? UUID()
            let pin = Pin(id: id, path: path, bookmark: try Self.bookmark(for: url), documentID: documentID)
            identifiers[id] = resourceID
            if let index { pins[index] = pin } else { pins.append(pin) }
        }
        try save(pins)
        resourceIDs = identifiers
    }

    func remove(_ id: String) throws {
        var pins = try load()
        guard let index = pins.firstIndex(where: { $0.key == id }) else { return }
        let removed = pins.remove(at: index)
        try save(pins)
        resourceIDs.removeValue(forKey: removed.id)
    }

    // Register a bounded number of individual document presenters. Resolve
    // their bookmarks off the actor so the pinned title list stays immediate.
    func observationURLs() async -> [URL] {
        let pins = Array(((try? load()) ?? []).prefix(32))
        let work = Task.detached(priority: .utility) {
            var urls: [URL] = []
            for pin in pins {
                if Task.isCancelled { break }
                if let file = try? Self.resolved(pin).file { urls.append(file.rootURL) }
            }
            return urls
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    // Skip temporarily unavailable files and avoid
    // blocking other pin operations while a provider resolves bookmarks.
    func refresh() async throws -> Bool {
        let snapshot = try load()
        guard !snapshot.isEmpty else { return false }
        let work = Task.detached(priority: .utility) {
            var changes: [UUID: (before: Pin, after: Pin)] = [:]
            for pin in snapshot {
                try Task.checkCancellation()
                if let updated = try? Self.resolved(pin).pin, updated != pin {
                    changes[pin.id] = (pin, updated)
                }
            }
            return changes
        }
        let changes = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        try Task.checkCancellation()
        let current = try load()
        guard !changes.isEmpty else { return false }
        let merged = current.map { pin in
            // An explicit removal or re-pick since the scan began wins.
            guard let change = changes[pin.id], pin == change.before else { return pin }
            return change.after
        }
        guard merged != current else { return false }
        try save(merged)
        return true
    }

    func resolve(_ id: String) throws -> AppleFolderFile {
        var pins = try load()
        guard let index = pins.firstIndex(where: { $0.key == id }) else { throw PinError.missing }
        let pin = pins[index]
        let result = try Self.resolved(pin)
        if result.pin != pin {
            pins[index] = result.pin
            try save(pins)
        }
        return result.file
    }

    private static func resolved(_ pin: Pin) throws -> (pin: Pin, file: AppleFolderFile) {
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI, .withoutMounting]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: pin.bookmark, options: options,
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try validate(url)
            let path = url.standardizedFileURL.path
            let documentID = DocumentID(url)
            if let expected = pin.documentID, let documentID, documentID != expected {
                // A path-only bookmark may now refer to an unrelated replacement.
                throw PinError.unavailable(pin.item.title)
            }
            let renew = stale || pin.path != path || (pin.documentID == nil && documentID != nil)
            let bookmark = renew ? try Self.bookmark(for: url) : pin.bookmark
            let updated = Pin(id: pin.id, path: path, bookmark: bookmark, documentID: documentID ?? pin.documentID)
            // Keep the original URL carrying the grant. Never reconstruct one from the display path.
            return (updated, AppleFolderFile(rootURL: url, fileURL: url))
        } catch {
            throw PinError.unavailable(pin.item.title)
        }
    }

    private static func validate(_ url: URL) throws {
        guard url.isFileURL else { throw PinError.expectedFile }
        let metadata = try url.resourceValues(forKeys: FolderCatalog.resourceKeys)
        guard metadata.isDirectory != true || metadata.isPackage == true,
              FolderCatalog.isSearchable(url, metadata: metadata)
        else { throw PinError.expectedFile }
    }

    private static func bookmark(for url: URL) throws -> Data {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        // Full bookmarks can follow moves when the provider supports it.
        if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            return data
        }
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func file() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("Keyline", isDirectory: true)
            .appendingPathComponent("pinned-files-v1.plist", isDirectory: false)
    }

    private func load() throws -> [Pin] {
        if let cached { return cached }
        let url = try file()
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let pins = try PropertyListDecoder().decode([Pin].self, from: Data(contentsOf: url))
        cached = pins
        return pins
    }

    private func save(_ pins: [Pin]) throws {
        var url = try file()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListEncoder().encode(pins)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        cached = pins
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try? url.setResourceValues(attributes)
    }

    private enum PinError: LocalizedError {
        case expectedFile, missing, unavailable(String)

        var errorDescription: String? {
            switch self {
            case .expectedFile: "Choose a document. Use Add Folder for a directory."
            case .missing: "This file is no longer pinned."
            case .unavailable(let name): "Can’t access “\(name)”. Check your connection or choose the file again to renew access."
            }
        }
    }
}
