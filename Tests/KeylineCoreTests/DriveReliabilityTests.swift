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
        let body: String

        init(_ path: String, page: String? = nil, status: Int = 200, _ body: String) {
            self.path = path
            self.page = page
            self.status = status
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
