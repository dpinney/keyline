#if os(macOS)
import CryptoKit
import Foundation

enum SpotlightScope: String, CaseIterable, Sendable {
    case home, computer, off

    static let preferenceKey = "spotlightScope"

    init(defaults: UserDefaults) {
        self = defaults.string(forKey: Self.preferenceKey).flatMap(Self.init(rawValue:)) ?? .home
    }

    var label: String {
        switch self {
        case .home: "Home Folder"
        case .computer: "This Mac"
        case .off: "Off"
        }
    }

    // An empty searchScopes array would search everywhere. Off must never
    // start a request. Use the signed-in account's home, outside the sandbox.
    var searchScopes: [Any]? {
        switch self {
        case .home: [FolderCatalog.accountHome]
        case .computer: [NSMetadataQueryLocalComputerScope]
        case .off: nil
        }
    }

    func includes(_ url: URL, home: URL = FolderCatalog.accountHome) -> Bool {
        guard url.isFileURL else { return false }
        switch self {
        case .home: return FolderCatalog.relativePath(at: url, in: home) != nil
        case .computer: return true
        case .off: return false
        }
    }

    // A grant may cover all of Home or just one folder under it.
    func overlaps(_ folder: URL, home: URL = FolderCatalog.accountHome) -> Bool {
        includes(folder, home: home) || (self == .home && FolderCatalog.relativePath(at: home, in: folder) != nil)
    }
}

@MainActor
final class SpotlightFileSearch {
    struct Result: Sendable {
        let items: [SearchItem]
        let partial: Bool
    }

    private struct FileHit: Sendable {
        let url: URL
        let isFolder: Bool
    }

    private struct Batch: Sendable {
        let hits: [FileHit]
        let partial: Bool
    }

    func search(_ query: String, scope: SpotlightScope = .home) async throws -> Result {
        try Task.checkCancellation()
        guard scope != .off else { return Result(items: [], partial: false) }
        guard query.utf8.count <= 1_024 else { throw SearchError.queryTooLong }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return Result(items: [], partial: false) }
        guard terms.count <= 24 else { throw SearchError.queryTooLong }

        guard let request = Request(predicate: Self.filenamePredicate(terms), scope: scope) else {
            return Result(items: [], partial: false)
        }
        let results = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { request.start($0) }
        } onCancel: {
            Task { @MainActor in request.cancel() }
        }
        try Task.checkCancellation()
        return try await Self.rank(query, terms: terms, names: results, scope: scope)
    }

    // Only NSMetadataQuery and its metadata objects belong on the main actor.
    // Normalize URLs, hash paths and rank the full candidate set off the UI thread.
    private nonisolated static func rank(_ query: String, terms: [String], names: Batch, scope: SpotlightScope) async throws -> Result {
        let filename = SpotlightFilenameQuery(terms)
        var seen = Set<String>()
        let titles = try names.hits.compactMap { hit -> SearchItem? in
            try Task.checkCancellation()
            let url = hit.url.standardizedFileURL
            guard scope.includes(url), filename.matches(url) else { return nil }
            let row = Self.item(for: url, isFolder: hit.isFolder)
            return seen.insert(row.id).inserted ? row : nil
        }
        let ranked = SearchIndex(items: []).search(query, limit: 160, indexedTitleMatches: titles)
        try Task.checkCancellation()
        return Result(items: ranked, partial: names.partial || titles.count > ranked.count)
    }

    nonisolated static func id(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
        let digits = Array("0123456789abcdef".utf8)
        var hex: [UInt8] = []
        hex.reserveCapacity(32)
        for byte in digest.prefix(16) {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 0x0f)])
        }
        return "spotlight:" + String(decoding: hex, as: UTF8.self)
    }

    nonisolated static func item(for url: URL, isFolder: Bool) -> SearchItem {
        let normalized = url.standardizedFileURL
        return SearchItem(
            id: id(for: normalized),
            title: normalized.lastPathComponent,
            detail: (normalized.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath,
            url: url,
            source: .files,
            icon: isFolder ? "folder" : "doc"
        )
    }

    static func filenamePredicate(_ terms: [String]) -> NSPredicate {
        let clauses = terms.map { NSPredicate(format: "%K CONTAINS[cd] %@", NSMetadataItemFSNameKey, $0) }
        guard let literal = clauses.first else { return NSPredicate(value: false) }
        // NSMetadataQuery raises an Objective-C exception for a one-child AND.
        if clauses.count > 1 { return NSCompoundPredicate(andPredicateWithSubpredicates: clauses) }
        guard let key = SpotlightFilenameQuery.initials(in: terms) else { return literal }
        // "mr" should also find "Monthly Report" and "Monthly-Report". Keep
        // the wildcard anchored to a word boundary so it doesn't match "mirror".
        let initials = [" ", "-", "_"].map { separator -> NSPredicate in
            let pattern = key.map { String($0) }.joined(separator: "*" + separator) + "*"
            return NSPredicate(format: "%K LIKE[cd] %@", NSMetadataItemFSNameKey, pattern)
        }
        return NSCompoundPredicate(orPredicateWithSubpredicates: [literal] + initials)
    }

    private enum SearchError: LocalizedError {
        case queryTooLong
        case unavailable

        var errorDescription: String? {
            switch self {
            case .queryTooLong: "The Spotlight search is too long."
            case .unavailable: "Couldn’t start a Spotlight search."
            }
        }
    }

    @MainActor
    private final class Request {
        private static let maximumCandidates = 640

        private let query = NSMetadataQuery()
        private var observers: [NSObjectProtocol] = []
        private var timeout: Task<Void, Never>?
        private var continuation: CheckedContinuation<Batch, Error>?

        init?(predicate: NSPredicate, scope: SpotlightScope) {
            guard let locations = scope.searchScopes else { return nil }
            query.operationQueue = .main
            query.predicate = predicate
            query.searchScopes = locations
            query.notificationBatchingInterval = 0.075
        }

        func start(_ continuation: CheckedContinuation<Batch, Error>) {
            self.continuation = continuation
            let notifications = NotificationCenter.default
            observers.append(notifications.addObserver(
                forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main
            ) { [weak self] _ in
                // Let Spotlight return from its callback before stopping the query.
                Task { @MainActor [weak self] in self?.finish() }
            })
            observers.append(notifications.addObserver(
                forName: .NSMetadataQueryGatheringProgress, object: query, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.continuation != nil,
                          self.query.resultCount >= Self.maximumCandidates else { return }
                    self.finish(partial: true)
                }
            })
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                self?.finish(partial: true)
            }
            if !query.start() { finish(error: SearchError.unavailable) }
        }

        func cancel() {
            finish(error: CancellationError())
        }

        private func finish(error: Error? = nil, partial: Bool = false) {
            guard let continuation else { return }
            self.continuation = nil
            timeout?.cancel()
            timeout = nil
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            if query.isStarted, !query.isStopped { query.stop() }
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume(returning: Batch(
                    hits: items(), partial: partial || query.resultCount > Self.maximumCandidates
                ))
            }
        }

        private func items() -> [FileHit] {
            var results: [FileHit] = []
            for index in 0..<min(query.resultCount, Self.maximumCandidates) {
                guard let metadata = query.result(at: index) as? NSMetadataItem,
                      let item = Self.item(from: metadata) else { continue }
                results.append(item)
            }
            return results
        }

        private static func item(from metadata: NSMetadataItem) -> FileHit? {
            let url: URL
            if let resolved = metadata.value(forAttribute: NSMetadataItemURLKey) as? URL {
                url = resolved
            } else if let path = metadata.value(forAttribute: NSMetadataItemPathKey) as? String, path.hasPrefix("/") {
                url = URL(fileURLWithPath: path)
            } else {
                return nil
            }
            guard url.isFileURL else { return nil }
            guard !url.lastPathComponent.isEmpty else { return nil }
            let types = metadata.value(forAttribute: NSMetadataItemContentTypeTreeKey) as? [String] ?? []
            let isFolder = types.contains("public.folder") && !types.contains("com.apple.package")
            return FileHit(url: url, isFolder: isFolder)
        }
    }
}
#endif
