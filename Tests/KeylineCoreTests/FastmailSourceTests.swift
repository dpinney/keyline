#if os(macOS) || os(iOS)
import Foundation
import XCTest
@testable import KeylineCore

final class FastmailSourceTests: XCTestCase {
    private let token = "fixture-token-read-only"
    private let account = "uExample"
    private let regionalAPI = "https://phl.api.fastmail.com/jmap/api/"

    // Each test owns its fixture. Only the source actor mutates token data.
    private final class MemoryStore: FastmailSource.TokenStore, @unchecked Sendable {
        var data: Data?
        var refuseWrites = false
        func read() -> Data? { data }
        func write(_ value: Data) throws {
            if refuseWrites { throw FastmailSource.Failure.keychain }
            data = value
        }
        func delete() { data = nil }
    }

    private actor MockHTTP {
        private var replies: [(Int, Data)]
        private(set) var sent: [URLRequest] = []

        init(_ replies: [(Int, Data)]) { self.replies = replies }

        func send(_ request: URLRequest) throws -> (Int, Data) {
            sent.append(request)
            guard !replies.isEmpty else {
                XCTFail("Unexpected network request")
                throw FastmailSource.Failure.unavailable
            }
            return replies.removeFirst()
        }
    }

    private func source(_ server: MockHTTP, _ store: MemoryStore = MemoryStore()) -> FastmailSource {
        FastmailSource(store: store) { try await server.send($0) }
    }

    private func json(_ value: [String: Any]) throws -> (Int, Data) {
        (200, try JSONSerialization.data(withJSONObject: value))
    }

    private func session(_ url: String? = nil, batch: Int = 500) throws -> (Int, Data) {
        try json([
            "capabilities": ["urn:ietf:params:jmap:core": ["maxObjectsInGet": batch]],
            "primaryAccounts": ["urn:ietf:params:jmap:mail": account],
            "apiUrl": url ?? regionalAPI, "username": "alex@example.com"
        ])
    }

    private func query(_ ids: [String]) -> [Any] {
        ["Email/query", ["accountId": account, "ids": ids] as [String: Any], "q"]
    }

    private func headers(_ ids: [String], absent: [String] = []) -> [Any] {
        let messages: [[String: Any]] = ids.map { id in
            ["id": id, "subject": "  Survey \r\n Report \(id)", "receivedAt": "2026-01-02T14:04:00Z",
             "messageId": ["\(id)@example.org"], "from": [["name": "Quasar", "email": "mail@example.org"]]]
        }
        return ["Email/get", ["accountId": account, "list": messages, "notFound": absent] as [String: Any], "g"]
    }

    private func reply(_ calls: [Any]...) throws -> (Int, Data) {
        try json(["methodResponses": calls])
    }

    private func calls(_ request: URLRequest) throws -> [[Any]] {
        let data = try XCTUnwrap(request.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(fields["using"] as? [String], ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"])
        return try XCTUnwrap(fields["methodCalls"] as? [[Any]])
    }

    private func args(_ request: URLRequest, _ index: Int = 0) throws -> [String: Any] {
        let rows = try calls(request)
        return try XCTUnwrap(rows[index][1] as? [String: Any])
    }

    func testRefreshPreservesQueryOrderBatchesAndFetchesOnlyNewHeaders() async throws {
        let server = try MockHTTP([
            session(batch: 2), reply(query(["M1", "M2", "M3"])),
            reply(headers(["M2", "M1"])), reply(headers(["M3"])),
            session(batch: 2), reply(query(["M4", "M2"])), reply(headers(["M4"]))
        ])
        let service = source(server)
        let first = try await service.connect(token: " \(token)\n")
        XCTAssertEqual(first.username, "alex@example.com")
        XCTAssertEqual(first.items.map(\.title), ["Survey Report M1", "Survey Report M2", "Survey Report M3"])
        let row = try XCTUnwrap(first.items.first)
        XCTAssertTrue(row.id.hasPrefix("fastmail:"))
        XCTAssertFalse(row.id.contains("alex"))
        XCTAssertEqual(row.url?.absoluteString, "https://app.fastmail.com/mail/show/M1")
        XCTAssertEqual(row.mailMessageURL, MailMessageLink.url(for: "<M1@example.org>"))
        XCTAssertTrue(row.detail.contains("2026-01-02"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains(token))
        let index = SearchIndex(items: [row])
        XCTAssertTrue(index.search("quasar").isEmpty)
        XCTAssertEqual(index.search("quasar", source: .mail, fullText: true), [row])
        let learned = try await service.search("", fullText: false, learnedID: row.id)
        XCTAssertEqual(learned, [row])
        let update = try await service.refresh()
        XCTAssertEqual(update?.items.map(\.title), ["Survey Report M4", "Survey Report M2"])
        XCTAssertEqual(update?.items.last?.id, first.items[1].id)

        let sent = await server.sent
        XCTAssertEqual(sent.count, 7)
        for request in sent {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + token)
            if request.httpMethod == "GET" {
                XCTAssertEqual(request.url?.absoluteString, "https://api.fastmail.com/jmap/session")
            } else {
                XCTAssertEqual(request.url?.absoluteString, regionalAPI)
                for call in try calls(request) {
                    XCTAssertTrue(["Email/query", "Email/get"].contains(call[0] as? String ?? ""))
                }
            }
        }
        XCTAssertNil(try args(sent[1])["filter"])
        XCTAssertEqual(try args(sent[2])["ids"] as? [String], ["M1", "M2"])
        XCTAssertEqual(try args(sent[3])["ids"] as? [String], ["M3"])
        XCTAssertEqual(try args(sent[6])["ids"] as? [String], ["M4"])
        XCTAssertEqual(try args(sent[2])["properties"] as? [String], ["id", "messageId", "subject", "from", "receivedAt"])
    }

    func testAllSearchRemainsLocalAndOnlyPermittedScopesSendText() {
        let target = "fastmail:account:M1"
        XCTAssertNil(FastmailSource.searchRequest(query: "private", source: nil, fullText: false, learnedID: nil))
        XCTAssertNil(FastmailSource.searchRequest(query: "test", source: .drive, fullText: true, learnedID: target))
        XCTAssertNil(FastmailSource.searchRequest(query: "a", source: .mail, fullText: false, learnedID: "mail:local:12"))
        XCTAssertNil(FastmailSource.searchRequest(query: "  ", source: .mail, fullText: true, learnedID: target))
        let opaque = FastmailSource.searchRequest(query: "private", source: nil, fullText: false, learnedID: target)
        XCTAssertEqual(opaque?.text, "")
        XCTAssertEqual(opaque?.learnedID, target)
        XCTAssertEqual(FastmailSource.searchRequest(query: " test ", source: .mail, fullText: false, learnedID: nil)?.text, "test")
        XCTAssertEqual(FastmailSource.searchRequest(query: "public", source: nil, fullText: true, learnedID: nil)?.text, "public")
        XCTAssertEqual(FastmailSource.searchRequest(query: " report ", source: nil, fullText: false,
                                                   learnedID: nil, allowInAll: true)?.text, "report")
        XCTAssertNil(FastmailSource.searchRequest(query: "r", source: nil, fullText: false,
                                                 learnedID: nil, allowInAll: true))
        XCTAssertNil(FastmailSource.searchRequest(query: "report", source: .files, fullText: false,
                                                 learnedID: nil, allowInAll: true))
    }

    func testAutomaticSubjectSearchRequiresTheConsentingAccount() async throws {
        let server = try MockHTTP([
            session(), reply(query([])), reply(query(["M3"]), headers(["M3"]))
        ])
        let service = source(server)
        let snapshot = try await service.connect(token: token)
        XCTAssertFalse(snapshot.namespace.isEmpty)
        XCTAssertFalse(snapshot.namespace.contains(snapshot.username))
        let active = try await service.connectedAccount()
        XCTAssertEqual(active?.namespace, snapshot.namespace)
        do {
            _ = try await service.search("private", fullText: false, expectedNamespace: "other")
            XCTFail("An account switch must cancel a pending search")
        } catch is CancellationError {}
        let before = await server.sent
        XCTAssertEqual(before.count, 2)
        let result = try await service.search("Survey", fullText: false, expectedNamespace: snapshot.namespace)
        XCTAssertEqual(result.map(\.title), ["Survey Report M3"])
        let id = try XCTUnwrap(result.first?.id)
        XCTAssertEqual(FastmailSource.emailID(from: id, namespace: snapshot.namespace), "M3")
        for wrong in ["fastmail:other:M3", snapshot.namespace, id + "/bad", id + ":more"] {
            XCTAssertNil(FastmailSource.emailID(from: wrong, namespace: snapshot.namespace))
        }
        let sent = await server.sent
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(try args(sent[2])["filter"] as? [String: String], ["subject": "Survey"])
    }

    func testOfflineIsDifferentFromAServiceFailure() async throws {
        for code in [URLError.Code.notConnectedToInternet, .networkConnectionLost, .timedOut] {
            let service = FastmailSource(store: MemoryStore()) { _ in throw URLError(code) }
            do {
                _ = try await service.connect(token: token)
                XCTFail("A failed connection cannot return an empty mailbox")
            } catch let error as FastmailSource.Failure {
                XCTAssertEqual(error, code == .timedOut ? .unavailable : .offline)
            }
        }
    }

    func testSubjectAndTextUseSingleRequestAndLearnedIDFetchesNoQuery() async throws {
        let server = try MockHTTP([
            session(), reply(query([])),
            reply(query(["M10"]), headers(["M10"])),
            reply(query(["M11"]), headers(["M11"])),
            reply(headers(["M10"])), reply(headers([], absent: ["M10"]))
        ])
        let service = source(server)
        _ = try await service.connect(token: token)
        let title = try await service.search("Survey", fullText: false)
        let id = try XCTUnwrap(title.first?.id)
        let text = try await service.search("nuclear", fullText: true)
        XCTAssertEqual(text.first?.title, "Survey Report M11")
        let learned = try await service.search("", fullText: false, learnedID: id)
        XCTAssertEqual(learned, title)
        let deleted = try await service.search("", fullText: false, learnedID: id)
        XCTAssertTrue(deleted.isEmpty)
        for wrong in ["fastmail:different:M10", id + "/abc", "mail:local:1"] {
            let hits = try await service.search("", fullText: false, learnedID: wrong)
            XCTAssertTrue(hits.isEmpty)
        }
        let sent = await server.sent
        XCTAssertEqual(sent.count, 6)
        XCTAssertEqual(try args(sent[2])["filter"] as? [String: String], ["subject": "Survey"])
        XCTAssertEqual(try args(sent[3])["filter"] as? [String: String], ["text": "nuclear"])
        XCTAssertEqual(try args(sent[3], 1)["#ids"] as? [String: String],
                       ["resultOf": "q", "name": "Email/query", "path": "/ids"])
        XCTAssertEqual(try args(sent[4])["ids"] as? [String], ["M10"])
        XCTAssertNil(try args(sent[4])["filter"])
    }

    func testRejectsUnexpectedDiscoveryHostsAndUnrequestedMessageIDs() async throws {
        for url in ["http://api.fastmail.com/jmap/api/", "https://api.fastmail.com.example.org/jmap/api/",
                    "https://other.example.org@api.fastmail.com/jmap/api/", "https://api.fastmail.com:8443/jmap/api/",
                    "https://api.fastmail.com/jmap/upload/", "https://api.fastmail.com/jmap/api/?redirect=evil"] {
            let server = try MockHTTP([session(url)])
            let service = source(server)
            do { _ = try await service.connect(token: token); XCTFail("Accepted invalid endpoint") }
            catch { XCTAssertEqual(error as? FastmailSource.Failure, .invalidResponse) }
            let count = await server.sent.count
            XCTAssertEqual(count, 1)
        }
        for responses in try [
            [session(), reply(query(["M1"]), headers([]))],
            [session(), reply(query(["M1", "M1"]))],
            [session(), reply(query(["../invalid"]))],
            [session(), reply(query(["M1"])), reply(headers(["M2"]))]
        ] {
            let store = MemoryStore()
            let service = source(MockHTTP(responses), store)
            do { _ = try await service.connect(token: token); XCTFail("Accepted invalid response") }
            catch { XCTAssertEqual(error as? FastmailSource.Failure, .invalidResponse) }
            XCTAssertNil(store.data)
        }
    }

    func testReplacementRequiresMailReadAndSuccessfulStorageAndRevokeStopsQueries() async throws {
        let server = try MockHTTP([
            session(), reply(query([])),
            session(), reply(["error", ["type": "forbidden", "description": token], "q"]),
            session(), reply(query([])),
            (401, Data(token.utf8))
        ])
        let store = MemoryStore()
        let service = source(server, store)
        _ = try await service.connect(token: token)
        let previous = try XCTUnwrap(store.data)
        do { _ = try await service.connect(token: token + "-replacement"); XCTFail("Missing mail access") }
        catch {
            XCTAssertEqual(error as? FastmailSource.Failure, .unauthorized)
            XCTAssertFalse(error.localizedDescription.contains(token))
        }
        store.refuseWrites = true
        do { _ = try await service.connect(token: token + "-replacement"); XCTFail("Storage denied") }
        catch { XCTAssertEqual(error as? FastmailSource.Failure, .keychain) }
        XCTAssertEqual(store.data, previous)
        let restored = source(server, store)
        let username = try await restored.connectedAccount()?.username
        XCTAssertEqual(username, "alex@example.com")
        for _ in 0...1 {
            do { _ = try await restored.search("mail", fullText: false); XCTFail("Revoked token") }
            catch { XCTAssertEqual(error as? FastmailSource.Failure, .unauthorized) }
        }
        try await restored.disconnect()
        let reset = try await restored.refresh()
        XCTAssertNil(reset)
        XCTAssertNil(store.data)
        let count = await server.sent.count
        XCTAssertEqual(count, 7)
    }

    func testThrottleAndInputValidationSuppressUnnecessaryTraffic() async throws {
        let server = try MockHTTP([session(), reply(query([])), (429, Data())])
        let service = source(server)
        do { _ = try await service.connect(token: token + "\nmalformed"); XCTFail("Invalid token") }
        catch { XCTAssertEqual(error as? FastmailSource.Failure, .token) }
        _ = try await service.connect(token: token)
        for bad in ["invalid\nquery", String(repeating: "x", count: 513)] {
            do { _ = try await service.search(bad, fullText: true); XCTFail("Invalid search") }
            catch { XCTAssertEqual(error as? FastmailSource.Failure, .query) }
        }
        for _ in 0...1 {
            do { _ = try await service.search("mail", fullText: false); XCTFail("Throttled") }
            catch { XCTAssertEqual(error as? FastmailSource.Failure, .rateLimited) }
        }
        let count = await server.sent.count
        XCTAssertEqual(count, 3)
    }
}
#endif
