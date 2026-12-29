import CryptoKit
import Foundation
import Network
import Security

actor MailSource {
    private var sessionCredentials: MailCredentials?
    private var credentialWarning: String?
    private var needsNewPassword = false
    private var accountRevision = 0
    private var busy = false

    func connect(username: String, appPassword: String) async throws -> MailSnapshot {
        guard !busy else { throw MailSourceError.busy }
        let credentials = try MailCredentials(username: username, password: appPassword)
        busy = true
        defer { busy = false }
        // A failed replacement must leave both the previous account and its
        // saved credentials intact. Validate directly with iCloud first.
        let result = try await Self.loadMail(credentials)
        try Task.checkCancellation()
        accountRevision &+= 1
        needsNewPassword = false
        saveVerified(credentials)
        return snapshot(credentials, result: result)
    }

    func refresh(retrySaving: Bool = false) async throws -> MailSnapshot? {
        guard !busy else { throw MailSourceError.busy }
        guard retrySaving || !needsNewPassword else { throw MailSourceError.loginRejected }
        guard let credentials = try sessionCredentials ?? MailKeychain.read() else { return nil }
        busy = true
        defer { busy = false }
        do {
            let result = try await Self.loadMail(credentials)
            try Task.checkCancellation()
            needsNewPassword = false
            if retrySaving, sessionCredentials != nil { saveVerified(credentials) }
            return snapshot(credentials, result: result)
        } catch MailSourceError.loginRejected {
            needsNewPassword = true
            throw MailSourceError.loginRejected
        }
    }

    func search(_ query: String, fullText: Bool, username: String) async throws -> ([SearchItem], Bool) {
        try Task.checkCancellation()
        // Don't re-submit a revoked app password as the user types.
        guard !needsNewPassword else { throw MailSourceError.loginRejected }
        guard let credentials = try sessionCredentials ?? MailKeychain.read(),
              credentials.username == username else { throw CancellationError() }
        let revision = accountRevision
        do {
            let command = try IMAPWire.textSearch(query, subjectOnly: !fullText)
            let result = try await Self.loadMail(credentials, search: command)
            guard revision == accountRevision else { throw CancellationError() }
            return (result.items, result.partial)
        } catch MailSourceError.loginRejected {
            guard revision == accountRevision else { throw CancellationError() }
            needsNewPassword = true
            throw MailSourceError.loginRejected
        }
    }

    func disconnect() throws {
        guard !busy else { throw MailSourceError.busy }
        try MailKeychain.delete()
        accountRevision &+= 1
        sessionCredentials = nil
        credentialWarning = nil
        needsNewPassword = false
    }

    func connectedUsername() throws -> String? {
        try sessionCredentials?.username ?? MailKeychain.read()?.username
    }

    private func saveVerified(_ credentials: MailCredentials) {
        do {
            try MailKeychain.store(credentials)
            sessionCredentials = nil
            credentialWarning = nil
        } catch {
            // Never put an app password in preferences or a file. A manual
            // refresh can retry Keychain after the user unlocks the device.
            sessionCredentials = credentials
            credentialWarning = "Connected for this session only. " + error.localizedDescription
        }
    }

    private func snapshot(_ credentials: MailCredentials, result: IMAPMailResults) -> MailSnapshot {
        MailSnapshot(username: credentials.username, items: result.items, updatedAt: Date(),
                     credentialsPersisted: sessionCredentials == nil, credentialWarning: credentialWarning,
                     coverageWarning: result.coverageWarning)
    }

    static func accountID(for username: String) -> String {
        SHA256.hash(data: Data(username.lowercased().utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func loadMail(
        _ credentials: MailCredentials, search: IMAPWire.SearchCommand? = nil
    ) async throws -> IMAPMailResults {
        let username = try IMAPWire.quote(credentials.username)
        let password = try IMAPWire.quote(credentials.password)
        let split = credentials.username.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard !split[0].isEmpty, split.count == 1 || !split[1].isEmpty else {
            throw MailSourceError.credentialsRequired
        }
        let shortUsername = try IMAPWire.quote(String(split[0]))
        let accountID = Self.accountID(for: credentials.username)

        var session = MailSession(timeoutSeconds: search == nil ? 45 : 15)
        let connection = session.connection
        connection.start(queue: session.queue)
        defer { connection.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await session.readMail(
                    username: username, shortUsername: shortUsername, password: password,
                    accountID: accountID, search: search
                )
            } onCancel: {
                connection.cancel()
            }
        } catch NWError.posix(let code) where code == .ENETDOWN || code == .ENETUNREACH || code == .ENOTCONN {
            throw URLError(.notConnectedToInternet)
        }
    }
}

private enum MailKeychain {
    // A failed write during an account switch may leave a previous account
    // in Keychain. Do not silently reconnect that account after a relaunch.
    private static let pendingReplacement = "keyline.mail.pendingCredentialReplacement"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.pinney.keyline") + ".icloud-mail",
            kSecAttrAccount as String: "iCloud Mail",
        ]
    }

    static func read() throws -> MailCredentials? {
        guard !UserDefaults.standard.bool(forKey: pendingReplacement) else { return nil }
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw MailSourceError.keychain(status) }
        guard let data = result as? Data, let credentials = try? JSONDecoder().decode(MailCredentials.self, from: data)
        else { throw MailSourceError.keychain(errSecDecode) }
        return credentials
    }

    static func store(_ credentials: MailCredentials) throws {
        UserDefaults.standard.set(true, forKey: pendingReplacement)
        let data = try JSONEncoder().encode(credentials)
        var changed: [String: Any] = [kSecValueData as String: data]
        #if os(iOS)
        changed[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        var status = SecItemUpdate(query as CFDictionary, changed as CFDictionary)
        if status == errSecItemNotFound {
            let added = query.merging(changed) { _, new in new }
            status = SecItemAdd(added as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw MailSourceError.keychain(status) }
        UserDefaults.standard.removeObject(forKey: pendingReplacement)
    }

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound { throw MailSourceError.keychain(status) }
        UserDefaults.standard.removeObject(forKey: pendingReplacement)
    }
}

private struct MailSession {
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

    mutating func readMail(
        username: String, shortUsername: String, password: String, accountID: String, search: IMAPWire.SearchCommand?
    ) async throws -> IMAPMailResults {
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

        return try await IMAPMailResults.read(accountID: accountID, search: search) { wire, literal in
            try await command(wire, literal: literal)
        }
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
            guard responses.count < IMAPMailResults.indexLimit + 100 else { throw MailSourceError.responseTooLarge }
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
