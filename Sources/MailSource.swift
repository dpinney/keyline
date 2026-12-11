import CryptoKit
import Foundation
import Network
import Security

actor MailSource {
    static let indexLimit = 1_000
    static let searchLimit = 60

    private var sessionCredentials: MailCredentials?
    private var busy = false

    func connect(username: String, appPassword: String) async throws -> MailSnapshot {
        guard !busy else { throw MailSourceError.busy }
        let credentials = MailCredentials(
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: appPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        busy = true
        defer { busy = false }
        let items = try await Self.loadInbox(credentials)
        try Task.checkCancellation()
        let saved = MailKeychain.store(credentials)
        sessionCredentials = saved ? nil : credentials
        return snapshot(credentials, items: items, saved: saved)
    }

    func refresh() async throws -> MailSnapshot? {
        guard !busy else { throw MailSourceError.busy }
        guard let credentials = try sessionCredentials ?? MailKeychain.read() else { return nil }
        busy = true
        defer { busy = false }
        let items = try await Self.loadInbox(credentials)
        try Task.checkCancellation()
        return snapshot(credentials, items: items, saved: sessionCredentials == nil)
    }

    func searchText(_ query: String) async throws -> [SearchItem] {
        try Task.checkCancellation()
        guard let credentials = try sessionCredentials ?? MailKeychain.read() else { return [] }
        return try await Self.loadInbox(credentials, search: IMAPWire.textSearch(query))
    }

    func disconnect() throws {
        guard !busy else { throw MailSourceError.busy }
        try MailKeychain.delete()
        sessionCredentials = nil
    }

    func connectedUsername() -> String? {
        sessionCredentials?.username ?? (try? MailKeychain.read())?.username
    }

    private func snapshot(_ credentials: MailCredentials, items: [SearchItem], saved: Bool) -> MailSnapshot {
        MailSnapshot(username: credentials.username, items: items, updatedAt: Date(), credentialsPersisted: saved)
    }

    private static func loadInbox(
        _ credentials: MailCredentials, search: IMAPWire.SearchCommand? = nil
    ) async throws -> [SearchItem] {
        let username = try IMAPWire.quote(credentials.username)
        let password = try IMAPWire.quote(credentials.password)
        let split = credentials.username.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard !split[0].isEmpty, split.count == 1 || !split[1].isEmpty else {
            throw MailSourceError.credentialsRequired
        }
        let shortUsername = try IMAPWire.quote(String(split[0]))
        let accountID = SHA256.hash(data: Data(credentials.username.lowercased().utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()

        var session = InboxSession(timeoutSeconds: search == nil ? 45 : 15)
        let connection = session.connection
        connection.start(queue: session.queue)
        defer { connection.cancel() }
        return try await withTaskCancellationHandler {
            try await session.readInbox(
                username: username, shortUsername: shortUsername, password: password,
                accountID: accountID, search: search
            )
        } onCancel: {
            connection.cancel()
        }
    }
}

private struct MailCredentials: Codable, Sendable {
    let username: String
    let password: String
}

private enum MailKeychain {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.pinney.keyline") + ".icloud-mail",
            kSecAttrAccount as String: "iCloud Mail",
        ]
    }

    static func read() throws -> MailCredentials? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw MailSourceError.keychain(status) }
        return try JSONDecoder().decode(MailCredentials.self, from: data)
    }

    static func store(_ credentials: MailCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        let changed = [kSecValueData as String: data] as CFDictionary
        let status = SecItemUpdate(query as CFDictionary, changed)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var added = query
        added[kSecValueData as String] = data
        #if os(iOS)
        added[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        return SecItemAdd(added as CFDictionary, nil) == errSecSuccess
    }

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound { throw MailSourceError.keychain(status) }
    }
}

private struct InboxSession {
    let queue = DispatchQueue(label: "keyline.icloud-mail")
    let connection: NWConnection = {
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        let parameters = NWParameters(tls: options, tcp: .init())
        return NWConnection(host: "imap.mail.me.com", port: 993, using: parameters)
    }()
    private let deadline: DispatchTime
    private var parser = IMAPResponseParser()
    private var serverClosed = false
    private var tagNumber = 0
    private var receivedBytes = 0

    init(timeoutSeconds: Int) {
        deadline = .now() + .seconds(timeoutSeconds)
    }

    mutating func readInbox(
        username: String, shortUsername: String, password: String, accountID: String, search: IMAPWire.SearchCommand?
    ) async throws -> [SearchItem] {
        let greeting = try await nextResponse()
        switch greeting.status(for: "*") {
        case .ok:
            do {
                _ = try await command("LOGIN \(shortUsername) \(password)", login: true)
            } catch MailSourceError.loginRejected where username != shortUsername {
                _ = try await command("LOGIN \(username) \(password)", login: true)
            }
        case .preauth:
            break
        default:
            throw MailSourceError.unexpectedResponse
        }

        let selected = try await command("EXAMINE INBOX")
        guard let count = selected.compactMap(\.exists).last,
              let validity = selected.compactMap(\.uidValidity).last, validity > 0
        else { throw MailSourceError.unexpectedResponse }
        guard count > 0 else { return [] }

        if let search {
            let replies = try await command(search.command, literal: search.literal)
            let matches = try replies.compactMap { try $0.searchUIDs(limit: MailSource.searchLimit) }
            guard matches.count == 1, let uids = matches.first else { throw MailSourceError.unexpectedResponse }
            guard !uids.isEmpty else { return [] }
            let requested = Set(uids)
            return try await fetchHeaders(
                uids.map(String.init).joined(separator: ","), accountID: accountID, uidValidity: validity,
                limit: MailSource.searchLimit, includesUID: requested.contains
            )
        }

        // Find the stable UID boundaries of the latest messages. Guessing a UID
        // from UIDNEXT can miss messages when the Inbox has many deleted gaps.
        let first = count - min(count, UInt32(MailSource.indexLimit)) + 1
        let extremes = first == count ? "\(count)" : "\(first),\(count)"
        let boundaries = try await command("FETCH \(extremes) (UID)").compactMap(\.fetchUID)
        guard let low = boundaries.first(where: { $0.sequence == first })?.uid,
              let high = boundaries.first(where: { $0.sequence == count })?.uid, low <= high
        else { throw MailSourceError.unexpectedResponse }

        return try await fetchHeaders(
            "\(low):\(high)", accountID: accountID, uidValidity: validity,
            limit: MailSource.indexLimit, includesUID: (low...high).contains
        )
    }

    private mutating func fetchHeaders(
        _ uidSet: String, accountID: String, uidValidity: UInt32, limit: Int, includesUID: (UInt32) -> Bool
    ) async throws -> [SearchItem] {
        let fetched = try await command("UID FETCH \(uidSet) (UID BODY.PEEK[HEADER.FIELDS (SUBJECT FROM DATE MESSAGE-ID)]<0.4096>)")
        var items: [UInt32: SearchItem] = [:]
        for response in fetched {
            guard let uid = response.fetchUID?.uid, includesUID(uid),
                  let header = response.headerBytes
            else { continue }
            items[uid] = IMAPHeader(header).searchItem(accountID: accountID, uidValidity: uidValidity, uid: uid)
        }
        return items.keys.sorted(by: >).prefix(limit).compactMap { items[$0] }
    }

    private mutating func command(
        _ command: String, login: Bool = false, literal: Data? = nil
    ) async throws -> [IMAPResponse] {
        tagNumber += 1
        let tag = "K\(tagNumber)"
        let bytes = Data("\(tag) \(command)\r\n".utf8)
        try await write(bytes)
        var pendingLiteral = literal
        var responses: [IMAPResponse] = []
        while true {
            let response = try await nextResponse()
            if response.status(for: "*") == .bye { throw MailSourceError.connectionClosed }
            if response.words.first == "+" {
                guard let value = pendingLiteral else { throw MailSourceError.unexpectedResponse }
                pendingLiteral = nil
                try await write(value + Data([13, 10]))
                continue
            }
            if let status = response.status(for: tag) {
                guard status == .ok else {
                    throw login && status == .no ? MailSourceError.loginRejected : MailSourceError.commandRejected
                }
                guard pendingLiteral == nil else { throw MailSourceError.unexpectedResponse }
                responses.append(response)
                return responses
            }
            guard response.words.first == "*" else { throw MailSourceError.unexpectedResponse }
            guard responses.count < MailSource.indexLimit + 100 else { throw MailSourceError.responseTooLarge }
            responses.append(response)
        }
    }

    private mutating func nextResponse() async throws -> IMAPResponse {
        while true {
            try Task.checkCancellation()
            if let parsed = try parser.nextResponse() { return parsed }
            guard !serverClosed else { throw MailSourceError.connectionClosed }
            let chunk = try await read()
            serverClosed = chunk.complete
            receivedBytes += chunk.bytes.count
            guard receivedBytes <= 8 * 1024 * 1024 else { throw MailSourceError.responseTooLarge }
            parser.append(chunk.bytes)
        }
    }

    private func read() async throws -> (bytes: Data, complete: Bool) {
        try await perform { done in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { data, _, complete, error in
                if let error {
                    done(.failure(error))
                } else {
                    done(.success((data ?? Data(), complete)))
                }
            }
        }
    }

    private func write(_ data: Data) async throws {
        let _: Void = try await perform { done in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { done(.failure(error)) } else { done(.success(())) }
            })
        }
    }

    private func perform<Value: Sendable>(
        _ start: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        guard DispatchTime.now() < deadline else { throw MailSourceError.timeout }
        let connection = self.connection
        do {
            return try await withCheckedThrowingContinuation { continuation in
                let pending = NetworkCompletion(continuation)
                let deadlineWork = DispatchWorkItem {
                    pending.finish(.failure(MailSourceError.timeout))
                    connection.cancel()
                }
                queue.asyncAfter(deadline: deadline, execute: deadlineWork)
                start { result in
                    deadlineWork.cancel()
                    pending.finish(result)
                }
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }
}

private final class NetworkCompletion<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}
