import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import KeylineCore

private final class MockGoogle: URLProtocol, @unchecked Sendable {
    struct Reply {
        let path: String
        let query: [String: String]
        let account: String
        let status: Int
        let json: String

        init(_ path: String, _ query: [String: String] = [:], account: String = "A", status: Int = 200, _ json: String) {
            self.path = path
            self.query = query
            self.account = account
            self.status = status
            self.json = json
        }
    }

    static let lock = NSLock()
    nonisolated(unsafe) static var queue: [Reply] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let reply = Self.queue.isEmpty ? nil : Self.queue.removeFirst()
        Self.lock.unlock()
        guard let reply, let url = request.url,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            XCTFail("Unexpected request")
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let query = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertTrue(parts.host == "www.googleapis.com" && parts.path == "/drive/v3/" + reply.path, "\(url)")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + reply.account)
        for (name, value) in reply.query {
            XCTAssertTrue(query[name] == value, "\(name) should be \(value) in \(url)")
        }
        if reply.query["pageToken"]?.contains("+") == true { XCTAssertTrue(parts.percentEncodedQuery!.contains("%2B")) }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class DriveSyncTests: XCTestCase {
    func testExplicitSearchPreservesJoinedWordsAndEmoji() async throws {
        let text = "کوه\u{200C}نورد 👩🏽‍💻"
        let about = #"{"user":{"permissionId":"acct-a"}}"#
        let files = #"{"files":[{"id":"a","name":"\#(text)","mimeType":"text/plain"}]}"#
        let terms = "fullText contains 'کوه\u{200C}نورد' and fullText contains '👩🏽‍💻'"
        MockGoogle.queue = [
            .init("about", [:], about),
            .init("files", ["q": "trashed = false and (name contains '\(text)' or (\(terms)))"], files),
            .init("about", [:], about),
            .init("files", ["q": "trashed = false and " + terms], files),
        ]
        defer { MockGoogle.queue = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockGoogle.self]
        let sync = DriveSync(session: URLSession(configuration: config))
        for fullText in [false, true] {
            let result = try await sync.search(text, fullText: fullText, snapshot: nil,
                                               expectedPermissionID: "acct-a", accessToken: "A")
            XCTAssertEqual(result.items.map(\.title), [text])
        }
        XCTAssertTrue(MockGoogle.queue.isEmpty)
        for invalid in ["a\u{202E}b", "a\u{2028}b", "a\u{200D} b", "x\nz"] {
            do {
                _ = try await sync.search(invalid, fullText: true, snapshot: nil,
                                          expectedPermissionID: "acct-a", accessToken: "A")
                XCTFail("Unexpected search")
            } catch DriveSyncError.searchQueryTooLong {}
        }
    }

    func testIndexPaginationUpdatesRecoveryAndAccountSwitch() async throws {
        let snapshotUser = #"{"user":{"permissionId":"acct-a","emailAddress":"a@example.com"}}"#
        MockGoogle.queue = [
            .init("about", [:], snapshotUser),
            .init("files/root", ["fields":"id"], #"{"id":"root-a"}"#),
            .init("changes/startPageToken", [:], #"{"startPageToken":"s+1"}"#),
            .init("files", ["corpora":"allDrives","q":"trashed = false"], #"{"nextPageToken":"f+2","files":[{"id":"folder1","name":"Projects","mimeType":"application/vnd.google-apps.folder","parents":["root-a"]},{"id":"f1","name":"Stale title","mimeType":"application/vnd.google-apps.document","parents":["folder1"]}]}"#),
            .init("files", ["corpora":"allDrives","pageToken":"f+2"], #"{"files":[{"id":"s1","name":"Shortcut","mimeType":"application/vnd.google-apps.shortcut","shortcutDetails":{"targetId":"linked","targetMimeType":"application/vnd.google-apps.spreadsheet","targetResourceKey":"key"}}]}"#),
            .init("changes", ["pageToken":"s+1"], #"{"nextPageToken":"c2","changes":[{"fileId":"f1","file":{"id":"f1","name":"Latest title","mimeType":"application/vnd.google-apps.document","parents":["folder1"]}}]}"#),
            .init("changes", ["pageToken":"c2"], #"{"newStartPageToken":"s2","changes":[{"fileId":"moved","removed":true,"file":{"id":"moved","name":"Still accessible","mimeType":"application/pdf","webViewLink":"https://drive.google.com/file/d/moved/view"}}]}"#),
            .init("about", [:], snapshotUser),
            .init("changes", ["pageToken":"s2"], #"{"newStartPageToken":"s3","changes":[{"fileId":"f1","file":{"id":"f1","name":"Latest title","mimeType":"application/vnd.google-apps.document","trashed":true}},{"fileId":"moved","removed":true}]}"#),
            .init("about", [:], snapshotUser),
            .init("changes", ["pageToken":"s3"], status: 400, #"{"error":{"errors":[{"reason":"invalid","location":"pageToken"}],"message":"Invalid Value"}}"#),
            .init("changes/startPageToken", [:], #"{"startPageToken":"s4"}"#),
            .init("files", ["corpora":"allDrives"], #"{"incompleteSearch":true,"files":[{"id":"shared","name":"From a shared drive","mimeType":"application/pdf","driveId":"team"}]}"#),
            .init("files", ["corpora":"user"], #"{"files":[{"id":"user-file","name":"User file","mimeType":"application/pdf"}]}"#),
            .init("files", ["corpora":"drive","driveId":"team"], #"{"files":[{"id":"team-file","name":"Additional team file","mimeType":"application/pdf","driveId":"team"}]}"#),
            .init("changes", ["pageToken":"s4"], #"{"newStartPageToken":"s5","changes":[]}"#),
            .init("about", [:], account: "B", #"{"user":{"permissionId":"acct-b"}}"#),
            .init("files/root", ["fields":"id"], account: "B", #"{"id":"root-b"}"#),
            .init("changes/startPageToken", [:], account: "B", #"{"startPageToken":"other1"}"#),
            .init("files", ["corpora":"allDrives"], account: "B", #"{"files":[{"id":"shared","name":"Shared to B","mimeType":"application/pdf","driveId":"team"}]}"#),
            .init("changes", ["pageToken":"other1"], account: "B", #"{"newStartPageToken":"other2","changes":[]}"#),
            .init("about", [:], account: "C", status: 401, #"{"error":{"message":"Token expired"}}"#),
        ]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockGoogle.self]
        let sync = DriveSync(session: URLSession(configuration: config))

        let initial = try await sync.sync(previous: nil, accessToken: "A")
        XCTAssertTrue(initial.count == 4 && initial.email == "a@example.com" && !initial.coverageIsPartial)
        let doc = try XCTUnwrap(initial.items.first { $0.id == "drive:acct-a:f1" })
        XCTAssertTrue(doc.title == "Latest title" && doc.detail == "Document / Projects")
        XCTAssertTrue(doc.url?.absoluteString == "https://docs.google.com/document/d/f1/edit")
        XCTAssertTrue(initial.items.first { $0.title == "Shortcut" }?.url?.absoluteString == "https://docs.google.com/spreadsheets/d/linked/edit?resourcekey=key")
        XCTAssertTrue(initial.items.first { $0.title == "Still accessible" }?.url?.absoluteString == "https://drive.google.com/file/d/moved/view")

        let restored = try JSONDecoder().decode(DriveSnapshot.self, from: JSONEncoder().encode(initial))
        let browser = restored.browser
        let myDrive = try XCTUnwrap(browser.browseRoots().first)
        XCTAssertEqual(myDrive.title, "My Drive")
        let projects = try XCTUnwrap(browser.children(of: myDrive.id).first)
        XCTAssertEqual(projects.title, "Projects")
        XCTAssertTrue(browser.containsFolder(id: projects.id))
        XCTAssertEqual(browser.children(of: projects.id), [doc])
        XCTAssertFalse(browser.containsFolder(id: doc.id))
        let delta = try await sync.sync(previous: restored, accessToken: "A")
        XCTAssertTrue(Set(delta.items.map(\.id)) == ["drive:acct-a:folder1", "drive:acct-a:s1"])
        XCTAssertTrue(delta.browser.children(of: projects.id).isEmpty)
        let reindexed = try await sync.sync(previous: delta, accessToken: "A")
        XCTAssertTrue(Set(reindexed.items.map(\.id)) == ["drive:acct-a:shared", "drive:acct-a:team-file", "drive:acct-a:user-file"])
        XCTAssertTrue(reindexed.coverageIsPartial)
        let shared = try XCTUnwrap(reindexed.browseRoots().first { $0.title == "Shared drives" })
        let team = try XCTUnwrap(reindexed.children(of: shared.id).first)
        XCTAssertEqual(Set(reindexed.children(of: team.id).map(\.title)), ["From a shared drive", "Additional team file"])

        let switched = try await sync.sync(previous: reindexed, accessToken: "B")
        XCTAssertTrue(switched.accountID == "acct-b" && switched.email == nil && switched.count == 1)
        XCTAssertTrue(switched.items.first?.id == "drive:acct-b:shared")
        do {
            _ = try await sync.sync(previous: switched, accessToken: "C")
            XCTFail("Unauthorized response should fail")
        } catch let error as DriveSyncError {
            XCTAssertTrue(error.isUnauthorized)
        }
        XCTAssertTrue(MockGoogle.queue.isEmpty)
    }

    func testLookupBeforeFirstPageVerifiesAccountAndOnlyReturnsMatchingTitles() async throws {
        let about = #"{"user":{"permissionId":"acct-a"}}"#
        let files = """
        {"files":[{"id":"a","name":"Annual O'Brien Budget","mimeType":"application/pdf"},
                  {"id":"b","name":"Unrelated Notes","mimeType":"text/plain"},
                  {"id":"c","name":"O'Brien","mimeType":"text/plain","trashed":true}]}
        """
        let expression = #"trashed = false and (name contains 'O\'Brien' or (fullText contains 'O\'Brien'))"#
        MockGoogle.queue = [
            .init("about", [:], about),
            .init("files", ["corpora":"allDrives", "q":expression], files),
            .init("about", [:], about),
            .init("files", ["q":"trashed = false and fullText contains 'quartz'"], files),
            .init("about", [:], about)
        ]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockGoogle.self]
        let sync = DriveSync(session: URLSession(configuration: config))
        let hits = try await sync.search("O'Brien", fullText: false, snapshot: nil,
                                         expectedPermissionID: "acct-a", accessToken: "A")
        XCTAssertEqual(hits.items.map(\.id), ["drive:acct-a:a"])
        XCTAssertEqual(hits.items.first?.title, "Annual O'Brien Budget")
        XCTAssertNotNil(hits.items.first?.url)
        let body = try await sync.search("quartz", fullText: true, snapshot: nil,
                                         expectedPermissionID: nil, accessToken: "A")
        XCTAssertEqual(body.items.map(\.id), ["drive:acct-a:a", "drive:acct-a:b"])
        do {
            _ = try await sync.search("private", fullText: false, snapshot: nil,
                                      expectedPermissionID: "other", accessToken: "A")
            XCTFail("A mismatched token must stop before submitting a search")
        } catch DriveSyncError.accountChanged {}
        XCTAssertTrue(MockGoogle.queue.isEmpty)
    }

    func testContentSearchEscapesTermsAndRecoversKnownSharedDrives() async throws {
        let cached = """
        {"accountID":"acct-a","updatedAt":0,"coverageIsPartial":true,"lastFullIndex":0,"cursor":"start","files":{
            "projects":{"id":"projects","name":"Projects","mimeType":"application/vnd.google-apps.folder","driveId":"team"},
            "other":{"id":"other","name":"One shared item","mimeType":"application/pdf","driveId":"external"}
        }}
        """
        let snapshot = try JSONDecoder().decode(DriveSnapshot.self, from: Data(cached.utf8))
        let query = #"trashed = false and fullText contains 'O\'Brien' and fullText contains 'c:\\plans'"#
        MockGoogle.queue = [
            .init("files", ["corpora":"allDrives", "q":query, "pageSize":"100", "supportsAllDrives":"true"], #"{"nextPageToken":"t+2","incompleteSearch":true,"files":[{"id":"one","name":"Agreement","mimeType":"application/pdf"}]}"#),
            .init("files", ["corpora":"allDrives", "q":query, "pageToken":"t+2"], #"{"files":[{"id":"trash","name":"Old agreement","mimeType":"application/pdf","trashed":true}]}"#),
            .init("files", ["corpora":"user", "q":query], #"{"files":[{"id":"one","name":"Signed agreement","mimeType":"application/pdf"}]}"#),
            .init("files", ["corpora":"drive", "q":query, "driveId":"external"], status: 403, #"{"error":{"message":"No membership"}}"#),
            .init("files", ["corpora":"drive", "q":query, "driveId":"team"], #"{"files":[{"id":"two","name":"Meeting notes","mimeType":"application/vnd.google-apps.document","parents":["projects"],"driveId":"team"}]}"#),
        ]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockGoogle.self]
        let sync = DriveSync(session: URLSession(configuration: config))

        let result = try await sync.search(#"O'Brien c:\plans"#, fullText: true, snapshot: snapshot,
                                           expectedPermissionID: "acct-a", accessToken: "A")
        XCTAssertTrue(result.coverageIsPartial)
        XCTAssertEqual(result.items.map(\.id), ["drive:acct-a:one", "drive:acct-a:two"])
        XCTAssertEqual(result.items.map(\.title), ["Signed agreement", "Meeting notes"])
        XCTAssertEqual(result.items.last?.detail, "Document / Projects")
        XCTAssertEqual(result.items.last?.url?.absoluteString, "https://docs.google.com/document/d/two/edit")
        XCTAssertTrue(MockGoogle.queue.isEmpty)
    }

    func testCrowdedSearchRanksFilenameAndKnownSharedDriveBeforeTrimming() async throws {
        let cached = """
        {"accountID":"acct-a","updatedAt":0,"coverageIsPartial":false,"lastFullIndex":0,"cursor":"start","files":{
            "prev":{"id":"prev","name":"Projects","mimeType":"application/vnd.google-apps.folder","driveId":"team"}
        }}
        """
        let snapshot = try JSONDecoder().decode(DriveSnapshot.self, from: Data(cached.utf8))
        let broad = "trashed = false and (name contains 'Budget' or (fullText contains 'Budget'))"
        let names = "trashed = false and name contains 'Budget'"
        func page(_ start: Int) -> String {
            let entries = (start..<start+100).map {
                #"{"id":"a\#($0)","name":"Notes \#($0)","mimeType":"text/plain"}"#
            }.joined(separator: ",")
            return #"{"nextPageToken":"p\#(start)","incompleteSearch":true,"files":[\#(entries)]}"#
        }
        MockGoogle.queue = [
            .init("files", ["corpora":"allDrives", "q":broad], page(0)),
            .init("files", ["corpora":"allDrives", "q":broad, "pageToken":"p0"], page(100)),
            .init("files", ["corpora":"allDrives", "q":names], #"{"files":[{"id":"z1","name":"Budget draft","mimeType":"application/pdf"}]}"#),
            .init("files", ["corpora":"user", "q":names], #"{"files":[{"id":"z1","name":"Budget draft","mimeType":"application/pdf"}]}"#),
            .init("files", ["corpora":"drive", "q":names, "driveId":"team"], #"{"files":[{"id":"z2","name":"Budget","mimeType":"text/plain","driveId":"team","parents":["prev"]}]}"#)
        ]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockGoogle.self]
        let sync = DriveSync(session: URLSession(configuration: configuration))
        let hits = try await sync.search("Budget", fullText: false, snapshot: snapshot,
                                         expectedPermissionID: "acct-a", accessToken: "A")
        XCTAssertTrue(hits.coverageIsPartial)
        XCTAssertEqual(hits.items.map(\.title), ["Budget", "Budget draft"])
        XCTAssertTrue(hits.items[0].detail.hasSuffix("Projects"))
        XCTAssertTrue(MockGoogle.queue.isEmpty)
    }

    func testSupplementalDriveFailurePreservesMatchesButNeverHidesRevocation() async throws {
        let partial = #"{"incompleteSearch":true,"files":[{"id":"z1","name":"Budget","mimeType":"text/plain"}]}"#
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockGoogle.self]
        let sync = DriveSync(session: URLSession(configuration: configuration))
        for status in [403, 401] {
            MockGoogle.queue = [
                .init("about", [:], #"{"user":{"permissionId":"acct-a"}}"#),
                .init("files", ["corpora":"allDrives"], partial),
                .init("files", ["corpora":"user"], status: status, #"{"error":{"message":"No access"}}"#)
            ]
            do {
                let hits = try await sync.search("Budget", fullText: false, snapshot: nil,
                                                 expectedPermissionID: "acct-a", accessToken: "A")
                XCTAssertEqual(status, 403)
                XCTAssertTrue(hits.coverageIsPartial)
                XCTAssertEqual(hits.items.map(\.title), ["Budget"])
            } catch let error as DriveSyncError where error.isUnauthorized {
                XCTAssertEqual(status, 401)
            }
            XCTAssertTrue(MockGoogle.queue.isEmpty)
        }
    }

    func testFolderShortcutsAndOlderOfflineCache() throws {
        let json = """
        {"accountID":"acct-a","updatedAt":0,"coverageIsPartial":false,"lastFullIndex":0,"cursor":"start","files":{
            "private-folder": {"id":"private-folder","name":"Available folder","mimeType":"application/vnd.google-apps.folder","parents":["unavailable-folder"]},
            "empty-folder": {"id":"empty-folder","name":"Folder 2","mimeType":"application/vnd.google-apps.folder","parents":["private-folder"]},
            "document": {"id":"document","name":"A document","mimeType":"application/pdf","parents":["private-folder"]},
            "folder-shortcut": {"id":"folder-shortcut","name":"Folder 10","mimeType":"application/vnd.google-apps.shortcut","parents":["private-folder"],"shortcutDetails":{"targetId":"empty-folder"}},
            "external-shortcut": {"id":"external-shortcut","name":"Missing folder","mimeType":"application/vnd.google-apps.shortcut","shortcutDetails":{"targetId":"missing-folder","targetMimeType":"application/vnd.google-apps.folder"}}
        }}
        """
        let snapshot = try JSONDecoder().decode(DriveSnapshot.self, from: Data(json.utf8))
        let browser = snapshot.browser
        let other = try XCTUnwrap(browser.browseRoots().first { $0.title == "Shared and other items" })
        XCTAssertEqual(browser.children(of: other.id).map(\.title), ["Available folder", "Missing folder"])
        let entries = browser.children(of: "drive:acct-a:private-folder")
        XCTAssertEqual(entries.map(\.title), ["Folder 2", "Folder 10", "A document"])
        XCTAssertTrue(browser.containsFolder(id: "drive:acct-a:empty-folder"))
        XCTAssertTrue(browser.containsFolder(id: "drive:acct-a:folder-shortcut"))
        XCTAssertEqual(entries[1].url?.absoluteString, "https://drive.google.com/drive/folders/empty-folder")
        XCTAssertTrue(browser.children(of: "drive:acct-a:folder-shortcut").isEmpty)
        XCTAssertFalse(browser.containsFolder(id: "drive:acct-a:external-shortcut"))
        XCTAssertFalse(browser.containsFolder(id: "drive:acct-b:private-folder"))
        XCTAssertTrue(browser.children(of: "drive:acct-b:private-folder").isEmpty)
        XCTAssertEqual(browser.currentFolder(id: other.id), other)
        XCTAssertEqual(browser.currentFolder(id: entries[1].id), entries[1])
        XCTAssertNil(browser.currentFolder(id: "drive:acct-a:external-shortcut"))
        XCTAssertNil(browser.currentFolder(id: "drive:acct-b:private-folder"))
        XCTAssertNil(browser.currentFolder(id: "drive:acct-a:document"))
        let renamed = json.replacingOccurrences(of: "Folder 10", with: "Current alias")
        let refreshed = try JSONDecoder().decode(DriveSnapshot.self, from: Data(renamed.utf8)).browser
        XCTAssertEqual(refreshed.currentFolder(id: entries[1].id)?.title, "Current alias")
    }

    func testDriveResourceKeyDoesNotReencodeTheOriginalQuery() throws {
        let payload = """
        {"accountID":"acct","updatedAt":0,"coverageIsPartial":false,"lastFullIndex":0,"cursor":"start","files":{
            "plain":{"id":"plain","name":"Plain","mimeType":"application/pdf",
                     "webViewLink":"https://docs.google.com/open?x=a%2Bb&x=c%2Fd#page=2"},
            "key":{"id":"key","name":"Key","mimeType":"application/pdf","resourceKey":"key+part&more",
                   "webViewLink":"https://docs.google.com/open?x=a%2Bb&x=c%2Fd#page=2"},
            "unsafe":{"id":"unsafe","name":"Unsafe","mimeType":"application/pdf",
                      "webViewLink":"https://example@drive.google.com/bad"},
            "other":{"id":"other","name":"Other","mimeType":"application/pdf","resourceKey":"doc-key",
                     "webViewLink":"https://example.org/view?x=a%2Bb"}
        }}
        """
        let snapshot = try JSONDecoder().decode(DriveSnapshot.self, from: Data(payload.utf8))
        let urls = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.title, $0.url?.absoluteString ?? "") })
        XCTAssertEqual(urls["Plain"], "https://docs.google.com/open?x=a%2Bb&x=c%2Fd#page=2")
        XCTAssertEqual(urls["Key"], "https://docs.google.com/open?x=a%2Bb&x=c%2Fd&resourcekey=key%2Bpart%26more#page=2")
        XCTAssertEqual(urls["Unsafe"], "https://drive.google.com/open?id=unsafe")
        XCTAssertEqual(urls["Other"], "https://example.org/view?x=a%2Bb")
    }

    func testDriveLinksKeepResourceKeysWithTheCorrectTarget() throws {
        let json = """
        {"accountID":"acct","updatedAt":0,"coverageIsPartial":false,"lastFullIndex":0,"cursor":"start","files":{
            "doc":{"id":"doc","name":"Plan","mimeType":"application/vnd.google-apps.document","resourceKey":"doc-key",
                   "webViewLink":"https://docs.google.com/document/d/doc/edit?usp=sharing#heading=h.1"},
            "link":{"id":"link","name":"Plan link","mimeType":"application/vnd.google-apps.shortcut",
                    "resourceKey":"link-key","shortcutDetails":{"targetId":"doc"}},
            "external":{"id":"external","name":"Remote link","mimeType":"application/vnd.google-apps.shortcut",
                        "resourceKey":"local-only","shortcutDetails":{"targetId":"other"}},
            "remote":{"id":"remote","name":"Unindexed sheet","mimeType":"application/vnd.google-apps.shortcut",
                      "webViewLink":"https://drive.google.com/open?id=remote&resourcekey=shortcut-key",
                      "shortcutDetails":{"targetId":"sheet","targetMimeType":"application/vnd.google-apps.spreadsheet",
                                         "targetResourceKey":"sheet-key"}},
            "pdf":{"id":"pdf","name":"Notes","mimeType":"application/pdf","resourceKey":"secondary",
                   "webViewLink":"https://drive.google.com/file/d/pdf/view?resourcekey=original&usp=sharing"}
        }}
        """
        let snapshot = try JSONDecoder().decode(DriveSnapshot.self, from: Data(json.utf8))
        let links = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.title, $0.url?.absoluteString ?? "") })
        XCTAssertEqual(links["Plan"], "https://docs.google.com/document/d/doc/edit?usp=sharing&resourcekey=doc-key#heading=h.1")
        XCTAssertEqual(links["Plan link"], links["Plan"])
        XCTAssertEqual(links["Remote link"], "https://drive.google.com/open?id=other")
        XCTAssertEqual(links["Unindexed sheet"], "https://docs.google.com/spreadsheets/d/sheet/edit?resourcekey=sheet-key")
        XCTAssertEqual(links["Notes"], "https://drive.google.com/file/d/pdf/view?resourcekey=original&usp=sharing")
    }
}
