#if os(macOS)
import CryptoKit
import Foundation

@MainActor
final class SpotlightFileSearch {
    struct Result: Sendable {
        let items: [SearchItem]
        let partial: Bool
    }

    func search(_ query: String, fullText: Bool) async throws -> Result {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return Result(items: [], partial: false) }
        guard terms.count <= 24, query.utf8.count <= 1_024 else { throw SearchError.queryTooLong }

        let filename = Self.predicate(matching: terms, attribute: NSMetadataItemFSNameKey)
        let predicate: NSPredicate
        if fullText {
            let content = Self.predicate(matching: terms, attribute: "kMDItemTextContent")
            predicate = NSCompoundPredicate(orPredicateWithSubpredicates: [filename, content])
        } else {
            predicate = filename
        }

        let request = Request(predicate: predicate)
        let results = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { request.start($0) }
        } onCancel: {
            Task { @MainActor in request.cancel() }
        }
        try Task.checkCancellation()
        return results
    }

    nonisolated static func id(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
        return "spotlight:" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func item(for url: URL, isFolder: Bool, title: String? = nil) -> SearchItem {
        let normalized = url.standardizedFileURL
        return SearchItem(
            id: id(for: normalized),
            title: title ?? normalized.lastPathComponent,
            detail: (normalized.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath,
            url: url,
            source: .files,
            icon: isFolder ? "folder" : "doc"
        )
    }

    private static func predicate(matching terms: [String], attribute: String) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: terms.map {
            NSPredicate(format: "%K CONTAINS[cd] %@", attribute, $0)
        })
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
        private static let maximumResults = 160
        private static let maximumCandidates = 640

        private let query = NSMetadataQuery()
        private var observers: [NSObjectProtocol] = []
        private var timeout: Task<Void, Never>?
        private var continuation: CheckedContinuation<Result, Error>?

        init(predicate: NSPredicate) {
            query.predicate = predicate
            query.searchScopes = [NSMetadataQueryLocalComputerScope]
            query.notificationBatchingInterval = 0.075
        }

        func start(_ continuation: CheckedContinuation<Result, Error>) {
            self.continuation = continuation
            let notifications = NotificationCenter.default
            observers.append(notifications.addObserver(
                forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.finish() }
            })
            observers.append(notifications.addObserver(
                forName: .NSMetadataQueryGatheringProgress, object: query, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.query.resultCount >= Self.maximumCandidates else { return }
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
                let matches = items()
                continuation.resume(returning: Result(
                    items: matches,
                    partial: partial || (matches.count == Self.maximumResults && query.resultCount > matches.count)
                ))
            }
        }

        private func items() -> [SearchItem] {
            var results: [SearchItem] = []
            var seen = Set<String>()
            for index in 0..<min(query.resultCount, Self.maximumCandidates) {
                guard let metadata = query.result(at: index) as? NSMetadataItem,
                      let item = Self.item(from: metadata), seen.insert(item.id).inserted else { continue }
                results.append(item)
                if results.count == Self.maximumResults { break }
            }
            return results
        }

        private static func item(from metadata: NSMetadataItem) -> SearchItem? {
            let url: URL
            if let resolved = metadata.value(forAttribute: NSMetadataItemURLKey) as? URL {
                url = resolved
            } else if let path = metadata.value(forAttribute: NSMetadataItemPathKey) as? String, path.hasPrefix("/") {
                url = URL(fileURLWithPath: path)
            } else {
                return nil
            }
            guard url.isFileURL else { return nil }
            let title = (metadata.value(forAttribute: NSMetadataItemFSNameKey) as? String) ?? url.lastPathComponent
            guard !title.isEmpty else { return nil }
            let types = metadata.value(forAttribute: NSMetadataItemContentTypeTreeKey) as? [String] ?? []
            let isFolder = types.contains("public.folder") && !types.contains("com.apple.package")
            return SpotlightFileSearch.item(for: url, isFolder: isFolder, title: title)
        }
    }
}
#endif
