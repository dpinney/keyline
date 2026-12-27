import AuthenticationServices
import Foundation
@preconcurrency import GoogleSignIn
import Security

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@MainActor
final class GoogleAuth {
    struct Account: Codable, Equatable, Sendable {
        let id: String
        let email: String?

        // Older Google Sign-In sessions used a different Google user ID.
        var permissionID: String? {
            id.hasPrefix("drive:") ? String(id.dropFirst("drive:".count)) : nil
        }
    }

    private static let overrideKey = "keyline.google.publicClientID"
    private static let sessionKey = "keyline.google.session"
    private let builtIn: GoogleClient?
    private let defaults: UserDefaults
    private let makeOAuth: (GoogleClient) -> GoogleOAuth
    private(set) var imported: GoogleClient?
    var client: GoogleClient? { imported ?? builtIn }
    private var credential: DriveCredential?
    private var bearer: (token: String, expires: Date)?
    private var pendingRefresh: Task<String, Error>?
    private(set) var warning: String?
    private var useLegacy: Bool {
        client != nil && client == builtIn && defaults.string(forKey: Self.sessionKey) == nil
    }

    init(bundle: Bundle = .main, defaults: UserDefaults = .standard,
         makeOAuth: @escaping (GoogleClient) -> GoogleOAuth = { GoogleOAuth(client: $0) }) {
        self.defaults = defaults
        self.makeOAuth = makeOAuth
        let bundleID = bundle.bundleIdentifier ?? ""
        let configured = bundle.object(forInfoDictionaryKey: "GIDClientID") as? String ?? ""
        builtIn = try? GoogleClient.parse(Data(configured.utf8), bundleID: bundleID)
        if let value = defaults.string(forKey: Self.overrideKey) {
            imported = try? GoogleClient.parse(Data(value.utf8), bundleID: bundleID)
        }
    }

    func configure(_ value: GoogleClient?) throws {
        guard value != imported else { return }
        // Never pair a new client with a previous client's refresh token.
        if defaults.string(forKey: Self.sessionKey) != nil { try signOut() }
        imported = value
        defaults.set(value?.id, forKey: Self.overrideKey)
    }

    var hasSavedSignIn: Bool {
        guard client != nil else { return false }
        if useLegacy { return GIDSignIn.sharedInstance.hasPreviousSignIn() }
        return defaults.string(forKey: Self.sessionKey).flatMap(UUID.init(uuidString:)) != nil
    }

    var account: Account? {
        if let credential { return credential.account }
        guard useLegacy, let user = GIDSignIn.sharedInstance.currentUser else { return nil }
        return try? legacyAccount(user)
    }

    func restore() async throws -> Account? {
        if let account { return account }
        guard let client, hasSavedSignIn else { return nil }
        if useLegacy {
            do {
                let user = try await GIDSignIn.sharedInstance.restorePreviousSignIn()
                try Task.checkCancellation()
                return try legacyAccount(user)
            } catch let error as GIDSignInError where error.code == .hasNoAuthInKeychain {
                return nil
            }
        }
        // Read the owner locally. A cold start can use the matching index
        // before any request to Google, including in airplane mode.
        let saved = try await Task.detached { try DriveCredential.read() }.value
        guard let saved, saved.clientID == client.id,
              saved.id.uuidString == defaults.string(forKey: Self.sessionKey) else {
            throw AccessError.reconnect
        }
        credential = saved
        return saved.account
    }

    func signIn() async throws -> Account {
        guard let client else { throw AccessError.configuration }
        let flow = makeOAuth(client)
        let browser = try SignInBrowser.active()
        let callback = try await browser.open(flow.authorizationURL, scheme: client.scheme)
        let tokens = try await flow.exchange(callback: callback)
        let expiry = Date().addingTimeInterval(tokens.expiresIn)
        let identity = try await flow.identity(accessToken: tokens.accessToken)
        try Task.checkCancellation()
        guard let refresh = tokens.refreshToken, !refresh.isEmpty else { throw AccessError.reconnect }
        let owner = Account(id: "drive:" + identity.permissionID, email: identity.email)
        let saved = DriveCredential(id: UUID(), account: owner, clientID: client.id, refresh: refresh)
        // Only replace the old account once Google has confirmed Drive access.
        if useLegacy && GIDSignIn.sharedInstance.hasPreviousSignIn() { GIDSignIn.sharedInstance.signOut() }
        pendingRefresh?.cancel()
        pendingRefresh = nil
        credential = saved
        bearer = (tokens.accessToken, expiry)
        persist(saved)
        return owner
    }

    private func persist(_ saved: DriveCredential) {
        // A failed replacement must never let an old account reappear on launch.
        defaults.set("disconnected", forKey: Self.sessionKey)
        do {
            try saved.store()
            defaults.set(saved.id.uuidString, forKey: Self.sessionKey)
            warning = nil
        } catch {
            warning = "Connected for this session only. Unlock Keychain and reconnect to save your sign-in."
        }
    }

    func withAccessToken<Result: Sendable>(
        for expectedAccountID: String, operation: @Sendable (String) async throws -> Result
    ) async throws -> Result {
        let token = try await accessToken(expectedAccountID: expectedAccountID)
        do {
            return try await operation(token)
        } catch let error as DriveSyncError where error.isUnauthorized && credential?.account.id == expectedAccountID {
            // Drive can reject an access token before its local expiration.
            // Preserve a newer token from a concurrent refresh and retry once.
            if bearer?.token == token { bearer = nil }
            let replacement = try await accessToken(expectedAccountID: expectedAccountID)
            return try await operation(replacement)
        }
    }

    private func accessToken(expectedAccountID: String) async throws -> String {
        try Task.checkCancellation()
        guard let client, let owner = account, expectedAccountID == owner.id
        else { throw AccessError.reconnect }
        guard let saved = credential else {
            guard useLegacy, let user = GIDSignIn.sharedInstance.currentUser else { throw AccessError.reconnect }
            let refreshed = try await user.refreshTokensIfNeeded()
            try Task.checkCancellation()
            guard account?.id == owner.id, refreshed.userID == owner.id else { throw AccessError.reconnect }
            return refreshed.accessToken.tokenString
        }
        if let bearer, bearer.expires.timeIntervalSinceNow > 60 { return bearer.token }

        // A foreground sync and a Full Text request can overlap. Share the
        // token exchange, and discard its result after an account change.
        let refresh: Task<String, Error>
        if let pendingRefresh {
            refresh = pendingRefresh
        } else {
            refresh = Task { [weak self] in
                guard let self else { throw CancellationError() }
                defer { if self.credential?.id == saved.id { self.pendingRefresh = nil } }

                let tokens = try await self.makeOAuth(client).refresh(saved.refresh)
                guard self.credential?.id == saved.id else { throw AccessError.reconnect }
                if let rotated = tokens.refreshToken, !rotated.isEmpty, saved.refresh != rotated {
                    var replacement = saved
                    replacement.refresh = rotated
                    self.credential = replacement
                    self.persist(replacement)
                }
                self.bearer = (tokens.accessToken, Date().addingTimeInterval(tokens.expiresIn))
                return tokens.accessToken
            }
            pendingRefresh = refresh
        }
        let token = try await refresh.value
        try Task.checkCancellation()
        guard credential?.id == saved.id else { throw AccessError.reconnect }
        return token
    }

    func signOut() throws {
        if !useLegacy { try DriveCredential.delete() }
        if useLegacy { GIDSignIn.sharedInstance.signOut() }
        pendingRefresh?.cancel()
        pendingRefresh = nil
        credential = nil
        bearer = nil
        warning = nil
        defaults.set("disconnected", forKey: Self.sessionKey)
    }

    // Existing SDK users can continue using their saved grant. New sessions
    // receive their callback exclusively through ASWebAuthenticationSession.
    private func legacyAccount(_ user: GIDGoogleUser) throws -> Account {
        guard let id = user.userID, !id.isEmpty,
              user.grantedScopes?.contains("https://www.googleapis.com/auth/drive.metadata.readonly") == true
        else { throw AccessError.reconnect }
        return Account(id: id, email: user.profile?.email)
    }
}

private enum AccessError: LocalizedError {
    case configuration, browser, reconnect, keychain
    var errorDescription: String? {
        switch self {
        case .configuration: "Open Accounts to add the Google iOS client ID."
        case .browser: "Open Keyline in the foreground and try Google sign-in again."
        case .reconnect: "Sign in to Google again and allow access to Drive file information."
        case .keychain: "Keychain is unavailable. Unlock the device and allow Keyline access, then try again."
        }
    }
}

@MainActor
private final class SignInBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let window: ASPresentationAnchor
    private var session: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<URL, Error>?

    init(window: ASPresentationAnchor) {
        self.window = window
        super.init()
    }

    static func active() throws -> SignInBrowser {
        #if os(macOS)
        let active = NSApp.keyWindow ?? NSApp.mainWindow
        #else
        let active = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.flatMap(\.windows).first(where: \.isKeyWindow)
        #endif
        guard let active else { throw AccessError.browser }
        return SignInBrowser(window: active)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    func open(_ url: URL, scheme: String) async throws -> URL {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                let browser = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { [weak self] callback, error in
                    let canceled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    Task { @MainActor in
                        if let callback { self?.finish(.success(callback)) }
                        else if canceled { self?.finish(.failure(CancellationError())) }
                        else { self?.finish(.failure(AccessError.browser)) }
                    }
                }
                session = browser
                browser.presentationContextProvider = self
                if !browser.start() { finish(.failure(AccessError.browser)) }
            }
        } onCancel: {
            Task { @MainActor in
                self.session?.cancel()
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        session = nil
        let continuation = pending
        pending = nil
        continuation?.resume(with: result)
    }
}

#if DEBUG && os(iOS) && targetEnvironment(simulator)
extension GoogleAuth {
    // An in-memory sign-in for the disposable simulator. Do not read or
    // write a Google credential in the simulator's Keychain.
    static func simulatedDrive(permissionID: String, transport: @escaping GoogleOAuth.Transport) -> GoogleAuth {
        let defaults = UserDefaults(suiteName: "org.pinney.keyline.drive-fixture")!
        let account = Account(id: "drive:" + permissionID, email: "fixture@example.invalid")
        let client = try! GoogleClient.parse(Data("12345-simulator.apps.googleusercontent.com".utf8), bundleID: "")
        let id = UUID()
        defaults.setVolatileDomain([sessionKey: id.uuidString], forName: UserDefaults.argumentDomain)
        let auth = GoogleAuth(defaults: defaults) { GoogleOAuth(client: $0, transport: transport) }
        auth.imported = client
        auth.credential = DriveCredential(id: id, account: account, clientID: client.id, refresh: "fixture")
        return auth
    }
}
#endif

private struct DriveCredential: Codable, Sendable {
    let id: UUID
    let account: GoogleAuth.Account
    let clientID: String
    var refresh: String

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.pinney.keyline") + ".drive",
         kSecAttrAccount as String: "Google Drive"]
    }

    static func read() throws -> Self? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data,
              let value = try? JSONDecoder().decode(Self.self, from: bytes) else { throw AccessError.keychain }
        return value
    }

    func store() throws {
        var changed: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(self)]
        #if os(iOS)
        changed[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        var status = SecItemUpdate(Self.query as CFDictionary, changed as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.query.merging(changed) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AccessError.keychain }
    }

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AccessError.keychain }
    }
}
