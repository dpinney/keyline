import Foundation

struct SafariBookmarkSource: Sendable {
    struct Entry: Equatable, Sendable {
        let title: String
        let url: String
        let folders: [String]
    }

    enum Failure: LocalizedError {
        case permission, unavailable, damaged, tooLarge

        var errorDescription: String? {
            switch self {
            case .tooLarge: "The Safari bookmark library is too large to search."
            case .permission: "Allow Keyline to read Safari bookmarks in System Settings, then reopen Keyline."
            case .unavailable: "Open Safari and save a bookmark, then refresh."
            case .damaged: "Couldn’t read Safari’s bookmarks. Open Safari, then refresh."
            }
        }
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
            guard let url = SafariPage.url(raw), let host = url.host else { continue }
            let title = clean(entry.title, limit: 512)
            let name = title.isEmpty ? String((host + (url.path == "/" ? "" : url.path)).prefix(160)) : title
            guard seen.insert(url.absoluteString + "\0" + name).inserted else { continue }
            let folders = entry.folders.suffix(12).map { clean($0, limit: 128) }.filter { !$0.isEmpty }
            size += folders.reduce(name.utf8.count + url.absoluteString.utf8.count) { $0 + $1.utf8.count }
            guard output.count < 50_000, size <= 32 * 1_024 * 1_024 else { throw Failure.tooLarge }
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
            results.append(SearchItem(id: "bookmark:" + SafariPage.stableID(for: key),
                title: entry.title, detail: detail, url: url, source: .bookmark, icon: "bookmark.fill",
                keywords: [entry.url, folder]))
        }
        return results
    }

    // Coalesce after ranking, so a previously learned History target can
    // still win even after the user bookmarks the same page.
    static func uniquePages(in results: [SearchItem], retaining id: String? = nil) -> [SearchItem] {
        guard results.contains(where: { $0.source == .bookmark || $0.source == .safari }) else { return results }
        return results.removingDuplicates(retaining: id) { row -> URL? in
            guard row.source == .bookmark || row.source == .safari, let url = row.url else { return nil }
            if url.path.isEmpty, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                parts.percentEncodedPath = "/"
                return parts.url ?? url
            }
            return url
        }
    }

    #if os(macOS) || os(Linux)
    struct Stamp: Equatable, Sendable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
    }

    struct Snapshot: Sendable {
        let items: [SearchItem]
        let stamp: Stamp
    }

    func live(after previous: Stamp?, home: URL) throws -> Snapshot? {
        let url = home.appendingPathComponent("Library/Safari/Bookmarks.plist")
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let number = attrs[.systemFileNumber] as? NSNumber, let bytes = attrs[.size] as? NSNumber,
                  let modified = attrs[.modificationDate] as? Date else { throw Failure.damaged }
            let stamp = Stamp(inode: number.uint64Value, size: bytes.uint64Value, modified: modified)
            guard stamp != previous else { return nil }
            let maximum = 32 * 1_024 * 1_024
            guard stamp.size <= maximum else { throw Failure.tooLarge }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: maximum + 1) ?? Data()
            guard data.count <= maximum else { throw Failure.tooLarge }
            let entries = try SafariBookmarkPlist.parse(data)
            return Snapshot(items: try Self.items(entries), stamp: stamp)
        } catch let error as Failure {
            throw error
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
