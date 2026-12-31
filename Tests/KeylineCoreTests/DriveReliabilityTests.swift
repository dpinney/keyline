import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import KeylineCore

private actor DrivePreviews {
    private(set) var snapshots: [DriveSnapshot] = []
    func record(_ snapshot: DriveSnapshot) { snapshots.append(snapshot) }
}

private final class DriveRefreshStub: URLProtocol, @unchecked Sendable {
    struct Reply {
        let path: String
        let page: String?
        let status: Int
        let failure: URLError.Code?
        let body: String

        init(_ path: String, page: String? = nil, status: Int = 200, failure: URLError.Code? = nil, _ body: String = "") {
            self.path = path
            self.page = page
            self.status = status
            self.failure = failure
            self.body = body
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var queues: [String: [Reply]] = [:]

    static func install(_ replies: [Reply], token: String) {
        lock.lock()
        defer { lock.unlock() }
        queues["Bearer " + token] = replies
    }

    static func verify(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        XCTAssertEqual(queues.removeValue(forKey: "Bearer " + token)?.count, 0)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "Authorization") ?? ""
        Self.lock.lock()
        let reply = Self.queues[key]?.isEmpty == false ? Self.queues[key]?.removeFirst() : nil
        Self.lock.unlock()
        guard let reply, let url = request.url,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            XCTFail("Unexpected request")
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        XCTAssertEqual(parts.path, "/drive/v3/" + reply.path)
        XCTAssertEqual(parts.queryItems?.first { $0.name == "pageToken" }?.value, reply.page)
        if let failure = reply.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class DriveReliabilityTests: XCTestCase {
    private let about = DriveRefreshStub.Reply("about", #"{"user":{"permissionId":"owner"}}"#)
    private let token = UUID().uuidString

    private func makeSync(_ replies: [DriveRefreshStub.Reply]) -> DriveSync {
        DriveRefreshStub.install(replies, token: token)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DriveRefreshStub.self]
        return DriveSync(session: URLSession(configuration: configuration))
    }

    func testReconnectPreservesOldCacheOnlyForVerifiedDriveIdentity() throws {
        let payload = #"""
            {"owner":"legacy-user","snapshot":{"accountID":"owner","updatedAt":0,"lastFullIndex":0,
            "cursor":"saved","coverageIsPartial":false,"files":{"a":{"id":"a","name":"Annual Plan","mimeType":"application/pdf"}}}}
            """#
        let old = try JSONDecoder().decode(DriveCache.self, from: Data(payload.utf8))
        let migrated = try XCTUnwrap(old.restored(for: "drive:owner", verifiedPermissionID: "owner"))
        XCTAssertEqual(migrated.owner, "drive:owner")
        XCTAssertEqual(migrated.snapshot.items.first?.id, "drive:owner:a")
        XCTAssertTrue(migrated.snapshot.hasSameIndex(as: old.snapshot))
        XCTAssertNil(old.restored(for: "drive:different", verifiedPermissionID: "different"))
        XCTAssertNil(old.restored(for: "other-legacy-user", verifiedPermissionID: nil))
        XCTAssertNotNil(old.restored(for: "legacy-user", verifiedPermissionID: nil))
        let provisional = try JSONDecoder().decode(DriveCache.self, from: Data(
            payload.replacingOccurrences(of: ":\"saved\"", with: ":\"\"").utf8
        ))
        XCTAssertNil(provisional.restored(for: "drive:owner", verifiedPermissionID: "owner"))
    }

    func testUnexpectedDriveIdentityStopsBeforeReadingFilesOrChanges() async throws {
        let sync = makeSync([about])
        defer { DriveRefreshStub.verify(token) }
        do {
            _ = try await sync.sync(previous: nil, accessToken: token, expectedPermissionID: "another-user") { _ in
                XCTFail("Wrong account reached the launcher")
            }
            XCTFail("Drive sync accepted a different account")
        } catch DriveSyncError.accountChanged {
            // The stub expects only about.get, with no folder or file requests.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFirstPageIsSearchableBeforeLaterPagesAndChangeReplay() async throws {
        let sync = makeSync([
            about,
            .init("files/root", #"{"id":"home"}"#),
            .init("changes/startPageToken", #"{"startPageToken":"initial"}"#),
            .init("files", #"{"nextPageToken":"second","files":[{"id":"a","name":"Working draft","mimeType":"application/pdf","parents":["home"]}]}"#),
            .init("files", page: "second", #"{"files":[{"id":"b","name":"Manual","mimeType":"application/pdf"}]}"#),
            .init("changes", page: "initial", #"{"newStartPageToken":"next","changes":[{"file":{"id":"a","name":"Final draft","mimeType":"application/pdf"}}]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let previews = DrivePreviews()
        let final = try await sync.sync(previous: nil, accessToken: token) { await previews.record($0) }
        let firstPages = await previews.snapshots
        XCTAssertEqual(firstPages.count, 1)
        let preview = try XCTUnwrap(firstPages.first)
        XCTAssertTrue(preview.isProvisional)
        XCTAssertTrue(preview.coverageIsPartial)
        XCTAssertEqual(SearchIndex(items: preview.items).search("wd").first?.title, "Working draft")
        let root = try XCTUnwrap(preview.browseRoots().first)
        XCTAssertEqual(preview.children(of: root.id), preview.items)
        XCTAssertFalse(final.isProvisional)
        XCTAssertFalse(final.coverageIsPartial)
        XCTAssertEqual(Set(final.items.map(\.title)), ["Final draft", "Manual"])
        XCTAssertFalse(final.hasSameIndex(as: preview))
    }

    func testInterruptedFirstSyncRestartsWithoutReusingPartialFiles() async throws {
        let sync = makeSync([
            about,
            .init("files/root", #"{"id":"home"}"#),
            .init("changes/startPageToken", #"{"startPageToken":"initial"}"#),
            .init("files", #"{"nextPageToken":"second","files":[{"id":"a","name":"Old","mimeType":"application/pdf"}]}"#),
            .init("files", page: "second", status: 401, #"{"error":{"message":"Authorization expired"}}"#),
            about,
            .init("changes/startPageToken", #"{"startPageToken":"new"}"#),
            .init("files", #"{"files":[{"id":"b","name":"New","mimeType":"application/pdf"}]}"#),
            .init("changes", page: "new", #"{"newStartPageToken":"complete","changes":[]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let previews = DrivePreviews()
        do {
            _ = try await sync.sync(previous: nil, accessToken: token) { await previews.record($0) }
            XCTFail("A partial first page must never be returned as a completed sync")
        } catch let error as DriveSyncError {
            XCTAssertTrue(error.isUnauthorized)
        }
        let previewsSoFar = await previews.snapshots
        let interrupted = try XCTUnwrap(previewsSoFar.first)
        XCTAssertTrue(interrupted.isProvisional)
        let final = try await sync.sync(previous: interrupted, accessToken: token)
        XCTAssertFalse(final.isProvisional)
        XCTAssertEqual(final.items.map(\.title), ["New"])
    }

    func testUnchangedRefreshAdvancesCursorAndReusesIndexUntilFolderRename() async throws {
        let sync = makeSync([
            about,
            .init("files/root", #"{"id":"home"}"#),
            .init("changes/startPageToken", #"{"startPageToken":"initial"}"#),
            .init("files", #"{"files":[{"id":"p","name":"Original","mimeType":"application/vnd.google-apps.folder","parents":["home"]},{"id":"a","name":"Draft","mimeType":"application/pdf","parents":["p"]},{"id":"b","name":"Notes","mimeType":"application/pdf","parents":["p"]}]}"#),
            .init("changes", page: "initial", #"{"newStartPageToken":"saved","changes":[]}"#),
            about,
            .init("changes", page: "saved", #"{"newStartPageToken":"next","changes":[{"file":{"id":"a","name":"Draft","mimeType":"application/pdf","parents":["p"]}},{"removed":true,"fileId":"unknown"}]}"#),
            about,
            .init("changes", page: "next", #"{"newStartPageToken":"latest","changes":[{"file":{"id":"p","name":"Renamed","mimeType":"application/vnd.google-apps.folder","parents":["home"]}}]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let first = try await sync.sync(previous: nil, accessToken: token)
        let cache = try JSONDecoder().decode(DriveSnapshot.self, from: JSONEncoder().encode(first))
        let unchanged = try await sync.sync(previous: cache, accessToken: token)
        XCTAssertTrue(unchanged.hasSameIndex(as: cache))
        let changed = try await sync.sync(previous: unchanged, accessToken: token)
        XCTAssertFalse(changed.hasSameIndex(as: unchanged))
        XCTAssertEqual(changed.items.filter { $0.detail == "PDF / Renamed" }.count, 2)
        XCTAssertEqual(cache.items.filter { $0.detail == "PDF / Original" }.count, 2)
    }

    func testInvalidChangeDoesNotAdvanceCursorOrDiscardOfflineResults() async throws {
        let invalid = [
            #"{"changeType":"file","fileId":"a","removed":false}"#,
            #"{"fileId":"a","file":{"id":"b","name":"Other","mimeType":"application/pdf"}}"#,
            #"{"changeType":"drive","removed":true}"#,
            #"{"removed":true}"#,
            #"{"fileId":"","removed":true}"#
        ]
        var replies: [DriveRefreshStub.Reply] = [
            about, .init("files/root", #"{"id":"home"}"#),
            .init("changes/startPageToken", #"{"startPageToken":"start"}"#),
            .init("files", #"{"files":[{"id":"a","name":"Offline","mimeType":"application/pdf"}]}"#),
            .init("changes", page: "start", #"{"newStartPageToken":"saved","changes":[]}"#)
        ]
        for change in invalid {
            replies += [about,
                        .init("changes", page: "saved", #"{"nextPageToken":"second","changes":[{"file":{"id":"a","name":"Partial","mimeType":"application/pdf"}}]}"#),
                        .init("changes", page: "second", #"{"newStartPageToken":"lost","changes":[\#(change)]}"#)]
        }
        replies += [about, .init("changes", page: "saved", #"{"newStartPageToken":"done","changes":[{"fileId":"a","removed":true}]}"#)]
        let sync = makeSync(replies)
        defer { DriveRefreshStub.verify(token) }
        let cache = try await sync.sync(previous: nil, accessToken: token)
        for change in invalid {
            do {
                _ = try await sync.sync(previous: cache, accessToken: token)
                XCTFail("Accepted invalid change \(change)")
            } catch DriveSyncError.invalidResponse {
                // The next attempt must start at the same saved cursor.
            }
        }
        XCTAssertEqual(cache.items.map(\.title), ["Offline"])
        let complete = try await sync.sync(previous: cache, accessToken: token)
        XCTAssertEqual(complete.count, 0)
    }

    func testRescanReusesUnchangedCatalogButReplaysChangesBeforeComparison() async throws {
        let data = Data(#"{"accountID":"owner","rootFolderID":"home","updatedAt":0,"lastFullIndex":0,"cursor":"old","coverageIsPartial":true,"files":{"a":{"id":"a","name":"Plan","mimeType":"application/pdf"}}}"#.utf8)
        let old = try JSONDecoder().decode(DriveSnapshot.self, from: data)
        let listing = DriveRefreshStub.Reply("files", #"{"files":[{"id":"a","name":"Plan","mimeType":"application/pdf"}]}"#)
        let sync = makeSync([
            about,
            .init("changes/startPageToken", #"{"startPageToken":"initial"}"#),
            listing,
            .init("changes", page: "initial", #"{"newStartPageToken":"refreshed","changes":[]}"#),
            about,
            .init("changes", page: "refreshed", status: 410, "{}"),
            .init("changes/startPageToken", #"{"startPageToken":"retry"}"#),
            listing,
            .init("changes", page: "retry", #"{"newStartPageToken":"final","changes":[{"file":{"id":"a","name":"Revised","mimeType":"application/pdf"}}]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let refreshed = try await sync.sync(previous: old, accessToken: token)
        XCTAssertTrue(refreshed.hasSameIndex(as: old))
        XCTAssertFalse(refreshed.coverageIsPartial)
        XCTAssertGreaterThan(refreshed.updatedAt, old.updatedAt)
        let revised = try await sync.sync(previous: refreshed, accessToken: token)
        XCTAssertFalse(revised.hasSameIndex(as: refreshed))
        XCTAssertEqual(revised.items.first?.title, "Revised")
    }

    func testManualRescanRecoversMissingFileWithoutAChangeEvent() async throws {
        let initial = DriveRefreshStub.Reply("files", #"{"files":[{"id":"a","name":"Budget","mimeType":"application/pdf"}]}"#)
        let sync = makeSync([
            about,
            .init("files/root", #"{"id":"home"}"#),
            .init("changes/startPageToken", #"{"startPageToken":"initial"}"#),
            initial,
            .init("changes", page: "initial", #"{"newStartPageToken":"saved","changes":[]}"#),
            about,
            .init("changes/startPageToken", #"{"startPageToken":"repair"}"#),
            .init("files", #"{"nextPageToken":"second","files":[{"id":"a","name":"Budget","mimeType":"application/pdf"}]}"#),
            .init("files", page: "second", #"{"files":[{"id":"b","name":"Budget","mimeType":"application/vnd.google-apps.spreadsheet"}]}"#),
            .init("changes", page: "repair", #"{"newStartPageToken":"repaired","changes":[]}"#),
            about,
            .init("changes", page: "repaired", #"{"newStartPageToken":"next","changes":[]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let original = try await sync.sync(previous: nil, accessToken: token)
        XCTAssertFalse(original.coverageIsPartial)
        XCTAssertEqual(original.count, 1)
        let repaired = try await sync.sync(previous: original, accessToken: token, forceFullScan: true) { _ in
            XCTFail("A repair must not replace a usable catalog with a first-page preview")
        }
        let matches = SearchIndex(items: repaired.items).search("Budget", source: .drive)
        XCTAssertEqual(Set(matches.map(\.id)), ["drive:owner:a", "drive:owner:b"])
        XCTAssertFalse(repaired.hasSameIndex(as: original))
        let next = try await sync.sync(previous: repaired, accessToken: token)
        XCTAssertTrue(next.hasSameIndex(as: repaired))
    }

    func testFutureDatedCacheRescansOnceAfterClockCorrection() async throws {
        let future = Date().addingTimeInterval(86_400).timeIntervalSinceReferenceDate
        let payload = """
            {"accountID":"owner","rootFolderID":"home","updatedAt":\(future),"lastFullIndex":\(future),
             "cursor":"saved","coverageIsPartial":false,"files":{}}
            """
        let cache = try JSONDecoder().decode(DriveSnapshot.self, from: Data(payload.utf8))
        let sync = makeSync([
            about,
            .init("changes/startPageToken", #"{"startPageToken":"scan"}"#),
            .init("files", #"{"files":[{"id":"a","name":"Plan","mimeType":"application/pdf","driveId":"team"}]}"#),
            .init("changes", page: "scan", #"{"newStartPageToken":"repaired","changes":[]}"#),
            about,
            .init("changes", page: "repaired", #"{"newStartPageToken":"next","changes":[]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let repaired = try await sync.sync(previous: cache, accessToken: token)
        XCTAssertEqual(repaired.items.map(\.title), ["Plan"])
        XCTAssertFalse(repaired.hasSameIndex(as: cache))
        let next = try await sync.sync(previous: repaired, accessToken: token)
        XCTAssertTrue(next.hasSameIndex(as: repaired))
    }

    func testPartialCoverageRetriesListingAtNextAutomaticSync() async throws {
        let sync = makeSync([
            about,
            .init("files/root", #"{"id":"home"}"#),
            .init("changes/startPageToken", #"{"startPageToken":"first"}"#),
            .init("files", #"{"incompleteSearch":true,"files":[]}"#),
            .init("files", #"{"files":[{"id":"a","name":"Plan","mimeType":"application/pdf"}]}"#),
            .init("changes", page: "first", #"{"newStartPageToken":"partial","changes":[]}"#),
            about,
            .init("changes/startPageToken", #"{"startPageToken":"retry"}"#),
            .init("files", #"{"files":[{"id":"a","name":"Plan","mimeType":"application/pdf"},{"id":"b","name":"Forecast","driveId":"team","mimeType":"application/pdf"}]}"#),
            .init("changes", page: "retry", #"{"newStartPageToken":"complete","changes":[]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let partial = try await sync.sync(previous: nil, accessToken: token)
        XCTAssertTrue(partial.coverageIsPartial)
        XCTAssertFalse(partial.isProvisional)
        XCTAssertEqual(partial.count, 1)
        let complete = try await sync.sync(previous: partial, accessToken: token)
        XCTAssertFalse(complete.coverageIsPartial)
        XCTAssertEqual(Set(complete.items.map(\.title)), ["Plan", "Forecast"])
    }

    func testLiveMatchesPreferFreshFolderAndShortcutMetadataWithoutReplacingCache() async throws {
        let cached = #"""
        {"accountID":"owner","updatedAt":0,"lastFullIndex":0,"cursor":"saved","coverageIsPartial":false,"files":{
            "root":{"id":"root","name":"Work","mimeType":"application/vnd.google-apps.folder"},
            "p":{"id":"p","name":"Old","mimeType":"application/vnd.google-apps.folder","parents":["root"]},
            "a":{"id":"a","name":"Plan","mimeType":"application/pdf","resourceKey":"old","parents":["p"]},
            "link":{"id":"link","name":"Plan shortcut","mimeType":"application/vnd.google-apps.shortcut","shortcutDetails":{"targetId":"a"}}
        }}
        """#
        let snapshot = try JSONDecoder().decode(DriveSnapshot.self, from: Data(cached.utf8))
        let page = #"""
        {"files":[
            {"id":"p","name":"Plan folder","mimeType":"application/vnd.google-apps.folder","parents":["root"]},
            {"id":"a","name":"Plan","mimeType":"application/pdf","resourceKey":"current","parents":["p"]},
            {"id":"link","name":"Plan shortcut","mimeType":"application/vnd.google-apps.shortcut","shortcutDetails":{"targetId":"a"}}
        ]}
        """#
        let sync = makeSync([.init("files", page), .init("files", page)])
        defer { DriveRefreshStub.verify(token) }
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: snapshot.items)
        for fullText in [false, true] {
            let matches = try await sync.search("Plan", fullText: fullText, snapshot: snapshot,
                                                expectedPermissionID: "owner", accessToken: token)
            let plan = try XCTUnwrap(matches.items.first { $0.title == "Plan" })
            let link = try XCTUnwrap(matches.items.first { $0.title == "Plan shortcut" })
            XCTAssertEqual(plan.detail, "PDF / Work / Plan folder")
            XCTAssertEqual(link.url, plan.url)
            XCTAssertEqual(link.url?.absoluteString, "https://drive.google.com/open?id=a&resourcekey=current")

            // Test the visible row and action target as well as the Drive response.
            // The filename stays the same while its parent and access key change.
            for scope in [nil, .drive] as [SearchSource?] {
                let before = ranking.search("Plan", source: scope, fullText: fullText)
                XCTAssertEqual(before.first { $0.id == plan.id }?.detail, "PDF / Work / Old")
                let rows = ranking.search("Plan", source: scope, fullText: fullText,
                                          contentMatches: fullText ? matches.items : [],
                                          indexedTitleMatches: fullText ? [] : matches.items, retaining: link.id)
                XCTAssertEqual(rows.filter { $0.id == plan.id }, [plan])
                XCTAssertEqual(rows.filter { $0.id == link.id }, [link])
                let selection = try XCTUnwrap(rows.first { $0.id == link.id })
                XCTAssertEqual(ActionInput(selection).link, plan.url)
                XCTAssertEqual(ranking.search("Plan", source: scope, fullText: fullText), before)
            }
        }
        XCTAssertEqual(snapshot.items.first { $0.title == "Plan" }?.detail, "PDF / Work / Old")
    }

    func testNetworkHandoffRetriesOnlyInterruptedPageAndKeepsBreadcrumbs() async throws {
        let siblings = #"{"files":[{"id":"a","name":"Plan","mimeType":"application/pdf","parents":["p"]},{"id":"b","name":"Specs","mimeType":"application/pdf","parents":["p"]}]}"#
        let sync = makeSync([
            about,
            .init("files/root", #"{"id":"home"}"#),
            .init("changes/startPageToken", #"{"startPageToken":"start"}"#),
            .init("files", #"{"nextPageToken":"page2","files":[{"id":"p","name":"Work","mimeType":"application/vnd.google-apps.folder","parents":["home"]}]}"#),
            .init("files", page: "page2", failure: .networkConnectionLost),
            .init("files", page: "page2", siblings),
            .init("changes", page: "start", #"{"newStartPageToken":"saved","changes":[]}"#),
            .init("files", siblings)
        ])
        defer { DriveRefreshStub.verify(token) }
        let previews = DrivePreviews()
        let catalog = try await sync.sync(previous: nil, accessToken: token) { await previews.record($0) }
        let pages = await previews.snapshots
        XCTAssertEqual(pages.count, 1)
        XCTAssertEqual(catalog.count, 3)
        let children = catalog.children(of: "drive:owner:p")
        XCTAssertEqual(children.map(\.detail), ["PDF / Work", "PDF / Work"])
        let matches = try await sync.search("forecast", fullText: true, snapshot: catalog, expectedPermissionID: "owner", accessToken: token)
        XCTAssertEqual(matches.items, children)
    }

    func testPersistentDisconnectStopsAfterOneRetryAndOfflineFailsImmediately() async throws {
        let sync = makeSync([
            .init("about", failure: .networkConnectionLost),
            .init("about", failure: .networkConnectionLost),
            .init("about", failure: .notConnectedToInternet)
        ])
        defer { DriveRefreshStub.verify(token) }
        for expected in [URLError.Code.networkConnectionLost, .notConnectedToInternet] {
            do {
                _ = try await sync.sync(previous: nil, accessToken: token)
                XCTFail("The network error should reach the caller")
            } catch let error as URLError {
                XCTAssertEqual(error.code, expected)
            }
        }
    }

    func testRejectedFirstListingWithdrawsPreviewAndShowsRestartedPages() async throws {
        let sync = makeSync([
            about,
            .init("files/root", #"{"id":"home"}"#),
            .init("changes/startPageToken", #"{"startPageToken":"start"}"#),
            .init("files", #"{"nextPageToken":"bad","files":[{"id":"a","name":"Old","mimeType":"application/pdf"}]}"#),
            .init("files", page: "bad", status: 400, #"{"error":{"errors":[{"reason":"invalidPageToken"}]}}"#),
            .init("files", #"{"nextPageToken":"next","files":[{"id":"b","name":"Current","mimeType":"application/pdf"}]}"#),
            .init("files", page: "next", #"{"files":[]}"#),
            .init("changes", page: "start", #"{"newStartPageToken":"complete","changes":[]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let previews = DrivePreviews()
        let final = try await sync.sync(previous: nil, accessToken: token) { await previews.record($0) }
        let pages = await previews.snapshots
        XCTAssertEqual(pages.map { $0.items.map(\.title) }, [["Old"], [], ["Current"]])
        XCTAssertTrue(pages.allSatisfy(\.isProvisional))
        XCTAssertEqual(final.items.map(\.title), ["Current"])
        XCTAssertFalse(final.isProvisional)
    }

    func testFailedContinuationDiscardsStalePagesAndKeepsOldCatalogUntilRescanFinishes() async throws {
        let data = Data(#"{"accountID":"owner","rootFolderID":"home","updatedAt":0,"lastFullIndex":0,"cursor":"old","coverageIsPartial":false,"files":{"old":{"id":"old","name":"Offline","mimeType":"application/pdf"}}}"#.utf8)
        let old = try JSONDecoder().decode(DriveSnapshot.self, from: data)
        let sync = makeSync([
            about,
            .init("changes/startPageToken", #"{"startPageToken":"snapshot"}"#),
            .init("files", #"{"nextPageToken":"invalid","files":[{"id":"a","name":"Stale","mimeType":"application/pdf"}]}"#),
            .init("files", page: "invalid", status: 400, #"{"error":{"errors":[{"reason":"invalidPageToken"}]}}"#),
            .init("files", #"{"files":[{"id":"b","name":"Current","mimeType":"application/pdf"}]}"#),
            .init("changes", page: "snapshot", #"{"newStartPageToken":"complete","changes":[]}"#)
        ])
        defer { DriveRefreshStub.verify(token) }
        let final = try await sync.sync(previous: old, accessToken: token) { _ in
            XCTFail("Background rescans must never replace the offline index with a partial page")
        }
        XCTAssertEqual(final.items.map(\.title), ["Current"])
        XCTAssertEqual(old.items.map(\.title), ["Offline"])
    }
}
