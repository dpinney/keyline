import Foundation

/// Some Files providers let users pick a document but decline folder access.
/// Store one read-only bookmark per selection. Listing pins never contacts a provider.
actor PinnedFiles {
    private struct Pin: Codable {
        let id: UUID
        let path: String
        let bookmark: Data

        var key: String { "pin:" + id.uuidString }
        var item: SearchItem {
            let file = path as NSString
            let parent = (file.deletingLastPathComponent as NSString).lastPathComponent
            return SearchItem(id: key, title: file.lastPathComponent,
                              detail: parent.isEmpty ? "Pinned file" : "Pinned · \(parent)",
                              url: nil, source: .files, icon: "pin")
        }
    }

    private var cached: [Pin]?

    func items() -> [SearchItem] {
        (try? load().map(\.item)) ?? []
    }

    func add(_ urls: [URL]) throws {
        guard !urls.isEmpty else { return }
        var pins = try load()
        for url in urls {
            try Task.checkCancellation()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try validate(url)
            let path = url.standardizedFileURL.path
            let index = pins.firstIndex { $0.path == path }
            let id = index.map { pins[$0].id } ?? UUID()
            let pin = Pin(id: id, path: path, bookmark: try bookmark(for: url))
            if let index { pins[index] = pin } else { pins.append(pin) }
        }
        try save(pins)
    }

    func remove(_ id: String) throws {
        var pins = try load()
        guard let index = pins.firstIndex(where: { $0.key == id }) else { return }
        pins.remove(at: index)
        try save(pins)
    }

    func resolve(_ id: String) throws -> AppleFolderFile {
        var pins = try load()
        guard let index = pins.firstIndex(where: { $0.key == id }) else { throw PinError.missing }
        let pin = pins[index]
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
            if stale || pin.path != path {
                pins[index] = Pin(id: pin.id, path: path, bookmark: try bookmark(for: url))
                try save(pins)
            }
            // Keep the original URL carrying the grant. Never reconstruct one from the display path.
            return AppleFolderFile(rootURL: url, fileURL: url)
        } catch {
            throw PinError.unavailable(pin.item.title)
        }
    }

    private func validate(_ url: URL) throws {
        guard url.isFileURL else { throw PinError.expectedFile }
        let metadata = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isPackageKey, .isDirectoryKey, .isSymbolicLinkKey
        ])
        guard metadata.isSymbolicLink != true,
              metadata.isPackage == true || (metadata.isDirectory != true && metadata.isRegularFile == true)
        else { throw PinError.expectedFile }
    }

    private func bookmark(for url: URL) throws -> Data {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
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
