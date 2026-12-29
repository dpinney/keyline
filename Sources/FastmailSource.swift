#if os(macOS) || os(iOS)
import CryptoKit
import Foundation
import Security

/// The device keeps one verified API token in Keychain. Mail metadata lives
/// only in memory. All commands below are read-only, even with a broader token.
actor FastmailSource {
    static let indexLimit = 1_000
    static let searchLimit = 60

    struct Snapshot: Sendable {
        let username: String
        let namespace: String
        let items: [SearchItem]
    }

    enum Failure: LocalizedError, Equatable {
        case token, unauthorized, keychain, busy, rateLimited, offline, unavailable, invalidResponse, query

        var errorDescription: String? {
            switch self {
            case .token: "Paste a Fastmail JMAP API token with Read-only access."
            case .unauthorized: "Fastmail denied access. Reconnect with a valid read-only JMAP API token."
            case .keychain: "Keychain couldn’t access the Fastmail token. Unlock your device and try again."
            case .busy: "Fastmail is already refreshing."
            case .rateLimited: "Fastmail is limiting requests. Try again in a minute."
            case .offline: "Fastmail is offline. Reconnect to search older messages."
            case .unavailable: "Couldn’t reach Fastmail. Check your connection and try again."
            case .invalidResponse: "Fastmail returned an unexpected response. Refresh and try again."
            case .query: "Fastmail searches accept one line of up to 512 bytes."
            }
        }
    }

    protocol TokenStore: Sendable {
        func read() throws -> Data?
        func write(_ data: Data) throws
        func delete() throws
    }

    typealias Transport = @Sendable (URLRequest) async throws -> (Int, Data)

    private struct Credentials: Codable, Sendable, CustomStringConvertible {
        let token: String
        let account: String
        let username: String
        var description: String { "FastmailCredentials(<redacted>)" }
        var namespace: String {
            let hash = SHA256.hash(data: Data(account.utf8))
            return "fastmail:" + hash.prefix(16).map { String(format: "%02x", $0) }.joined() + ":"
        }
    }

    private let store: any TokenStore
    private let transport: Transport
    private var session: Session?
    private var recent: [String: SearchItem] = [:]
    private var busy = false
    private var revision = 0
    private var denied = false
    private var retryAfter: ContinuousClock.Instant?

    init() {
        store = FastmailKeychain()
        transport = { try await FastmailHTTP.fetch($0) }
    }

    init(store: any TokenStore, transport: @escaping Transport) {
        self.store = store
        self.transport = transport
    }

    func connectedAccount() throws -> (username: String, namespace: String)? {
        guard let saved = try session?.credentials ?? stored() else { return nil }
        return (saved.username, saved.namespace)
    }

    private func stored() throws -> Credentials? {
        guard let data = try store.read() else { return nil }
        guard let value = try? JSONDecoder().decode(Credentials.self, from: data),
              Self.validToken(value.token) else { throw Failure.keychain }
        return value
    }

    private static func validToken(_ token: String) -> Bool {
        (16...4096).contains(token.utf8.count) && token.utf8.allSatisfy {
            (33...126).contains($0)
        }
    }

    func connect(token: String) async throws -> Snapshot {
        guard !busy else { throw Failure.busy }
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validToken(value) else { throw Failure.token }
        busy = true
        defer { busy = false }
        // Check both discovery and actual mail read access before replacing
        // any saved account. A failed Keychain write leaves the old one intact.
        let next = try await discover(value)
        let items = try await next.fetch(limit: Self.indexLimit, cached: [:])
        try Task.checkCancellation()
        try store.write(JSONEncoder().encode(next.credentials))
        return install(next, items: items)
    }

    func refresh() async throws -> Snapshot? {
        guard !busy else { throw Failure.busy }
        guard let saved = try session?.credentials ?? stored() else { return nil }
        try checkRate()
        busy = true
        defer { busy = false }
        do {
            let next = try await discover(saved.token)
            guard next.credentials.account == saved.account else { throw Failure.unauthorized }
            let items = try await next.fetch(limit: Self.indexLimit, cached: recent)
            try Task.checkCancellation()
            return install(next, items: items)
        } catch {
            handle(error)
            throw error
        }
    }

    private func install(_ next: Session, items: [SearchItem]) -> Snapshot {
        revision &+= 1
        session = next
        denied = false
        retryAfter = nil
        recent = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        return Snapshot(username: next.credentials.username, namespace: next.credentials.namespace, items: items)
    }

    func disconnect() throws {
        guard !busy else { throw Failure.busy }
        try store.delete()
        revision &+= 1
        denied = false
        retryAfter = nil
        session = nil
        recent.removeAll()
    }

    private func checkRate() throws {
        if let retryAfter, ContinuousClock.now < retryAfter { throw Failure.rateLimited }
    }

    private func handle(_ error: Error) {
        switch error as? Failure {
        case .unauthorized:
            denied = true
            recent.removeAll()
            revision &+= 1
        case .rateLimited:
            retryAfter = ContinuousClock.now + .seconds(60)
        default: break
        }
    }

    /// Without permission to send text, a learned remote message can still
    /// be resolved from All by its opaque identifier alone.
    static func searchRequest(query: String, source: SearchSource?, fullText: Bool,
                              learnedID: String?, allowInAll: Bool = false) -> (text: String, learnedID: String?)? {
        guard source == nil || source == .mail else { return nil }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let target = learnedID.flatMap { $0.hasPrefix("fastmail:") ? $0 : nil }
        if (source == .mail || fullText || allowInAll) && text.count >= 2 { return (text, target) }
        guard let target else { return nil }
        return ("", target)
    }

    /// An empty query retrieves a saved target by ID without sending the
    /// abbreviation. Only IDs in the current account's namespace may be used.
    func search(_ query: String, fullText: Bool, learnedID: String? = nil,
                expectedNamespace: String? = nil) async throws -> [SearchItem] {
        try Task.checkCancellation()
        guard !denied else { throw Failure.unauthorized }
        if let expectedNamespace, try connectedAccount()?.namespace != expectedNamespace {
            throw CancellationError()
        }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 512, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw Failure.query }
        let currentRevision = revision
        let cached = learnedID.flatMap { recent[$0] }
        if text.count < 2 {
            if let cached { return [cached] }
            guard learnedID != nil else { return [] }
        }
        try checkRate()
        do {
            let current: Session
            if let session { current = session }
            else {
                guard let saved = try stored() else { return [] }
                current = try await discover(saved.token)
                guard revision == currentRevision else { throw CancellationError() }
                guard current.credentials.account == saved.account else { throw Failure.unauthorized }
                session = current
            }
            if let expectedNamespace, current.credentials.namespace != expectedNamespace {
                throw CancellationError()
            }
            let learned = learnedID.flatMap { Self.emailID(from: $0, namespace: current.credentials.namespace) }
            let items = try await current.fetch(limit: Self.searchLimit, cached: recent,
                                                query: text, fullText: fullText, learned: learned)
            try Task.checkCancellation()
            guard currentRevision == revision else { throw CancellationError() }
            return items
        } catch {
            guard currentRevision == revision else { throw CancellationError() }
            handle(error)
            throw error
        }
    }

    private static let core = "urn:ietf:params:jmap:core"
    private static let mail = "urn:ietf:params:jmap:mail"

    private func discover(_ token: String) async throws -> Session {
        let endpoint = URL(string: "https://api.fastmail.com/jmap/session")!
        let info = try await Self.request(endpoint, token: token, transport: transport)
        guard let primary = info["primaryAccounts"] as? [String: Any],
              let account = primary[Self.mail] as? String, Self.validID(account) else { throw Failure.unauthorized }
        guard let username = info["username"] as? String, (1...512).contains(username.utf8.count),
              let address = info["apiUrl"] as? String, let url = Self.trustedURL(address),
              let capabilities = info["capabilities"] as? [String: Any],
              let core = capabilities[Self.core] as? [String: Any],
              let batch = core["maxObjectsInGet"] as? Int, batch > 0
        else { throw Failure.invalidResponse }
        return Session(credentials: Credentials(token: token, account: account, username: username),
                       api: url, batch: min(batch, Self.indexLimit), transport: transport)
    }

    // Fastmail advertises regional API hosts as well as its main endpoint.
    private static func trustedURL(_ address: String) -> URL? {
        guard let parts = URLComponents(string: address), parts.scheme == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              parts.query == nil, parts.fragment == nil,
              ["/jmap/api", "/jmap/api/"].contains(parts.percentEncodedPath),
              let host = parts.host?.lowercased(),
              host == "api.fastmail.com" || host == "jmap.fastmail.com" ||
                host.range(of: #"\A[a-z0-9-]+\.api\.fastmail\.com\z"#, options: .regularExpression) != nil
        else { return nil }
        return parts.url
    }

    private static func validID(_ id: String) -> Bool {
        (1...255).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func emailID(from id: String, namespace: String) -> String? {
        guard namespace.hasPrefix("fastmail:"), namespace.hasSuffix(":"), id.hasPrefix(namespace) else { return nil }
        let raw = String(id.dropFirst(namespace.count))
        return validID(raw) ? raw : nil
    }

    private static func request(_ url: URL, token: String, transport: Transport,
                                calls: [[Any]]? = nil) async throws -> [String: Any] {
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let calls {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "using": [core, mail], "methodCalls": calls
            ] as [String: Any])
        }
        do {
            let (status, data) = try await transport(request)
            try Task.checkCancellation()
            switch status {
            case 200: break
            case 401, 403: throw Failure.unauthorized
            case 429: throw Failure.rateLimited
            case 500...599: throw Failure.unavailable
            default: throw Failure.invalidResponse
            }
            guard data.count <= FastmailHTTP.limit,
                  let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw Failure.invalidResponse }
            return response
        } catch let error as Failure { throw error }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .notConnectedToInternet || error.code == .networkConnectionLost {
            try Task.checkCancellation()
            throw Failure.offline
        }
        catch {
            // Never echo a response, request, API token or search term.
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }

    private struct Session: Sendable {
        let credentials: Credentials
        let api: URL
        let batch: Int
        let transport: Transport
        private var prefix: String { credentials.namespace }

        /// Refreshes fetch the latest ID window first, then just the missing
        /// immutable headers. Remote typed searches use a JMAP result reference
        /// so the server evaluates query + header lookup in one round trip.
        func fetch(limit: Int, cached: [String: SearchItem], query: String? = nil,
                   fullText: Bool = false, learned: String? = nil) async throws -> [SearchItem] {
            let namespace = prefix
            var ids: [String] = []
            var found = cached
            if query == nil || (query?.count ?? 0) >= 2 {
                let count = min(limit, query == nil ? batch * 10 : batch)
                var args: [String: Any] = [
                    "accountId": credentials.account, "limit": count, "collapseThreads": false,
                    "sort": [["property": "receivedAt", "isAscending": false] as [String: Any]]
                ]
                if let query { args["filter"] = [(fullText ? "text" : "subject"): query] }
                var calls: [[Any]] = [["Email/query", args, "q"]]
                if query != nil {
                    let ref = ["resultOf": "q", "name": "Email/query", "path": "/ids"]
                    calls.append(get("#ids", ref))
                }
                let results = try await run(calls)
                guard let ordered = results[0]["ids"] as? [String], ordered.count <= count,
                      ordered.allSatisfy(FastmailSource.validID), Set(ordered).count == ordered.count
                else { throw Failure.invalidResponse }
                ids = ordered
                if query != nil {
                    try add(results[1], requested: ids, prefix: namespace, to: &found)
                }
            }

            if let learned, !ids.contains(learned) { ids.insert(learned, at: 0) }
            let missing = ids.filter { found[namespace + $0] == nil && (query == nil || $0 == learned) }
            for start in stride(from: 0, to: missing.count, by: batch) {
                let chunk = Array(missing[start..<min(start + batch, missing.count)])
                let result = try await run([get("ids", chunk)])
                try add(result[0], requested: chunk, prefix: namespace, to: &found)
            }
            return ids.compactMap { found[namespace + $0] }
        }

        private func get(_ key: String, _ value: Any) -> [Any] {
            let args: [String: Any] = [
                "accountId": credentials.account, key: value,
                "properties": ["id", "messageId", "subject", "from", "receivedAt"]
            ]
            return ["Email/get", args, "g"]
        }

        private func run(_ calls: [[Any]]) async throws -> [[String: Any]] {
            let response = try await FastmailSource.request(api, token: credentials.token,
                                                             transport: transport, calls: calls)
            guard let methods = response["methodResponses"] as? [[Any]] else { throw Failure.invalidResponse }
            var results: [[String: Any]] = []
            for (call, reply) in zip(calls, methods) {
                guard reply.count == 3, reply[2] as? String == call[2] as? String,
                      let fields = reply[1] as? [String: Any] else { throw Failure.invalidResponse }
                if reply[0] as? String == "error" {
                    switch fields["type"] as? String {
                    case "forbidden", "accountNotFound": throw Failure.unauthorized
                    case "rateLimit", "tooManyRequests": throw Failure.rateLimited
                    case "serverUnavailable", "serverFail": throw Failure.unavailable
                    default: throw Failure.invalidResponse
                    }
                }
                guard reply[0] as? String == call[0] as? String,
                      fields["accountId"] as? String == credentials.account else { throw Failure.invalidResponse }
                results.append(fields)
            }
            guard results.count == calls.count, methods.count == calls.count else { throw Failure.invalidResponse }
            return results
        }

        private func add(_ fields: [String: Any], requested: [String], prefix: String,
                         to found: inout [String: SearchItem]) throws {
            guard let list = fields["list"] as? [[String: Any]], list.count <= requested.count else {
                throw Failure.invalidResponse
            }
            var pending = Set(requested)
            for header in list {
                guard let id = header["id"] as? String, pending.remove(id) != nil,
                      let url = URL(string: "https://app.fastmail.com/mail/show/" + id) else {
                    throw Failure.invalidResponse
                }
                let message = (header["messageId"] as? [String])?.first.flatMap {
                    MailMessageLink.url(for: $0.hasPrefix("<") ? $0 : "<\($0)>")
                }
                let sender = (header["from"] as? [[String: Any]])?.first
                let name = clean(sender?["name"], limit: 200)
                let email = clean(sender?["email"], limit: 320)
                let day = clean(header["receivedAt"], limit: 10)
                let title = clean(header["subject"], limit: 1024)
                let detail = ["Fastmail", name.isEmpty ? email : name, day].filter { !$0.isEmpty }
                found[prefix + id] = SearchItem(id: prefix + id, title: title.isEmpty ? "(No subject)" : title,
                    detail: detail.joined(separator: " · "), url: url, source: .mail, icon: "envelope",
                    keywords: [name, email].filter { !$0.isEmpty }, mailMessageURL: message)
            }
            // A message can be deleted between query and get. Discard it
            // rather than resurrecting a cached header for a missing record.
            let notFound = fields["notFound"] as? [String] ?? []
            guard Set(notFound) == pending else { throw Failure.invalidResponse }
            for id in pending { found.removeValue(forKey: prefix + id) }
        }

        private func clean(_ raw: Any?, limit: Int) -> String {
            guard let value = raw as? String else { return "" }
            let text = String(value.unicodeScalars.prefix(limit))
            return text.split(whereSeparator: { $0.isWhitespace || $0.isNewline || $0 == "\0" }).joined(separator: " ")
        }
    }
}

private final class FastmailHTTP: NSObject, URLSessionTaskDelegate {
    static let limit = 4 * 1_024 * 1_024
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 25
        config.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration: config, delegate: FastmailHTTP(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func fetch(_ request: URLRequest) async throws -> (Int, Data) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw FastmailSource.Failure.invalidResponse }
        guard http.statusCode == 200 else {
            bytes.task.cancel()
            return (http.statusCode, Data())
        }
        var result = Data()
        for try await byte in bytes {
            guard result.count < limit else {
                bytes.task.cancel()
                throw FastmailSource.Failure.invalidResponse
            }
            result.append(byte)
        }
        return (http.statusCode, result)
    }
}

private struct FastmailKeychain: FastmailSource.TokenStore {
    private var key: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.pinney.keyline") + ".fastmail",
            kSecAttrAccount as String: "JMAP"
        ]
    }

    func read() throws -> Data? {
        var query = key
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw FastmailSource.Failure.keychain }
        return data
    }

    func write(_ data: Data) throws {
        var values: [String: Any] = [kSecValueData as String: data]
        #if os(iOS)
        values[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        var status = SecItemUpdate(key as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(values) { _, updated in updated } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw FastmailSource.Failure.keychain }
    }

    func delete() throws {
        let status = SecItemDelete(key as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw FastmailSource.Failure.keychain }
    }
}
#endif
