import Foundation

#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

/// Imports a snapshot of Safari's exported history and normalizes Safari visits for search.
struct SafariHistorySource: Sendable {
    private static let maxJSONBytes = 24 * 1_024 * 1_024
    private static let maxArchiveBytes = 64 * 1_024 * 1_024
    private static let maxExpandedBytes = 64 * 1_024 * 1_024
    private static let maxArchiveEntries = 512
    static let maxRows = 20_000

    private let directory: URL?

    init(directory: URL? = nil) {
        self.directory = directory
    }

    func load() throws -> [SearchItem] {
        let location = try storageURL()
        guard FileManager.default.fileExists(atPath: location.path) else { return [] }
        let records = try JSONDecoder().decode([Record].self, from: Data(contentsOf: location))
        return searchItems(from: records)
    }

    /// A successful import replaces the previous snapshot. A failed import leaves it intact.
    func importHistory(url: URL) throws -> [SearchItem] {
        let records = try withReadAccess(to: url) { readableURL in
            if url.pathExtension.lowercased() == "zip" {
                return try readArchive(at: readableURL)
            }

            let bytes = try readJSON(at: readableURL)
            guard let rows = try historyRows(in: bytes) else { throw ImportError.notSafariHistory }
            var byURL: [String: Record] = [:]
            try merge(rows, into: &byURL)
            return mostRecent(byURL)
        }
        try Task.checkCancellation()

        let location = try storageURL()
        let folder = location.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(iOS)
        var protectedFolder = folder
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try protectedFolder.setResourceValues(resources)
        let options: Data.WritingOptions = [.atomic, .completeFileProtection]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        try JSONEncoder().encode(records).write(to: location, options: options)
        return searchItems(from: records)
    }

    func clear() throws {
        let location = try storageURL()
        do {
            try FileManager.default.removeItem(at: location)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }

    private func storageURL() throws -> URL {
        if let directory {
            return directory.appendingPathComponent("history.json")
        }
        return try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        .appendingPathComponent("Keyline", isDirectory: true)
        .appendingPathComponent("Safari History", isDirectory: true)
        .appendingPathComponent("history.json")
    }

    private func withReadAccess<T>(to url: URL, _ read: (URL) throws -> T) throws -> T {
        #if os(macOS) || os(iOS)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var outcome: Result<T, Error>?
        NSFileCoordinator().coordinate(
            readingItemAt: url,
            options: .withoutChanges,
            error: &coordinationError
        ) { readableURL in
            outcome = Result { try read(readableURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw ImportError.couldNotRead }
        return try outcome.get()
        #else
        return try read(url)
        #endif
    }

    private func readJSON(at url: URL) throws -> Data {
        try validateSize(of: url, maximum: Self.maxJSONBytes)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: Self.maxJSONBytes + 1) ?? Data()
        guard data.count <= Self.maxJSONBytes else { throw ImportError.tooLarge }
        return data
    }

    private func validateSize(of url: URL, maximum: Int) throws {
        guard url.isFileURL else { throw ImportError.couldNotRead }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let bytes = values.fileSize else {
            throw ImportError.couldNotRead
        }
        guard bytes <= maximum else { throw ImportError.tooLarge }
    }

    private func readArchive(at url: URL) throws -> [Record] {
        #if canImport(ZIPFoundation)
        try validateSize(of: url, maximum: Self.maxArchiveBytes)
        let archive = try Archive(url: url, accessMode: .read)
        var byURL: [String: Record] = [:]
        var foundHistory = false
        var expandedBytes = 0
        for (index, entry) in archive.enumerated() {
            try Task.checkCancellation()
            guard index < Self.maxArchiveEntries else { throw ImportError.tooLarge }
            let path = entry.path
            // Localized Safari exports have different names, including profile suffixes.
            // Classify JSON data by its metadata. Never extract other archive members to disk.
            guard entry.type == .file, path.lowercased().hasSuffix(".json"),
                  !path.hasPrefix("__MACOSX/"),
                  !path.split(separator: "/").contains(where: { $0.hasPrefix(".") })
            else { continue }

            guard entry.uncompressedSize <= UInt64(Self.maxJSONBytes) else { throw ImportError.tooLarge }
            var bytes = Data()
            let checksum = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard chunk.count <= Self.maxJSONBytes - bytes.count,
                      chunk.count <= Self.maxExpandedBytes - expandedBytes
                else { throw ImportError.tooLarge }
                bytes.append(chunk)
                expandedBytes += chunk.count
            }
            guard checksum == entry.checksum, UInt64(bytes.count) == entry.uncompressedSize else {
                throw ImportError.damagedArchive
            }
            if let rows = try historyRows(in: bytes) {
                foundHistory = true
                try merge(rows, into: &byURL)
            }
        }
        guard foundHistory else { throw ImportError.notSafariHistory }
        return mostRecent(byURL)
        #else
        throw ImportError.archiveUnavailable
        #endif
    }

    private func historyRows(in data: Data) throws -> [Visit]? {
        do {
            return try JSONDecoder().decode(ExportEnvelope.self, from: data).history
        } catch let error as ImportError {
            throw error
        } catch {
            return nil
        }
    }

    func merge(_ rows: [Visit], into byURL: inout [String: Record]) throws {
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            guard let text = row.url, text.utf8.count <= 8_192,
                  let visited = row.lastVisitMicroseconds, visited >= 0,
                  var parts = URLComponents(string: text),
                  let scheme = parts.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil
            else { continue }

            parts.scheme = scheme
            parts.host = host.lowercased()
            guard let url = parts.url else { continue }
            let key = url.absoluteString
            let title = row.title.map { value in
                value.prefix(512).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            } ?? ""
            if let existing = byURL[key],
               (existing.lastVisitMicroseconds > visited ||
                (existing.lastVisitMicroseconds == visited && existing.title >= title)) {
                continue
            }
            byURL[key] = Record(url: url, title: title, lastVisitMicroseconds: visited)
            if byURL.count >= Self.maxRows * 2 {
                byURL = Dictionary(uniqueKeysWithValues: mostRecent(byURL).map { ($0.url.absoluteString, $0) })
            }
        }
    }

    func mostRecent(_ records: [String: Record]) -> [Record] {
        Array(records.values.sorted { lhs, rhs in
            if lhs.lastVisitMicroseconds != rhs.lastVisitMicroseconds {
                return lhs.lastVisitMicroseconds > rhs.lastVisitMicroseconds
            }
            return lhs.url.absoluteString < rhs.url.absoluteString
        }.prefix(Self.maxRows))
    }

    func searchItems(from records: [Record]) -> [SearchItem] {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return records.map { record in
            let url = record.url
            let host = url.host ?? url.absoluteString
            let path = url.path == "/" ? "" : url.path
            let date = Date(timeIntervalSince1970: Double(record.lastVisitMicroseconds) / 1_000_000)
            return SearchItem(
                id: "safari:" + stableID(for: url.absoluteString),
                title: record.title.isEmpty ? String((host + path).prefix(160)) : record.title,
                detail: String((host + path).prefix(100)) + " · " + formatter.string(from: date),
                url: url,
                source: .safari,
                icon: "safari",
                keywords: [host, url.absoluteString]
            )
        }
    }

    private func stableID(for text: String) -> String {
        let value = text.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { hash, byte in
            (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return String(value, radix: 16)
    }

    struct Record: Codable {
        let url: URL
        let title: String
        let lastVisitMicroseconds: Int64
    }

    private struct ExportEnvelope: Decodable {
        let history: [Visit]?

        private enum CodingKeys: String, CodingKey {
            case metadata, history
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard let metadata = try container.decodeIfPresent(Metadata.self, forKey: .metadata),
                  metadata.dataType == "history",
                  metadata.browserName == "Safari" || metadata.browserName == "Safari Technology Preview"
            else {
                history = nil
                return
            }
            do {
                history = try container.decode([Visit].self, forKey: .history)
            } catch {
                throw ImportError.damagedHistory
            }
        }

        private struct Metadata: Decodable {
            let browserName: String
            let dataType: String

            enum CodingKeys: String, CodingKey {
                case browserName = "browser_name"
                case dataType = "data_type"
            }
        }
    }

    struct Visit: Decodable {
        let url: String?
        let title: String?
        let lastVisitMicroseconds: Int64?

        enum CodingKeys: String, CodingKey {
            case url, title
            case lastVisitMicroseconds = "time_usec"
        }

        init(url: String, title: String?, lastVisitMicroseconds: Int64) {
            self.url = url
            self.title = title
            self.lastVisitMicroseconds = lastVisitMicroseconds
        }

        init(from decoder: any Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            url = try? container?.decode(String.self, forKey: .url)
            title = try? container?.decode(String.self, forKey: .title)
            lastVisitMicroseconds = try? container?.decode(Int64.self, forKey: .lastVisitMicroseconds)
        }
    }

    private enum ImportError: LocalizedError {
        case notSafariHistory, damagedHistory, damagedArchive, tooLarge, couldNotRead, archiveUnavailable

        var errorDescription: String? {
            switch self {
            case .notSafariHistory:
                "Choose a Safari export containing History, or its extracted history JSON file."
            case .damagedHistory, .damagedArchive:
                "The Safari export appears to be damaged. Export History from Safari again."
            case .tooLarge:
                "The Safari export is too large. Export only History or select one Safari profile."
            case .couldNotRead:
                "Keyline couldn’t read the Safari export."
            case .archiveUnavailable:
                "Extract the Safari ZIP and choose the history JSON file."
            }
        }
    }
}
