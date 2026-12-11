#if canImport(CryptoKit)
import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One interactive authorization attempt. The browser session must use the same
/// instance for the callback so the state and private PKCE verifier match.
struct GoogleOAuth: Sendable {
    struct Tokens: Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: TimeInterval
    }

    struct Identity: Sendable {
        let permissionID: String
        let email: String?
    }

    enum Failure: LocalizedError, Equatable {
        case invalidCallback, denied, client, expired, driveUnavailable, busy, connection, invalidResponse

        var errorDescription: String? {
            switch self {
            case .invalidCallback:
                "The Google sign-in response didn’t match this request. Start sign-in again."
            case .denied:
                "Allow access to Google Drive file information when you connect. For a test app, check that your account is a test user."
            case .client:
                "Check that this is a Google iOS client registered for Keyline’s bundle ID."
            case .expired:
                "Reconnect Google Drive. Google may expire access after seven days for apps in testing."
            case .driveUnavailable:
                "Check that the Drive API is enabled for this client and your account allows Drive access."
            case .busy:
                "Google is temporarily unavailable. Try connecting again in a few minutes."
            case .connection:
                "Couldn’t reach Google. Check your connection and try again."
            case .invalidResponse:
                "Google returned an incomplete response. Try connecting again."
            }
        }
    }

    private static let scope = "https://www.googleapis.com/auth/drive.metadata.readonly"
    private static let callbackPath = "/oauth2callback"
    private static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let aboutURL = URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(permissionId,emailAddress)")!
    private let client: GoogleClient
    private let state = GoogleOAuth.randomValue()
    private let verifier = GoogleOAuth.randomValue()
    private var redirect: String { client.scheme + ":" + Self.callbackPath }

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)
    private let transport: Transport

    init(client: GoogleClient, transport: @escaping Transport = { request in
        let (data, response) = try await GoogleOAuth.session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        return (data, response.statusCode)
    }) {
        self.client = client
        self.transport = transport
    }

    var authorizationURL: URL {
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        components.queryItems = [
            URLQueryItem(name: "client_id", value: client.id),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent")
        ]
        return components.url!
    }

    func exchange(callback: URL) async throws -> Tokens {
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == client.scheme.lowercased(), parts.host == nil,
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.percentEncodedPath == Self.callbackPath, parts.fragment == nil,
              let items = parts.queryItems else { throw Failure.invalidCallback }
        let states = items.filter { $0.name == "state" }
        let codes = items.filter { $0.name == "code" }
        let errors = items.filter { $0.name == "error" }
        guard states.count == 1, states[0].value == state else { throw Failure.invalidCallback }
        if errors.count == 1, codes.isEmpty {
            switch errors[0].value {
            case "access_denied": throw Failure.denied
            case "invalid_client", "unauthorized_client", "redirect_uri_mismatch": throw Failure.client
            default: throw Failure.invalidCallback
            }
        }
        guard errors.isEmpty, codes.count == 1, let code = codes[0].value, !code.isEmpty else {
            throw Failure.invalidCallback
        }
        return try await requestTokens([
            ("grant_type", "authorization_code"), ("client_id", client.id),
            ("redirect_uri", redirect), ("code", code), ("code_verifier", verifier)
        ])
    }

    func refresh(_ refreshToken: String) async throws -> Tokens {
        guard !refreshToken.isEmpty else { throw Failure.expired }
        return try await requestTokens([
            ("grant_type", "refresh_token"), ("client_id", client.id), ("refresh_token", refreshToken)
        ])
    }

    func identity(accessToken: String) async throws -> Identity {
        guard Self.validToken(accessToken) else { throw Failure.expired }
        var request = URLRequest(url: Self.aboutURL)
        request.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
        let data = try await send(request)
        struct About: Decodable {
            struct User: Decodable {
                let permissionId: String
                let emailAddress: String?
            }
            let user: User
        }
        guard let user = try? JSONDecoder().decode(About.self, from: data).user,
              !user.permissionId.isEmpty else { throw Failure.invalidResponse }
        return Identity(permissionID: user.permissionId, email: user.emailAddress)
    }

    private func requestTokens(_ fields: [(String, String)]) async throws -> Tokens {
        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // Percent-encode literal +, &, = and / in opaque authorization codes.
        let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let form = fields.map { key, value in
            key + "=" + value.addingPercentEncoding(withAllowedCharacters: unreserved)!
        }.joined(separator: "&")
        request.httpBody = Data(form.utf8)
        let data = try await send(request)
        struct Reply: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: TimeInterval
            let token_type: String
            let scope: String?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.token_type.lowercased() == "bearer", Self.validToken(reply.access_token),
              reply.expires_in.isFinite, reply.expires_in > 0 else { throw Failure.invalidResponse }
        if let scope = reply.scope, !scope.split(separator: " ").contains(Substring(Self.scope)) {
            throw Failure.denied
        }
        if let refreshToken = reply.refresh_token, !Self.validToken(refreshToken) { throw Failure.invalidResponse }
        return Tokens(accessToken: reply.access_token, refreshToken: reply.refresh_token, expiresIn: reply.expires_in)
    }

    private func send(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let data: Data
        let status: Int
        do {
            (data, status) = try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw Failure.connection
        }
        try Task.checkCancellation()
        guard status == 200 else {
            // Never surface provider-supplied error text or request details.
            struct ErrorBody: Decodable { let error: String }
            let code = try? JSONDecoder().decode(ErrorBody.self, from: data).error
            switch code {
            case "invalid_grant": throw Failure.expired
            case "invalid_client", "unauthorized_client", "redirect_uri_mismatch": throw Failure.client
            case "access_denied", "invalid_scope": throw Failure.denied
            default: break
            }
            switch status {
            case 401: throw Failure.expired
            case 403: throw request.url == Self.aboutURL ? Failure.driveUnavailable : Failure.denied
            case 429, 500...599: throw Failure.busy
            default: throw Failure.invalidResponse
            }
        }
        return data
    }

    private static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func randomValue() -> String {
        base64URL(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    // A 307 redirect must never forward a refresh token to a different host.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()
}
#endif
