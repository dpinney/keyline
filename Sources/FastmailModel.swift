import Foundation

/// Keep searchable headers in memory. Only the small status value drives SwiftUI.
@MainActor
final class FastmailModel {
    struct Status {
        var username: String?
        var namespace: String?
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
            guard let account = try await fastmailStore.service.connectedAccount() else {
                if fastmail.username != nil { await applyFastmail(nil) }
                return
            }
            // Don't wait for a large header refresh before searching a saved
            // account. The service checks this namespace again before sending.
            if account.namespace != fastmail.namespace {
                if fastmail.namespace != nil { await applyFastmail(nil) }
                fastmail.username = account.username
                fastmail.namespace = account.namespace
                await updateFastmailResults(rebuildIndex: false)
            }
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
        if let snapshot, snapshot.namespace == fastmail.namespace, snapshot.username == fastmail.username, !changed,
           !fastmail.searching, fastmail.message == nil, fastmail.searchMessage == nil,
           !fastmailStore.needsToken { return }
        cancelFastmailSearch()
        fastmailStore.needsToken = false
        if snapshot == nil || (fastmail.namespace != nil && snapshot?.namespace != fastmail.namespace) {
            forgetAutomaticSearch(.fastmail)
        }
        fastmail.username = snapshot?.username
        fastmail.namespace = snapshot?.namespace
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

    func searchFastmail(learnedID: String?, allowInAll: Bool) {
        cancelFastmailSearch()
        guard let namespace = fastmail.namespace, !fastmailStore.needsToken, isGlobalSearch,
              source == .mail || source == nil, hasQuery else { return }
        let fullText = searchesFullText
        let uncached = learnedID.flatMap { fastmailStore.contains($0) ? nil : $0 }
        guard let request = FastmailSource.searchRequest(query: query, source: source,
            fullText: fullText, learnedID: uncached, allowInAll: allowInAll) else { return }
        let delay = request.text.isEmpty ? 100 : (source == nil && !fullText ? 500 : 350)
        fastmail.searching = true
        fastmailStore.task = Task { [weak self, service = fastmailStore.service] in
            defer {
                if !Task.isCancelled {
                    self?.fastmail.searching = false
                    self?.fastmailStore.task = nil
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(delay))
                let hits = try await service.search(request.text, fullText: fullText, learnedID: request.learnedID,
                                                    expectedNamespace: namespace)
                guard !Task.isCancelled, let self, fastmail.namespace == namespace else { return }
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
