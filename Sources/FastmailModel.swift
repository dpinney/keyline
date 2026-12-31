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

    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
    let service = SimulatorFastmail.source() ?? FastmailSource()
    #else
    let service = FastmailSource()
    #endif
    var checkedAt: ContinuousClock.Instant?
    // A preview can finish after a page request starts, but before
    // its response arrives. Only exclude that ID from the pending page.
    private var missingDuringPage = Set<String>()
    var task: Task<Void, Never>? {
        didSet { missingDuringPage.removeAll() }
    }
    var needsToken = false
    private(set) var matches: [SearchItem] = []
    private var older: [SearchItem] = []
    private var liveIDs = Set<String>()
    // Quick Look can remove the last hit after a page has arrived.
    // Prefer its nearest surviving predecessor from the same query.
    private var anchors: [String] = []
    var nextAnchor: String? { anchors.last(where: liveIDs.contains) ?? anchors.last }
    var expanded = false
    private var recent: [SearchItem] = []
    private var ids = Set<String>()
    private(set) var index: SearchIndex?
    private var indexRevision = 0

    func contains(_ id: String) -> Bool { ids.contains(id) || liveIDs.contains(id) }

    func resetMatches() {
        matches = []
        older = []
        liveIDs = []
        expanded = false
        anchors = []
    }

    func accept(_ page: FastmailSource.Page, appending: Bool) {
        let items = page.items.filter { !missingDuringPage.contains($0.id) }
        if appending {
            // Do not reorder the ranked results when the user asks for more.
            older += items.filter { liveIDs.insert($0.id).inserted }
        } else {
            matches = items
            liveIDs = Set(matches.map(\.id))
        }
        anchors = page.anchors
    }

    func expandedResults(after ranked: [SearchItem], retaining id: String? = nil) -> [SearchItem] {
        ranked.appendingMessages(matches + older, retaining: id)
    }

    var count: Int { recent.count }

    func remove(_ missing: Set<String>) async -> Bool {
        if task != nil { missingDuringPage.formUnion(missing) }
        liveIDs.subtract(missing)
        matches.removeAll { missing.contains($0.id) }
        older.removeAll { missing.contains($0.id) }
        guard !ids.isDisjoint(with: missing) else { return false }
        return await replace(recent.filter { !missing.contains($0.id) })
    }

    func replace(_ items: [SearchItem]) async -> Bool {
        guard items != recent else { return false }
        indexRevision &+= 1
        let revision = indexRevision
        recent = items
        ids = Set(items.map(\.id))
        index = nil
        guard !items.isEmpty else { return true }
        let built = await Task.detached(priority: .userInitiated) {
            SearchIndex(items: items)
        }.value
        guard revision == indexRevision else { return false }
        index = built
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
            await applyFastmail(snapshot, replacing: true)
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

    private func applyFastmail(_ snapshot: FastmailSource.Snapshot?, replacing: Bool = false) async {
        let rows = snapshot?.items ?? []
        let sameAccount = snapshot != nil && snapshot?.namespace == fastmail.namespace
        // Retry a failed first search, but don't restart a working archive
        // or cancel a pending page when the header refresh recovers.
        let retry = !fastmail.searching && !fastmailStore.expanded && fastmailStore.matches.isEmpty &&
            (fastmail.message != nil || fastmail.searchMessage != nil)
        let resumeSearch = replacing || !sameAccount || fastmailStore.needsToken || retry
        fastmailStore.checkedAt = .now
        if !sameAccount && fastmail.namespace != nil { forgetAutomaticSearch(.fastmail) }
        if resumeSearch { cancelFastmailSearch() }
        fastmailStore.needsToken = false
        fastmail.username = snapshot?.username
        fastmail.namespace = snapshot?.namespace
        fastmail.count = rows.count
        fastmail.message = nil
        if !sameAccount { retireFastmailActions() }
        let changed = await fastmailStore.replace(rows)
        // A background refresh must preserve the user's archive page,
        // selection, and any request already in flight for this account.
        if resumeSearch {
            await updateFastmailResults(rebuildIndex: changed)
        } else if changed {
            await rebuildFastmailIndex()
        }
    }

    private func fastmailFailure(_ error: Error) async {
        fastmail.message = error.localizedDescription
        guard (error as? FastmailSource.Failure) == .unauthorized else { return }
        forgetAutomaticSearch(.fastmail)
        fastmailStore.needsToken = true
        cancelFastmailSearch()
        retireFastmailActions()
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
                await removeFastmailMessages([item.id])
                throw failure
            case .offline, .unavailable, .rateLimited:
                return "Only the message header is available. " + (failure.errorDescription ?? "")
            default: throw failure
            }
        }
    }

    private func removeFastmailMessages(_ missing: Set<String>) async {
        if await fastmailStore.remove(missing) {
            fastmail.count = fastmailStore.count
            await rebuildFastmailIndex()
        } else {
            rankFastmailResults()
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
                if !page.missingIDs.isEmpty { await removeFastmailMessages(page.missingIDs) }
                else if !page.items.isEmpty { rankFastmailResults() }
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
