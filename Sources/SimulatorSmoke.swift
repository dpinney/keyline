#if targetEnvironment(simulator) && os(iOS)
import Foundation
import os

// The same two timing boundaries are used in optimized and Debug simulator
// builds. Only durations are logged. No measurement code ships on a device.
@MainActor
enum SimulatorFocus {
    private static var start: TimeInterval?
    private static var attempt: TimeInterval?
    private(set) static var launchMilliseconds: Double?

    static func appStarted() { start = ProcessInfo.processInfo.systemUptime }

    static func willFocus() {
        if start != nil, attempt == nil { attempt = ProcessInfo.processInfo.systemUptime }
    }

    static func didFocus() {
        let now = ProcessInfo.processInfo.systemUptime
        if let start, let attempt {
            let elapsed = (now - start) * 1000
            launchMilliseconds = elapsed
            self.start = nil
            let log = Logger(subsystem: "org.pinney.keyline", category: "SearchFocus")
            let message = String(format: "First focus %.1f ms, field ready %.1f ms, responder %.1f ms",
                                 elapsed, (attempt - start) * 1000, (now - attempt) * 1000)
            log.notice("\(message, privacy: .public)")
        }
    }
}
#endif

#if DEBUG && targetEnvironment(simulator) && os(iOS)
import Contacts
import EventKit

@MainActor
enum SimulatorSmoke {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // The smoke script creates and later deletes this named simulator. Never
    // add fixtures to a developer's regular simulator or a signed phone build.
    static func preparePlanning(_ model: LauncherModel) async {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Keyline-large-Debug-") == true,
              CNContactStore.authorizationStatus(for: .contacts) == .authorized,
              EKEventStore.authorizationStatus(for: .event) == .fullAccess,
              EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
            model.smokeStatus = "Disposable simulator grants missing"
            return
        }
        do {
            let contact = CNMutableContact()
            contact.givenName = "Alpine Wren"
            contact.emailAddresses = [
                CNLabeledValue(label: CNLabelWork, value: "work@example.invalid" as NSString),
                CNLabeledValue(label: CNLabelHome, value: "home@example.invalid" as NSString)
            ]
            let request = CNSaveRequest()
            request.add(contact, toContainerWithIdentifier: nil)
            try CNContactStore().execute(request)
            await model.reloadContacts()
            model.launchSearch("alpine wren")
            try await waitUntil { model.selected?.source == .contacts }
            model.smokeStatus = "Planning"
        } catch {
            model.smokeStatus = error.localizedDescription
        }
    }

    static func run(_ model: LauncherModel) async {
        do {
            try await waitUntil { SimulatorFocus.launchMilliseconds != nil }
            model.smokeTiming = try await CloudSmoke.run(model)
            model.smokeStatus = "Passed"
        } catch {
            model.smokeStatus = String(describing: error)
        }
    }

    private static func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(message: "Timed out waiting for search or navigation")
    }
}

#endif

#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import Foundation
import os

/// The same in-memory accounts exercise both native launchers. Never open a
/// browser, create a record, touch a real mailbox or copy data to the clipboard.
@MainActor
enum CloudSmoke {
    enum Failure: Error {
        case setup, scope, drive, resolve, tab, selection, browse, recipient, archive, fullText, timeout
    }

    static func run(_ model: LauncherModel) async throws -> String {
        let environment = ProcessInfo.processInfo.environment
        guard environment["KEYLINE_UI_DRIVE"] == "online",
              environment["KEYLINE_UI_FASTMAIL"] == "archive",
              model.driveCount == 1, model.fastmail.count == 1 else { throw Failure.setup }
        let sources = SettingsGroup.allCases.flatMap(\.panes).compactMap { pane -> SearchSource? in
            if case .source(let source) = pane { return source }
            return nil
        }
        guard sources == SearchSource.accounts, sources.count == 5, !model.needsSourceSetup else { throw Failure.scope }

        model.launchSearch()
        let timing = try await model.measureEdits(["j", "ju", "jun", "juni", "junip", "junipe", "juniper"])
        guard Set(model.results.map(\.source)) == [.drive, .mail],
              model.manualOnlineSources == [.drive, .mail] else { throw Failure.resolve }

        model.source = .drive
        try await settle(model)
        guard let file = model.results.first(where: { $0.title == "Juniper Roadmap" }),
              model.results.count == 2, model.results.allSatisfy({ $0.source == .drive }) else { throw Failure.drive }

        for (name, expected) in [("open", SendChoice.SubjectAction.open), ("preview", .quickLook)] {
            guard model.beginSend(file) else { throw Failure.tab }
            model.editorText = name
            try await settle(model)
            var target: SearchItem?
            guard let row = model.selected, model.activateNavigationItem(row, onSubject: { action, origin in
                if action == expected { target = origin }
            }) else { throw Failure.tab }
            try await settle(model)
            guard target == file, model.isGlobalSearch, model.query == "juniper",
                  model.selected?.id == file.id else { throw Failure.selection }
        }

        model.reset()
        model.toggleBrowse()
        try await settle(model)
        guard model.browsing, model.selected?.title == "My Drive", model.enterFolder() else { throw Failure.browse }
        try await settle(model)
        // Refresh in the action list, then cancel back into a newer folder snapshot.
        guard model.selected?.title == "Juniper Budget", model.beginSend() else { throw Failure.browse }
        try await settle(model)
        await model.refreshDrive(immediate: true)
        guard model.cancelSend() else { throw Failure.browse }
        try await settle(model)
        guard model.selected?.title == "Juniper Forecast" else { throw Failure.browse }

        // A full fixture scan restores the original screenshot and search inputs.
        await model.refreshDrive(force: true)
        guard model.selected?.title == "Juniper Budget", model.goBack() else { throw Failure.browse }
        try await settle(model)
        guard model.browseAtRoot, model.enterFolder() else { throw Failure.browse }
        try await settle(model)
        guard model.selected?.title == "Juniper Budget", model.goBack(), model.goBack() else { throw Failure.browse }

        model.source = .mail
        model.query = "juniper"
        try await settle(model)
        guard model.hasMoreFastmail, model.results.count == 2 else { throw Failure.archive }
        model.moreFastmail()
        try await settle(model)
        model.move(model.results.count)
        // A header refresh recovering from an outage must not restart paging.
        model.fastmail.message = FastmailSource.Failure.unavailable.localizedDescription
        await model.refreshFastmail(force: true)
        try await settle(model)
        guard let message = model.selected, message.title == "Juniper Archive",
              try await model.fastmailPreview(message).contains("field notes"),
              model.beginSend(message) else { throw Failure.archive }
        model.editorText = "clipboard"
        try await settle(model)
        guard model.selected?.id == "send:clipboard", model.cancelSend() else { throw Failure.tab }

        model.source = .drive
        model.query = "nebulamint"
        try await settle(model)
        guard model.results.isEmpty else { throw Failure.fullText }
        model.toggleFullText()
        try await settle(model)
        guard model.selected?.title == "Juniper Budget" else { throw Failure.fullText }
        model.launchSearch("juniper")
        guard !model.searchesFullText, model.source == nil, !model.lookupInProgress else { throw Failure.scope }
        return timing
    }

    private static func settle(_ model: LauncherModel) async throws {
        for _ in 0..<300 {
            if !model.navigationLoading && !model.lookupInProgress { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.timeout
    }
}

/// A two-row page makes the archive boundary easy to exercise in XCTest.
/// Only this simulator's service receives the transport and in-memory store.
enum SimulatorFastmail {
    private struct Store: FastmailSource.TokenStore {
        func read() throws -> Data? {
            Data(#"{"account":"demo","username":"launcher@example.invalid","token":"fixture-read-only-123"}"#.utf8)
        }
        func write(_ data: Data) throws { throw FastmailSource.Failure.keychain }
        func delete() throws { throw FastmailSource.Failure.keychain }
    }

    static func source() -> FastmailSource? {
        guard let mode = ProcessInfo.processInfo.environment["KEYLINE_UI_FASTMAIL"],
              ["archive", "planning"].contains(mode) else { return nil }
        return FastmailSource(store: Store()) { request in
            (200, try response(request))
        }
    }

    private static func response(_ request: URLRequest) throws -> Data {
        if request.url?.path == "/jmap/session" {
            return Data(#"{"primaryAccounts":{"urn:ietf:params:jmap:mail":"demo"},"username":"launcher@example.invalid","apiUrl":"https://api.fastmail.com/jmap/api","capabilities":{"urn:ietf:params:jmap:core":{"maxObjectsInGet":2}}}"#.utf8)
        }
        guard let bytes = request.httpBody,
              let packet = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let calls = packet["methodCalls"] as? [[Any]] else { throw FastmailSource.Failure.invalidResponse }
        var replies = [[Any]]()
        var ids = [String]()
        let names = ["proofs": "Review solar proofs", "recent": "Juniper", "second": "Juniper Schedule", "older": "Juniper Archive"]
        for call in calls {
            guard call.count == 3, let args = call[1] as? [String: Any] else { throw FastmailSource.Failure.invalidResponse }
            var fields: [String: Any] = ["accountId": "demo"]
            switch call[0] as? String {
            case "Email/query":
                if let filter = args["filter"] as? [String: String] {
                    if filter["subject"]?.lowercased() == "juniper" {
                        ids = args["anchor"] as? String == "second" ? ["older"] : ["recent", "second"]
                    }
                } else {
                    ids = ProcessInfo.processInfo.environment["KEYLINE_UI_FASTMAIL"] == "planning"
                        ? ["proofs"] : ["recent"]
                }
                fields["ids"] = ids
            case "Email/get":
                let requested = args["ids"] as? [String] ?? ids
                fields["list"] = requested.map { id -> [String: Any] in
                    var item: [String: Any] = ["id": id, "subject": names[id] ?? "",
                        "receivedAt": "2026-01-02T14:04:00Z", "from": [["name": "Morgan", "email": "team@example.invalid"]]]
                    if id == "older", args["fetchTextBodyValues"] as? Bool == true {
                        item["textBody"] = [["partId": "part", "type": "text/plain"]]
                        item["bodyValues"] = ["part": ["value": "The field notes are ready for review."]]
                    }
                    return item
                }
            default: throw FastmailSource.Failure.invalidResponse
            }
            replies.append([call[0], fields, call[2]])
        }
        return try JSONSerialization.data(withJSONObject: ["methodResponses": replies])
    }
}

/// Only intercept the dedicated test session. Reject unexpected requests
/// instead of sending anything to Google. The real sync and disk cache run.
final class SimulatorDrive: URLProtocol, @unchecked Sendable {
    private static let firstRequest = OSAllocatedUnfairLock(initialState: true)
    private static let scenario = ProcessInfo.processInfo.environment["KEYLINE_UI_DRIVE"]

    private static func failOnce() -> Bool {
        firstRequest.withLock { first in
            defer { first = false }
            return first
        }
    }

    @MainActor
    static func clients() -> (GoogleAuth, DriveSync)? {
        guard let scenario, ["unindexed", "online", "offline", "other"].contains(scenario) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SimulatorDrive.self]
        let permission = scenario == "other" ? "second" : scenario == "unindexed" ? "fresh" : "sample"
        let auth = GoogleAuth.simulatedDrive(permissionID: permission) { request in
            guard request.url?.host == "oauth2.googleapis.com", request.httpMethod == "POST" else {
                throw URLError(.badServerResponse)
            }
            if scenario == "offline" && failOnce() { throw URLError(.notConnectedToInternet) }
            return (Data(#"{"access_token":"fixture","expires_in":3600,"token_type":"Bearer"}"#.utf8), 200)
        }
        return (auth, DriveSync(session: URLSession(configuration: config)))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let retryQuery = Self.scenario == "unindexed" &&
            request.url?.query?.contains("crossing") == true && Self.failOnce()
        guard Self.scenario != "other", !retryQuery else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        guard let url = request.url, url.host == "www.googleapis.com",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture",
              let body = responseBody(url),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func responseBody(_ url: URL) -> String? {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        if Self.scenario == "unindexed" {
            // The index cannot start, but an authenticated files.list query
            // can still find a document. No shared fixture cache can help.
            switch url.path {
            case "/drive/v3/about": return #"{"user":{"permissionId":"fresh"}}"#
            case "/drive/v3/files/root": return #"{"id":"root"}"#
            case "/drive/v3/files" where value("q")?.contains("name contains 'compass'") == true:
                return #"{"files":[{"id":"cold","name":"Annual Compass Plan","mimeType":"application/pdf"}]}"#
            case "/drive/v3/files" where value("q")?.contains("name contains 'crossing'") == true:
                return #"{"files":[{"id":"retry","name":"Crossing Survey","mimeType":"application/pdf"}]}"#
            default: return nil
            }
        }
        let file = #"{"id":"doc","name":"Juniper Budget","mimeType":"application/vnd.google-apps.spreadsheet","parents":["root"]}"#
        switch url.path {
        case "/drive/v3/about": return #"{"user":{"permissionId":"sample"}}"#
        case "/drive/v3/files/root": return #"{"id":"root"}"#
        case "/drive/v3/changes/startPageToken": return #"{"startPageToken":"initial"}"#
        case "/drive/v3/files":
            if Self.scenario == "online", value("q")?.contains("name contains 'juniper'") == true {
                return #"{"files":[\#(file),{"id":"new","name":"Juniper Roadmap","mimeType":"application/pdf","driveId":"team"}]}"#
            }
            guard value("q") == "trashed = false" || value("q") == "trashed = false and fullText contains 'nebulamint'" else {
                return #"{"files":[]}"#
            }
            return #"{"files":[\#(file)]}"#
        case "/drive/v3/changes" where value("pageToken") == "initial":
            return #"{"newStartPageToken":"next","changes":[]}"#
        case "/drive/v3/changes" where value("pageToken") == "next":
            let renamed = file.replacingOccurrences(of: "Budget", with: "Forecast")
            return #"{"newStartPageToken":"end","changes":[{"fileId":"doc","file":\#(renamed)}]}"#
        default: return nil
        }
    }
}
#endif
