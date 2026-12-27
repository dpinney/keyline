import Foundation

struct SafariBookmarkSource: Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let title: String
        let url: String
        let folders: [String]
    }

    enum Failure: LocalizedError {
        case unrecognized, empty, permission, unavailable, damaged

        var errorDescription: String? {
            switch self {
            case .unrecognized: "Choose a Safari ZIP containing Bookmarks, Bookmarks.html or Bookmarks.plist."
            case .empty: "No web bookmarks found. The previous import is unchanged."
            case .permission: "Allow Keyline to read Safari bookmarks in System Settings, then reopen Keyline."
            case .unavailable: "Open Safari and save a bookmark, then refresh."
            case .damaged: "Couldn’t read Safari’s bookmarks file. Refresh or import a Safari export."
            }
        }
    }

    private let directory: URL?
    init(directory: URL? = nil) { self.directory = directory }

    private func storageURL() throws -> URL {
        if let directory { return directory.appendingPathComponent("bookmarks.json") }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
            .appendingPathComponent("Keyline/Safari Bookmarks/bookmarks.json")
    }

    func load() throws -> [SearchItem] {
        let url = try storageURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let saved = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
        return try Self.items(saved)
    }

    func clear() throws {
        do { try FileManager.default.removeItem(at: storageURL()) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return }
    }

    func importBookmarks(url: URL) throws -> [SearchItem] {
        let entries = try SafariExport.withReadAccess(to: url) { file -> [Entry] in
            switch url.pathExtension.lowercased() {
            case "zip":
                var bookmarks: [Entry]?
                // Safari exports a single shared tree for all profiles. Its filename is localized.
                try SafariExport.readArchive(at: file, extensions: ["html", "htm"]) { data in
                    guard bookmarks?.isEmpty != false else { return }
                    do { bookmarks = try SafariBookmarkHTML.parse(data) }
                    catch is CancellationError { throw CancellationError() }
                    catch { return } // An unrelated HTML file can precede Bookmarks.html.
                }
                guard let bookmarks else { throw Failure.unrecognized }
                return bookmarks
            case "html", "htm":
                return try SafariBookmarkHTML.parse(SafariExport.readFile(at: file))
            case "plist":
                return try SafariBookmarkPlist.parse(SafariExport.readFile(at: file, maximum: 32 * 1_024 * 1_024))
            default: throw Failure.unrecognized
            }
        }
        let valid = try Self.normalized(entries)
        guard !valid.isEmpty else { throw Failure.empty }
        let results = try Self.rows(valid)
        try Task.checkCancellation()
        try SafariExport.write(valid, to: storageURL())
        return results
    }

    static func items(_ entries: [Entry]) throws -> [SearchItem] {
        try rows(normalized(entries))
    }

    private static func normalized(_ entries: [Entry]) throws -> [Entry] {
        func clean(_ text: String, limit: Int) -> String {
            text.prefix(limit).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        var output: [Entry] = []
        var seen = Set<String>()
        var size = 0
        for (index, entry) in entries.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            let raw = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.utf8.count <= 8192, !raw.contains("\\"),
                  !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
                  scheme == "https" || scheme == "http", let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil else { continue }
            parts.scheme = scheme
            parts.host = host.lowercased()
            guard let url = parts.url else { continue }
            let title = clean(entry.title, limit: 512)
            let name = title.isEmpty ? String((host + (url.path == "/" ? "" : url.path)).prefix(160)) : title
            guard seen.insert(url.absoluteString + "\0" + name).inserted else { continue }
            let folders = entry.folders.suffix(12).map { clean($0, limit: 128) }.filter { !$0.isEmpty }
            size += folders.reduce(name.utf8.count + url.absoluteString.utf8.count) { $0 + $1.utf8.count }
            guard output.count < 50_000, size <= 32 * 1_024 * 1_024 else { throw SafariExport.ImportError.tooLarge }
            output.append(Entry(title: name, url: url.absoluteString, folders: folders))
        }
        return output
    }

    private static func rows(_ entries: [Entry]) throws -> [SearchItem] {
        var primary = Set<String>()
        var results: [SearchItem] = []
        for (index, entry) in entries.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            guard let url = URL(string: entry.url), let host = url.host else { continue }
            // The common case of one name per URL keeps the same ID across
            // folder moves and renames. A second title is also searchable.
            let key = primary.insert(entry.url).inserted ? entry.url : entry.url + "\0" + entry.title
            let folder = entry.folders.joined(separator: " › ")
            let detail = folder.isEmpty ? host : host + " · " + folder
            results.append(SearchItem(id: "bookmark:" + SafariExport.stableID(for: key),
                title: entry.title, detail: detail, url: url, source: .bookmark, icon: "bookmark.fill",
                keywords: [entry.url, folder]))
        }
        return results
    }

    // Coalesce after ranking, so a previously learned History target can
    // still win even after the user bookmarks the same page.
    static func uniquePages(in results: [SearchItem], retaining id: String? = nil) -> [SearchItem] {
        results.uniqueLinks(retaining: id) { row in
            // Drive, browser and custom web launchers can point to exactly
            // the same page. Preserve query parameters, fragments and schemes.
            guard row.source == .bookmark || row.source == .safari || row.source == .drive || row.source == .apps,
                  let url = row.url, url.isWebLink, url.user == nil, url.password == nil else { return nil }
            if url.path.isEmpty, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                parts.percentEncodedPath = "/"
                return parts.url ?? url
            }
            return url
        }
    }

    #if os(macOS)
    struct Stamp: Equatable, Sendable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
    }

    struct Snapshot: Sendable {
        let items: [SearchItem]
        let stamp: Stamp
    }

    func live(after previous: Stamp?, home: URL = FolderCatalog.accountHome) throws -> Snapshot? {
        let url = home.appendingPathComponent("Library/Safari/Bookmarks.plist")
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let number = attrs[.systemFileNumber] as? NSNumber, let bytes = attrs[.size] as? NSNumber,
                  let modified = attrs[.modificationDate] as? Date else { throw Failure.damaged }
            let stamp = Stamp(inode: number.uint64Value, size: bytes.uint64Value, modified: modified)
            guard stamp != previous else { return nil }
            let data = try SafariExport.readFile(at: url, maximum: 32 * 1_024 * 1_024)
            let entries = try SafariBookmarkPlist.parse(data)
            return Snapshot(items: try Self.items(entries), stamp: stamp)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            throw Failure.unavailable
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw Failure.permission
        } catch {
            let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            if cause?.code == Int(EPERM) || cause?.code == Int(EACCES) { throw Failure.permission }
            throw Failure.damaged
        }
    }
    #endif
}
