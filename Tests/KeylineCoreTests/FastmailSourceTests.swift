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

    func testExplicitSearchKeepsJoinersInSubjectAndTextFilters() async throws {
        let server = try MockHTTP([
            session(), reply(query([])), reply(query(["M10"]), headers(["M10"])),
            reply(query(["M11"]), headers(["M11"]))
        ])
        let service = source(server)
        _ = try await service.connect(token: token)
        let text = "کوه\u{200C}نورد 👩🏽‍💻"
        _ = try await service.search(text, fullText: false)
        _ = try await service.search(text, fullText: true)
        for invalid in ["a\u{202E}b", "a\u{2029}b", "a\u{200D} b", "x\nz"] {
            do { _ = try await service.search(invalid, fullText: true); XCTFail("Unexpected search") }
            catch { XCTAssertEqual(error as? FastmailSource.Failure, .query) }
        }
        let sent = await server.sent
        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(try args(sent[2])["filter"] as? [String: String], ["subject": text])
        XCTAssertEqual(try args(sent[3])["filter"] as? [String: String], ["text": text])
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
        XCTAssertNil(FastmailSource.searchRequest(query: "report", source: .contacts, fullText: false,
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

    func testEncryptedRecentHeadersRestoreOfflineAndFetchOnlyMissingIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("headers")
        let server = try MockHTTP([session(), reply(query(["M2", "M1"])), reply(headers(["M1", "M2"])),
                                   session(), reply(query(["M3", "M2"])), reply(headers(["M3"]))])
        let store = MemoryStore()
        let first = FastmailSource(store: store, cacheURL: url) { try await server.send($0) }
        let headers = try await first.connect(token: token)
        let data = try Data(contentsOf: url)
        for privateText in [token, "Survey", "Quasar", "example.org", headers.namespace] {
            XCTAssertNil(data.range(of: Data(privateText.utf8)))
        }
        let offline = FastmailSource(store: store, cacheURL: url) { _ in throw URLError(.notConnectedToInternet) }
        let saved = try await offline.cachedSnapshot()
        XCTAssertEqual(saved?.items, headers.items)
        do { _ = try await offline.refresh(); XCTFail("Expected offline") }
        catch { XCTAssertEqual(error as? FastmailSource.Failure, .offline) }
        XCTAssertEqual(try Data(contentsOf: url), data)
        let resumed = FastmailSource(store: store, cacheURL: url) { try await server.send($0) }
        _ = try await resumed.cachedSnapshot()
        let updated = try await resumed.refresh()
        XCTAssertEqual(updated?.items.map(\.title), ["Survey Report M3", "Survey Report M2"])
        let requests = await server.sent
        XCTAssertEqual(try args(requests[5])["ids"] as? [String], ["M3"])
        try await resumed.disconnect()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testStaleTokenDamagedCacheAndRevokedAccessNeverRestoreHeaders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("recent")
        let server = try MockHTTP([session(), reply(query(["private"])), reply(headers(["private"])),
                                   session(), reply(query(["new"])), reply(headers(["new"])), (401, Data())])
        let store = MemoryStore()
        let first = FastmailSource(store: store, cacheURL: file) { try await server.send($0) }
        _ = try await first.connect(token: token)
        let old = try Data(contentsOf: file)
        _ = try await first.connect(token: token + "-replacement")
        let current = try Data(contentsOf: file)
        for bytes in [old, Data("invalid".utf8)] {
            try bytes.write(to: file)
            let process = FastmailSource(store: store, cacheURL: file) { _ in XCTFail("Unexpected request"); return (400, Data()) }
            let restored = try await process.cachedSnapshot()
            XCTAssertNil(restored)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
        try current.write(to: file)
        do { _ = try await first.refresh(); XCTFail("Expected revoked token") }
        catch { XCTAssertEqual(error as? FastmailSource.Failure, .unauthorized) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let after = try await first.cachedSnapshot()
        XCTAssertNil(after)
    }

    func testArchiveUsesAnAccountScopedAnchorEvenWhenOneSubjectIsCached() async throws {
        let server = try MockHTTP([session(batch: 2), reply(query(["M3"])), reply(headers(["M3"])),
                                   reply(query(["M3", "M2"]), headers(["M2", "M3"])),
                                   reply(query(["M1"]), headers(["M1"]))])
        let service = source(server)
        let snapshot = try await service.connect(token: token)
        let first = try await service.page("Survey", fullText: false, expectedNamespace: snapshot.namespace)
        XCTAssertEqual(first.items.map(\.title), ["Survey Report M3", "Survey Report M2"])
        XCTAssertEqual(first.nextAnchor, snapshot.namespace + "M2")
        let last = try await service.page("Survey", fullText: false, expectedNamespace: snapshot.namespace, after: first.nextAnchor)
        XCTAssertNil(last.nextAnchor)
        XCTAssertEqual(last.items.first?.title, "Survey Report M1")
        do {
            _ = try await service.page("Survey", fullText: false, after: "fastmail:someone:M1")
            XCTFail("Accepted foreign anchor")
        } catch is CancellationError {}
        let requests = await server.sent
        XCTAssertEqual(requests.count, 5)
        let paging = try args(requests[4])
        XCTAssertEqual(paging["anchor"] as? String, "M2")
        XCTAssertEqual(paging["anchorOffset"] as? Int, 1)
        XCTAssertEqual(paging["collapseThreads"] as? Bool, false)
        XCTAssertNil(paging["calculateTotal"])
        XCTAssertEqual(paging["filter"] as? [String: String], ["subject": "Survey"])
        XCTAssertFalse(try args(requests[4], 1)["fetchTextBodyValues"] as? Bool ?? false)
    }

    private actor PendingPreview {
        private var suspended: CheckedContinuation<Void, Never>?

        func pause() async {
            await withCheckedContinuation { suspended = $0 }
        }

        func waitForRequest() async throws {
            for _ in 0..<200 {
                if suspended != nil { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw FastmailSource.Failure.unavailable
        }

        func resume() {
            suspended?.resume()
            suspended = nil
        }
    }

    func testRefreshKeepsPreviewButChangingCredentialsInvalidatesInFlightReply() async throws {
        for changeToken in [false, true] {
            let pending = PendingPreview()
            let server = try MockHTTP([
                session(), reply(query(["M1"])), reply(headers(["M1"])),
                reply(["Email/get", ["accountId": account,
                        "list": [["id": "M1", "preview": "One message"]]] as [String: Any], "g"]),
                session(), reply(query([]))
            ])
            let service = FastmailSource(store: MemoryStore()) { request in
                let response = try await server.send(request)
                if let body = request.httpBody, String(decoding: body, as: UTF8.self).contains("fetchTextBodyValues") {
                    await pending.pause()
                }
                return response
            }
            let snapshot = try await service.connect(token: token)
            let id = try XCTUnwrap(snapshot.items.first?.id)
            let preview = Task { try await service.preview(id, expectedNamespace: snapshot.namespace) }
            try await pending.waitForRequest()
            if changeToken { _ = try await service.connect(token: token + "-new") }
            else { _ = try await service.refresh() }
            await pending.resume()
            do {
                let text = try await preview.value
                XCTAssertFalse(changeToken)
                XCTAssertTrue(text.contains("One message"))
            } catch is CancellationError {
                XCTAssertTrue(changeToken)
            }
        }
    }

    func testSearchRemovesOnlyConfirmedMissingHeadersFromOfflineCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("header")
        let store = MemoryStore()
        let ids = ["M1", "M2", "M3"]
        let server = try MockHTTP([
            session(batch: 2), reply(query(ids)), reply(headers(["M1", "M2"])), reply(headers(["M3"])),
            reply(query(["M2", "M3"]), headers(["M2"], absent: ["M3"])),
            reply(query(["M1", "M2"]), headers([], absent: ["M1", "M2"]))
        ])
        let service = FastmailSource(store: store, cacheURL: cache) { try await server.send($0) }
        let first = try await service.connect(token: token)
        let page = try await service.page("Survey", fullText: false)
        XCTAssertEqual(page.items.map(\.id), [first.namespace + "M2"])
        XCTAssertEqual(page.missingIDs, [first.namespace + "M3"])
        XCTAssertEqual(page.nextAnchor, first.namespace + "M2")
        let offline = FastmailSource(store: store, cacheURL: cache) { _ in throw URLError(.notConnectedToInternet) }
        let restored = try await offline.cachedSnapshot()
        XCTAssertEqual(restored?.items.map(\.id), [first.namespace + "M1", first.namespace + "M2"])
        let empty = try await service.page("Survey", fullText: true)
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertEqual(empty.missingIDs, [first.namespace + "M1", first.namespace + "M2"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    func testMissingMessagesDuringRefreshStayOutOfResultsAndOfflineCache() async throws {
        for (cached, preview) in [(true, true), (false, true), (true, false), (false, false)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let cache = root.appendingPathComponent("header")
            let pending = PendingPreview()
            let store = MemoryStore()
            let missing = cached ? "M1" : "M3"
            let absent = try preview
                ? reply(headers([], absent: [missing]))
                : reply(query([missing, "M2"]), headers(["M2"], absent: [missing]))
            let newHeader = try reply(headers(["M3"]))
            let server = try MockHTTP([
                session(), reply(query(["M1", "M2"])), reply(headers(["M1", "M2"])),
                session(), reply(query(["M3", "M1", "M2"])),
                cached ? absent : newHeader, cached ? newHeader : absent,
                session(), reply(query(["M3", "M1", "M2"])), reply(headers([missing]))
            ])
            let service = FastmailSource(store: store, cacheURL: cache) { request in
                let response = try await server.send(request)
                // Delay the query for a cached ID, or the get for a new ID.
                if await server.sent.count == (cached ? 5 : 6) { await pending.pause() }
                return response
            }
            let first = try await service.connect(token: token)
            let refresh = Task { try await service.refresh() }
            try await pending.waitForRequest()
            if preview {
                do {
                    _ = try await service.preview(first.namespace + missing, expectedNamespace: first.namespace)
                    XCTFail("Expected the preview to report a missing message")
                } catch {
                    XCTAssertEqual(error as? FastmailSource.Failure, .missing)
                }
            } else {
                let page = try await service.page("Survey", fullText: false, expectedNamespace: first.namespace)
                XCTAssertEqual(page.items.map(\.id), [first.namespace + "M2"])
            }
            await pending.resume()
            let updated = try await refresh.value
            let all = ["M3", "M1", "M2"]
            let expected = all.filter { $0 != missing }.map { first.namespace + $0 }
            XCTAssertEqual(updated?.items.map(\.id), expected)
            let offline = FastmailSource(store: store, cacheURL: cache) { _ in
                XCTFail("Offline restoration must not send a request")
                throw URLError(.notConnectedToInternet)
            }
            let snapshot = try await offline.cachedSnapshot()
            XCTAssertEqual(snapshot?.items.map(\.id), expected)

            // A subsequent, independent refresh can verify access again.
            let later = try await service.refresh()
            XCTAssertEqual(later?.items.map(\.id), all.map { first.namespace + $0 })
            let requests = await server.sent
            XCTAssertEqual(requests.count, 10)
            let last = try XCTUnwrap(requests.last)
            XCTAssertEqual(try args(last)["ids"] as? [String], [missing])
        }
    }

    func testQuickLookGetsOnePlainTextMessageWithoutReadingAttachmentsOrChangingFlags() async throws {
        func message(_ id: String, htmlOnly: Bool = false) -> [Any] {
            let row: [String: Any] = [
                "id": id, "preview": "Short fallback", "to": [["email": "example@example.com"]],
                "textBody": [["partId": "1", "type": htmlOnly ? "text/html" : "text/plain"],
                             ["partId": "2", "type": "text/plain", "disposition": "attachment"]],
                "bodyValues": ["1": ["value": htmlOnly ? "<img src='remote'>" : "Only in Quick Look",
                                    "isTruncated": true] as [String: Any], "2": ["value": "Private attachment"]],
                "attachments": [["name": "Report.pdf"]]
            ]
            return ["Email/get", ["accountId": account, "list": [row]] as [String: Any], "g"]
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("header")
        let server = try MockHTTP([session(), reply(query(["M1"])), reply(headers(["M1"])),
                                   reply(message("M1")), reply(message("M1", htmlOnly: true)),
                                   reply(message("other")), reply(headers([], absent: ["M1"]))])
        let service = FastmailSource(store: MemoryStore(), cacheURL: cache) { try await server.send($0) }
        let recent = try await service.connect(token: token)
        let before = try Data(contentsOf: cache)
        let id = recent.namespace + "M1"
        do {
            _ = try await service.preview(id, expectedNamespace: "fastmail:other:")
            XCTFail("Accepted foreign message")
        } catch is CancellationError {}
        let text = try await service.preview(id, expectedNamespace: recent.namespace)
        XCTAssertTrue(text.contains("Only in Quick Look"))
        XCTAssertTrue(text.contains("Report.pdf"))
        XCTAssertTrue(text.contains("Open in Fastmail"))
        XCTAssertFalse(text.contains("Private attachment"))
        let html = try await service.preview(id, expectedNamespace: recent.namespace)
        XCTAssertFalse(html.contains("<img"))
        XCTAssertTrue(html.contains("Short fallback"))
        XCTAssertEqual(before, try Data(contentsOf: cache))
        do {
            _ = try await service.preview(id, expectedNamespace: recent.namespace)
            XCTFail("Accepted wrong message")
        } catch { XCTAssertEqual(error as? FastmailSource.Failure, .invalidResponse) }
        do {
            _ = try await service.preview(id, expectedNamespace: recent.namespace)
            XCTFail("Accepted missing message")
        } catch { XCTAssertEqual(error as? FastmailSource.Failure, .missing) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        let sent = await server.sent
        XCTAssertEqual(sent.count, 7)
        for request in sent.dropFirst(3) {
            let methods = try calls(request)
            XCTAssertEqual(methods.count, 1)
            XCTAssertEqual(methods.first?.first as? String, "Email/get")
            let parameters = try args(request)
            XCTAssertEqual(parameters["ids"] as? [String], ["M1"])
            XCTAssertEqual(parameters["fetchTextBodyValues"] as? Bool, true)
            XCTAssertEqual(parameters["maxBodyValueBytes"] as? Int, 65_536)
            XCTAssertNil(parameters["fetchHTMLBodyValues"])
        }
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
