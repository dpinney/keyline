import Foundation
import PDFKit
import ZIPFoundation

actor LocalTextSearch {
    struct Result: Sendable {
        let items: [SearchItem]
        let partial: Bool
    }

    private enum Format {
        case text, pdf, word

        init?(filename: String) {
            let name = filename.lowercased()
            let fileExtension = (name as NSString).pathExtension
            switch fileExtension {
            case "pdf": self = .pdf
            case "docx": self = .word
            default:
                guard Self.textExtensions.contains(fileExtension) || Self.textFilenames.contains(name) else { return nil }
                self = .text
            }
        }

        var maximumBytes: Int {
            switch self {
            case .text: 2 * 1_024 * 1_024
            case .pdf, .word: 8 * 1_024 * 1_024
            }
        }

        private static let textExtensions: Set<String> = [
            "txt", "text", "md", "markdown", "rst", "csv", "tsv", "log", "json", "xml", "html", "htm",
            "yaml", "yml", "toml", "ini", "conf", "swift", "py", "js", "ts", "css", "sql", "sh"
        ]
        private static let textFilenames: Set<String> = ["readme", "license", "makefile"]
    }

    private struct Document {
        let text: String
        let partial: Bool
    }

    private struct Stamp: Equatable {
        let url: URL
        let modificationDate: Date?
        let bytes: Int
    }

    private struct CachedFile {
        let stamp: Stamp
        let document: Document
        let cost: Int
        var used: UInt64
    }

    private static let resourceKeys: Set<URLResourceKey> = [
        .fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
    ]
    private static let maximumCacheBytes = 24 * 1_024 * 1_024
    private static let maximumReadBytes = 48 * 1_024 * 1_024
    private static let maximumMatches = 64
    private static let maximumPDFPages = 160
    private static let maximumPDFCharacters = 500_000
    private static let maximumWordXMLBytes = 4 * 1_024 * 1_024
    private var cache: [String: CachedFile] = [:]
    private var cachedBytes = 0
    private var sequence: UInt64 = 0

    func search(
        query: String,
        items: [SearchItem],
        resolve: @Sendable (String) async throws -> AppleFolderFile
    ) async throws -> Result {
        let terms = Self.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return Result(items: [], partial: false) }

        let deadline = ContinuousClock.now + .seconds(2)
        var remainingBytes = Self.maximumReadBytes
        var matches: [SearchItem] = []
        var partial = false
        for item in items {
            try Task.checkCancellation()
            guard item.source == .files, !item.isFolder, let format = Format(filename: item.title) else { continue }
            guard ContinuousClock.now < deadline, remainingBytes > 0 else {
                partial = true
                break
            }
            do {
                let file = try await resolve(item.id)
                try Task.checkCancellation()
                let (document, limited) = try read(file, id: item.id, format: format, budget: &remainingBytes)
                partial = partial || limited
                guard let document else { continue }
                partial = partial || document.partial
                if terms.allSatisfy({ document.text.contains($0) }) {
                    matches.append(item)
                    if matches.count == Self.maximumMatches {
                        partial = true
                        break
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                partial = true
            }
        }
        return Result(items: matches, partial: partial)
    }

    func clear() {
        cache.removeAll()
        cachedBytes = 0
    }

    private func read(
        _ file: AppleFolderFile, id: String, format: Format, budget: inout Int
    ) throws -> (Document?, Bool) {
        let scoped = file.rootURL.startAccessingSecurityScopedResource()
        defer { if scoped { file.rootURL.stopAccessingSecurityScopedResource() } }

        let metadata = try file.fileURL.resourceValues(forKeys: Self.resourceKeys)
        guard metadata.isRegularFile == true, metadata.isSymbolicLink != true,
              let size = metadata.fileSize, size >= 0 else { return (nil, false) }
        // Providers other than iCloud can expose a normal name and file size
        // for a dataless item. Never fetch it for a per-keystroke search.
        guard metadata.ubiquitousItemDownloadingStatus != .notDownloaded,
              AppleFolderFile.hasLocalData(file.fileURL) else { return (nil, true) }
        guard size <= format.maximumBytes else { return (nil, true) }
        let stamp = Stamp(url: file.fileURL, modificationDate: metadata.contentModificationDate, bytes: size)
        sequence &+= 1
        if let cached = cache[id], cached.stamp == stamp, stamp.modificationDate != nil {
            cache[id]?.used = sequence
            return (cached.document, false)
        }

        guard size <= budget else { return (nil, true) }
        let maximum = min(format.maximumBytes, budget)
        guard let bytes = try coordinatedRead(file, maximum: maximum) else { return (nil, true) }
        budget -= bytes.count
        guard let document = try Self.extract(bytes, as: format) else { return (nil, true) }
        let normalized = Document(text: Self.fold(document.text), partial: document.partial)
        save(normalized, stamp: stamp, id: id)
        return (normalized, false)
    }

    private func coordinatedRead(_ file: AppleFolderFile, maximum: Int) throws -> Data? {
        guard file.contains(file.fileURL) else { return nil }
        var coordinationError: NSError?
        var outcome: Swift.Result<Data?, Error>?
        NSFileCoordinator().coordinate(
            readingItemAt: file.fileURL, options: .withoutChanges, error: &coordinationError
        ) { readable in
            outcome = Swift.Result {
                try Task.checkCancellation()
                guard file.contains(readable), AppleFolderFile.hasLocalData(readable) else { return nil }
                let metadata = try readable.resourceValues(forKeys: Self.resourceKeys)
                guard metadata.isRegularFile == true, metadata.isSymbolicLink != true,
                      metadata.ubiquitousItemDownloadingStatus != .notDownloaded,
                      let count = metadata.fileSize, count <= maximum else { return nil }
                let handle = try FileHandle(forReadingFrom: readable)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: maximum + 1) ?? Data()
                return bytes.count <= maximum ? bytes : nil
            }
        }
        if let coordinationError { throw coordinationError }
        return try outcome?.get()
    }

    private func save(_ document: Document, stamp: Stamp, id: String) {
        if let replaced = cache.removeValue(forKey: id) { cachedBytes -= replaced.cost }
        let cost = document.text.utf8.count + 1_024
        while cachedBytes + cost > Self.maximumCacheBytes,
              let oldest = cache.min(by: { $0.value.used < $1.value.used })?.key,
              let removed = cache.removeValue(forKey: oldest) {
            cachedBytes -= removed.cost
        }
        guard cost <= Self.maximumCacheBytes else { return }
        cache[id] = CachedFile(stamp: stamp, document: document, cost: cost, used: sequence)
        cachedBytes += cost
    }

    private static func fold(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    private static func extract(_ bytes: Data, as format: Format) throws -> Document? {
        try Task.checkCancellation()
        switch format {
        case .text:
            let hasUTF16BOM = bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF])
            let text = String(data: bytes, encoding: hasUTF16BOM ? .utf16 : .utf8)
            return text.map { Document(text: $0, partial: false) }
        case .pdf:
            guard let pdf = PDFDocument(data: bytes), !pdf.isLocked else { return nil }
            var text = ""
            var remaining = maximumPDFCharacters
            for index in 0..<min(pdf.pageCount, maximumPDFPages) {
                try Task.checkCancellation()
                guard let page = pdf.page(at: index)?.string else { continue }
                let excerpt = page.prefix(remaining)
                text += excerpt
                text += "\n"
                remaining -= excerpt.count
                if remaining == 0 { return Document(text: text, partial: true) }
            }
            return Document(text: text, partial: pdf.pageCount > maximumPDFPages)
        case .word:
            let archive = try Archive(data: bytes, accessMode: .read)
            guard let entry = archive["word/document.xml"], entry.type == .file else { return nil }
            guard entry.uncompressedSize <= UInt64(maximumWordXMLBytes) else {
                return Document(text: "", partial: true)
            }
            var xml = Data()
            let checksum = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard chunk.count <= maximumWordXMLBytes - xml.count else { throw CocoaError(.fileReadTooLarge) }
                xml.append(chunk)
            }
            guard checksum == entry.checksum, UInt64(xml.count) == entry.uncompressedSize else { return nil }
            let reader = WordDocumentText()
            let parser = XMLParser(data: xml)
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            parser.delegate = reader
            guard parser.parse() else { return nil }
            return Document(text: reader.text, partial: false)
        }
    }
}

private final class WordDocumentText: NSObject, XMLParserDelegate {
    private(set) var text = ""
    private var insideRun = false
    private var outputBytes = 0

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        // Office's XML parts use no custom entities.
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "t": insideRun = true
        case "tab", "br": text += " "
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideRun else { return }
        outputBytes += string.utf8.count
        if outputBytes <= 4 * 1_024 * 1_024 {
            text += string
        } else {
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        switch elementName {
        case "t": insideRun = false
        case "p": text += "\n"
        default: break
        }
    }
}
