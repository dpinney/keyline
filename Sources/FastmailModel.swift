import Foundation

/// Keep the searchable index out of SwiftUI. Publish only the small status value.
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

    #if DEBUG && targetEnvironment(simulator) && os(iOS)
    let service = SimulatorFastmail.source() ?? FastmailSource()
    #else
    let service = FastmailSource()
    #endif
    var checkedAt: ContinuousClock.Instant?
    var task: Task<Void, Never>?
    var needsToken = false
    private(set) var matches: [SearchItem] = []
    private var older: [SearchItem] = []
    private var liveIDs = Set<String>()
    private(set) var nextAnchor: String?
    var expanded = false
    private var recent: [SearchItem] = []
    private var ids = Set<String>()
    private(set) var index: SearchIndex?

    func contains(_ id: String) -> Bool { ids.contains(id) || liveIDs.contains(id) }

    func resetMatches() {
        matches = []
        older = []
        liveIDs = []
        expanded = false
        nextAnchor = nil
    }

    func accept(_ page: FastmailSource.Page, appending: Bool) {
        if appending {
            // Do not reorder the ranked results when the user asks for more.
            older += page.items.filter { liveIDs.insert($0.id).inserted }
        } else {
            matches = page.items
            liveIDs = Set(matches.map(\.id))
        }
        nextAnchor = page.nextAnchor
    }

    func expandedResults(after ranked: [SearchItem]) -> [SearchItem] {
        let visible = Set(ranked.map(\.id))
        return (ranked + (matches + older).filter { !visible.contains($0.id) }).uniqueMessages()
    }

    func remove(_ id: String) async -> Bool {
        liveIDs.remove(id)
        matches.removeAll { $0.id == id }
        older.removeAll { $0.id == id }
        return await replace(recent.filter { $0.id != id })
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
    // Tab clears live results. Authorize an older hit against the active
    // account even before the first page of recent headers has arrived.
    func canResolveFastmail(_ id: String) -> Bool {
        guard !fastmailStore.needsToken, let namespace = fastmail.namespace else { return false }
        return FastmailSource.emailID(from: id, namespace: namespace) != nil
    }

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
                if let saved = try await fastmailStore.service.cachedSnapshot(), saved.namespace == account.namespace {
                    await applyFastmail(saved)
                } else {
                    fastmail.username = account.username
                    fastmail.namespace = account.namespace
                    await updateFastmailResults(rebuildIndex: false)
                }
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
        forgetAutomaticSearch(.fastmail)
        fastmailStore.needsToken = true
        cancelFastmailSearch()
        let changed = await fastmailStore.replace([])
        fastmail.count = 0
        await updateFastmailResults(rebuildIndex: changed)
    }

    func fastmailPreview(_ item: SearchItem) async throws -> String {
        guard let namespace = fastmail.namespace, canResolveFastmail(item.id) else { throw CancellationError() }
        do {
            let text = try await fastmailStore.service.preview(item.id, expectedNamespace: namespace)
            guard fastmail.namespace == namespace, canResolveFastmail(item.id) else { throw CancellationError() }
            return text
        } catch let failure as FastmailSource.Failure {
            guard fastmail.namespace == namespace else { throw CancellationError() }
            switch failure {
            case .unauthorized:
                await fastmailFailure(failure)
                throw failure
            case .missing:
                let changed = await fastmailStore.remove(item.id)
                if changed { fastmail.count = max(0, fastmail.count - 1) }
                await updateFastmailResults(rebuildIndex: changed)
                throw failure
            case .offline, .unavailable, .rateLimited:
                return "Showing the saved header only. " + (failure.errorDescription ?? "")
            default: throw failure
            }
        }
    }

    func cancelFastmailSearch() {
        fastmailStore.task?.cancel()
        fastmailStore.task = nil
        fastmailStore.resetMatches()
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
        requestFastmailPage(request.text, learnedID: request.learnedID, namespace: namespace,
                            fullText: fullText, delay: delay)
    }

    var hasMoreFastmail: Bool {
        guard isGlobalSearch, !fastmail.searching else { return false }
        if fastmailStore.nextAnchor != nil { return true }
        guard !fastmailStore.expanded, !fastmailStore.matches.isEmpty else { return false }
        return fastmailStore.expandedResults(after: results).count > results.count
    }

    func moreFastmail() {
        guard hasMoreFastmail, let namespace = fastmail.namespace, !fastmailStore.needsToken else { return }
        if !fastmailStore.expanded {
            let count = results.count
            fastmailStore.expanded = true
            rankFastmailResults()
            if results.count > count { return }
        }
        guard let anchor = fastmailStore.nextAnchor else { return }
        requestFastmailPage(query, learnedID: nil, namespace: namespace, fullText: searchesFullText,
                            delay: 0, anchor: anchor)
    }

    private func requestFastmailPage(_ text: String, learnedID: String?, namespace: String, fullText: Bool,
                                     delay: Int, anchor: String? = nil) {
        fastmail.searchMessage = nil
        fastmail.searching = true
        fastmailStore.task = Task { [weak self, service = fastmailStore.service] in
            defer {
                if !Task.isCancelled {
                    self?.fastmail.searching = false
                    self?.fastmailStore.task = nil
                }
            }
            do {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                let page = try await service.page(text, fullText: fullText, learnedID: learnedID,
                                                 expectedNamespace: namespace, after: anchor)
                guard !Task.isCancelled, let self, fastmail.namespace == namespace else { return }
                fastmailStore.accept(page, appending: anchor != nil)
                if !page.items.isEmpty { rankFastmailResults() }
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
