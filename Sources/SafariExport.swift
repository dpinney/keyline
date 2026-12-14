import Foundation

#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

/// Shared, bounded access to user-selected Safari exports. File names are
/// localized. Inspect only the requested data type and never unpack to disk.
enum SafariExport {
    static let maxFileBytes = 24 * 1_024 * 1_024
    private static let maxArchiveBytes = 64 * 1_024 * 1_024
    private static let maxExpandedBytes = 64 * 1_024 * 1_024
    private static let maxArchiveEntries = 512

    static func stableID(for text: String) -> String {
        let value = text.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { hash, byte in
            (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return String(value, radix: 16)
    }

    static func write<T: Encodable>(_ records: T, to location: URL) throws {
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
    }

    static func withReadAccess<T>(to url: URL, _ read: (URL) throws -> T) throws -> T {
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

    static func readFile(at url: URL, maximum: Int = maxFileBytes) throws -> Data {
        try validateSize(of: url, maximum: maximum)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maximum + 1) ?? Data()
        guard data.count <= maximum else { throw ImportError.tooLarge }
        return data
    }

    private static func validateSize(of url: URL, maximum: Int) throws {
        guard url.isFileURL else { throw ImportError.couldNotRead }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let bytes = values.fileSize else {
            throw ImportError.couldNotRead
        }
        guard bytes <= maximum else { throw ImportError.tooLarge }
    }

    static func readArchive(at url: URL, extensions: Set<String>, consume: (Data) throws -> Void) throws {
        #if canImport(ZIPFoundation)
        try validateSize(of: url, maximum: Self.maxArchiveBytes)
        let archive = try Archive(url: url, accessMode: .read)
        var expandedBytes = 0
        for (index, entry) in archive.enumerated() {
            try Task.checkCancellation()
            guard index < Self.maxArchiveEntries else { throw ImportError.tooLarge }
            let path = entry.path
            guard entry.type == .file, extensions.contains((path as NSString).pathExtension.lowercased()),
                  !path.hasPrefix("__MACOSX/"),
                  !path.split(separator: "/").contains(where: { $0.hasPrefix(".") })
            else { continue }

            guard entry.uncompressedSize <= UInt64(Self.maxFileBytes) else { throw ImportError.tooLarge }
            var bytes = Data()
            let checksum = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard chunk.count <= Self.maxFileBytes - bytes.count,
                      chunk.count <= Self.maxExpandedBytes - expandedBytes
                else { throw ImportError.tooLarge }
                bytes.append(chunk)
                expandedBytes += chunk.count
            }
            guard checksum == entry.checksum, UInt64(bytes.count) == entry.uncompressedSize else {
                throw ImportError.damagedArchive
            }
            try consume(bytes)
        }
        #else
        throw ImportError.archiveUnavailable
        #endif
    }

    enum ImportError: LocalizedError {
        case damagedArchive, tooLarge, couldNotRead, archiveUnavailable

        var errorDescription: String? {
            switch self {
            case .damagedArchive: "This archive appears to be damaged. Export the data from Safari again."
            case .tooLarge: "This Safari export is too large. Export only the data you want to import."
            case .couldNotRead: "Keyline couldn’t read this Safari export."
            case .archiveUnavailable: "Extract the Safari ZIP and choose the individual file."
            }
        }
    }
}
