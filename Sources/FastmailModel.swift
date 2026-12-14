import Foundation

/// Keep searchable headers in memory. Only the small status value drives SwiftUI.
@MainActor
final class FastmailModel {
    struct Status {
        var username: String?
        var count = 0
        var busy = false
        var searching = false
        var message: String?
        var searchMessage: String?
    }

    let service = FastmailSource()
    var checkedAt: ContinuousClock.Instant?
    var task: Task<Void, Never>?
    var needsToken = false
    var matches: [SearchItem] = []
    private var recent: [SearchItem] = []
    private var ids = Set<String>()
    private(set) var index: SearchIndex?

    func contains(_ id: String) -> Bool { ids.contains(id) || matches.contains { $0.id == id } }

    // Older messages need not occupy the recent header window. Verify the
    // account namespace before accepting a learned ID from the other device.
    func canResolve(_ id: String) -> Bool {
        guard id.hasPrefix("fastmail:"), let example = recent.first?.id,
              let end = example.lastIndex(of: ":") else { return false }
        return id.hasPrefix(String(example[...end]))
    }

    func replace(_ items: [SearchItem]) async -> Bool {
        guard items != recent else { return false }
        index = items.isEmpty ? nil : await Task.detached(priority: .userInitiated) {
            SearchIndex(items: items)
        }.value
        recent = items
        ids = Set(items.map(\.id))
        return true
    }
}

extension LauncherModel {
    func connectFastmail(token: String) async -> Bool {
        guard !fastmail.busy else { return false }
        fastmail.busy = true
        defer { fastmail.busy = false }
        do {
            // Validate the replacement before discarding the current account.
            let snapshot = try await fastmailStore.service.connect(token: token)
            await applyFastmail(snapshot)
            return true
        } catch {
            fastmail.message = error.localizedDescription
            return false
        }
    }

    func disconnectFastmail() async {
        guard !fastmail.busy else { return }
        fastmail.busy = true
        defer { fastmail.busy = false }
        do {
            try await fastmailStore.service.disconnect()
            await applyFastmail(nil)
        } catch {
            fastmail.message = error.localizedDescription
        }
    }

    func refreshFastmail(force: Bool = false) async {
        guard !fastmail.busy else { return }
        let now = ContinuousClock.now
        if !force, let last = fastmailStore.checkedAt, now - last < .seconds(300) { return }
        fastmailStore.checkedAt = now
        fastmail.busy = true
        defer { fastmail.busy = false }
        do {
            let username = try await fastmailStore.service.connectedUsername()
            guard username != nil else {
                if fastmail.username != nil { await applyFastmail(nil) }
                return
            }
            fastmail.username = username
            let snapshot = try await fastmailStore.service.refresh()
            await applyFastmail(snapshot)
        } catch is CancellationError {
            fastmailStore.checkedAt = nil
        } catch {
            await fastmailFailure(error)
        }
    }

    private func applyFastmail(_ snapshot: FastmailSource.Snapshot?) async {
        let rows = snapshot?.items ?? []
        let changed = await fastmailStore.replace(rows)
        fastmailStore.checkedAt = ContinuousClock.now
        // A periodic refresh with unchanged headers should not dislodge a
        // selected archive hit. In-flight searches need a new session.
        if let snapshot, snapshot.username == fastmail.username, !changed,
           !fastmail.searching, fastmail.message == nil, fastmail.searchMessage == nil,
           !fastmailStore.needsToken { return }
        cancelFastmailSearch()
        fastmailStore.needsToken = false
        fastmail.username = snapshot?.username
        fastmail.count = rows.count
        fastmail.message = nil
        await updateFastmailResults(rebuildIndex: changed)
    }

    private func fastmailFailure(_ error: Error) async {
        fastmail.message = error.localizedDescription
        guard (error as? FastmailSource.Failure) == .unauthorized else { return }
        fastmailStore.needsToken = true
        cancelFastmailSearch()
        let changed = await fastmailStore.replace([])
        fastmail.count = 0
        await updateFastmailResults(rebuildIndex: changed)
    }

    func cancelFastmailSearch() {
        fastmailStore.task?.cancel()
        fastmailStore.task = nil
        fastmailStore.matches = []
        if fastmail.searching { fastmail.searching = false }
        if fastmail.searchMessage != nil { fastmail.searchMessage = nil }
    }

    /// All searches recent subjects on-device. Send a title query only in
    /// the Mail filter. Resolve older learned targets by opaque ID alone.
    func searchFastmail(learnedID: String?) {
        cancelFastmailSearch()
        guard fastmail.username != nil, !fastmailStore.needsToken, isGlobalSearch,
              source == .mail || source == nil, hasQuery else { return }
        let fullText = searchesFullText
        let uncached = learnedID.flatMap { fastmailStore.contains($0) ? nil : $0 }
        guard let request = FastmailSource.searchRequest(query: query, source: source,
            fullText: fullText, learnedID: uncached) else { return }
        fastmail.searching = true
        fastmailStore.task = Task { [weak self, service = fastmailStore.service] in
            defer {
                if !Task.isCancelled {
                    self?.fastmail.searching = false
                    self?.fastmailStore.task = nil
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(request.learnedID == nil ? 350 : 100))
                let hits = try await service.search(request.text, fullText: fullText, learnedID: request.learnedID)
                guard !Task.isCancelled, let self else { return }
                fastmailStore.matches = hits
                if !hits.isEmpty { rankFastmailResults() }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                if (error as? FastmailSource.Failure) == .unauthorized {
                    await fastmailFailure(error)
                } else {
                    fastmail.searchMessage = error.localizedDescription
                }
            }
        }
    }
}
