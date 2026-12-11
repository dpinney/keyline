#if canImport(CryptoKit)
import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import KeylineCore

final class GoogleOAuthTests: XCTestCase {
    private func client() throws -> GoogleClient {
        try GoogleClient.parse(Data("123456789-test.apps.googleusercontent.com".utf8), bundleID: "org.example.test")
    }

    private func parameter(_ name: String, in url: URL) throws -> String {
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        return try XCTUnwrap(parts.queryItems?.first { $0.name == name }?.value)
    }

    func testNewPKCEChallengeAndStateForEveryInteractiveAttempt() throws {
        let client = try client()
        let first = GoogleOAuth(client: client).authorizationURL
        let second = GoogleOAuth(client: client).authorizationURL
        XCTAssertEqual(first.scheme, "https")
        XCTAssertEqual(first.host, "accounts.google.com")
        XCTAssertEqual(first.path, "/o/oauth2/v2/auth")
        XCTAssertEqual(try parameter("client_id", in: first), client.id)
        XCTAssertEqual(try parameter("redirect_uri", in: first), client.scheme + ":/oauth2callback")
        XCTAssertEqual(try parameter("code_challenge_method", in: first), "S256")
        XCTAssertEqual(try parameter("scope", in: first), "https://www.googleapis.com/auth/drive.metadata.readonly")
        XCTAssertEqual(try parameter("access_type", in: first), "offline")
        XCTAssertFalse(first.absoluteString.contains("code_verifier"))
        for field in ["state", "code_challenge"] {
            let original = try parameter(field, in: first)
            XCTAssertEqual(original.count, 43)
            XCTAssertNotEqual(original, try parameter(field, in: second))
        }
    }

    func testAuthorizationCodeExchangeMatchesBrowserChallengeAndProtectsSpecialCharacters() async throws {
        let client = try client()
        let browser = RequestCapture()
        let oauth = GoogleOAuth(client: client) { request in
            await browser.save(request)
            let reply = #"{"access_token":"new-token","token_type":"Bearer","expires_in":3599,"refresh_token":"refresh","scope":"https://www.googleapis.com/auth/drive.metadata.readonly"}"#
            return (Data(reply.utf8), 200)
        }
        let state = try parameter("state", in: oauth.authorizationURL)
        let callback = try XCTUnwrap(URL(string: client.scheme + ":/oauth2callback?state=" + state + "&code=a%2Fb%2Bc%26d%3De"))
        let tokens = try await oauth.exchange(callback: callback)
        XCTAssertEqual(tokens.accessToken, "new-token")
        XCTAssertEqual(tokens.refreshToken, "refresh")
        XCTAssertEqual(tokens.expiresIn, 3599)
        let sent = await browser.request
        let request = try XCTUnwrap(sent)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://oauth2.googleapis.com/token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        let form = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertFalse(form.contains("client_secret"))
        XCTAssertTrue(form.contains("code=a%2Fb%2Bc%26d%3De"))
        let payload = try XCTUnwrap(URL(string: "https://example.invalid/?" + form))
        XCTAssertEqual(try parameter("grant_type", in: payload), "authorization_code")
        XCTAssertEqual(try parameter("client_id", in: payload), client.id)
        XCTAssertEqual(try parameter("redirect_uri", in: payload), try parameter("redirect_uri", in: oauth.authorizationURL))
        let verifier = try parameter("code_verifier", in: payload)
        XCTAssertEqual(verifier.count, 43)
        let digest = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(digest, try parameter("code_challenge", in: oauth.authorizationURL))
    }

    func testRejectsWrongStateWrongOriginAndAmbiguousResponsesBeforeExchange() async throws {
        let client = try client()
        let oauth = GoogleOAuth(client: client) { _ in
            XCTFail("Invalid callback reached the token endpoint")
            throw URLError(.badURL)
        }
        let state = try parameter("state", in: oauth.authorizationURL)
        let base = client.scheme + ":/oauth2callback?"
        let valid = "state=" + state + "&code=abc"
        let invalid = [
            "other:/oauth2callback?" + valid,
            client.scheme + "://untrusted.invalid/oauth2callback?" + valid,
            client.scheme + ":/unexpected?" + valid,
            base + "code=abc",
            base + "state=invalid&code=abc",
            base + valid + "&state=" + state,
            base + valid + "&code=abc",
            base + valid + "&error=access_denied",
            base + valid + "#fragment"
        ]
        for raw in invalid {
            do {
                _ = try await oauth.exchange(callback: XCTUnwrap(URL(string: raw)))
                XCTFail("Unexpected exchange")
            } catch let failure as GoogleOAuth.Failure {
                XCTAssertEqual(failure, .invalidCallback)
            }
        }
        let rejected = try XCTUnwrap(URL(string: base + "state=" + state + "&error=access_denied"))
        do {
            _ = try await oauth.exchange(callback: rejected)
            XCTFail("Expected permission denial")
        } catch let failure as GoogleOAuth.Failure {
            XCTAssertEqual(failure, .denied)
        }
    }

    func testRefreshPreservesExistingTokenAndUsesAuthenticatedDriveIdentity() async throws {
        let client = try client()
        let oauth = GoogleOAuth(client: client) { request in
            if request.httpMethod == "POST" {
                XCTAssertEqual(request.url?.absoluteString, "https://oauth2.googleapis.com/token")
                let form = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
                XCTAssertTrue(form.contains("refresh_token=r%2B%26%3D"))
                XCTAssertTrue(form.contains("grant_type=refresh_token"))
                XCTAssertFalse(form.contains("code_verifier"))
                return (Data(#"{"access_token":"access","token_type":"bearer","expires_in":3600}"#.utf8), 200)
            }
            XCTAssertEqual(request.url?.absoluteString, "https://www.googleapis.com/drive/v3/about?fields=user(permissionId,emailAddress)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access")
            return (Data(#"{"user":{"permissionId":"drive-owner","emailAddress":"a@example.org"}}"#.utf8), 200)
        }
        let token = try await oauth.refresh("r+&=")
        XCTAssertNil(token.refreshToken)
        let account = try await oauth.identity(accessToken: token.accessToken)
        XCTAssertEqual(account.permissionID, "drive-owner")
        XCTAssertEqual(account.email, "a@example.org")
    }

    func testFailuresDoNotDiscloseResponseBodiesOrTokens() async throws {
        let client = try client()
        let cases: [(Int, String, GoogleOAuth.Failure)] = [
            (400, #"{"error":"invalid_grant","error_description":"secret"}"#, .expired),
            (401, #"{"error":"invalid_client"}"#, .client),
            (429, "secret", .busy),
            (200, #"{"access_token":"secret","token_type":"Bearer","expires_in":3500,"scope":"email"}"#, .denied),
            (200, #"{"access_token":"secret","token_type":"Bearer","expires_in":0}"#, .invalidResponse),
            (200, "invalid secret", .invalidResponse),
            (307, "", .invalidResponse)
        ]
        for (status, body, expected) in cases {
            let oauth = GoogleOAuth(client: client) { _ in (Data(body.utf8), status) }
            do {
                _ = try await oauth.refresh("secret")
                XCTFail("Expected an actionable failure")
            } catch let failure as GoogleOAuth.Failure {
                XCTAssertEqual(failure, expected)
                XCTAssertFalse(failure.localizedDescription.contains("secret"))
            }
        }
        let unavailable = GoogleOAuth(client: client) { _ in (Data(), 403) }
        do {
            _ = try await unavailable.identity(accessToken: "secret")
            XCTFail("Expected Drive failure")
        } catch let failure as GoogleOAuth.Failure {
            XCTAssertEqual(failure, .driveUnavailable)
        }
        let offline = GoogleOAuth(client: client) { _ in
            throw URLError(.notConnectedToInternet, userInfo: [NSLocalizedDescriptionKey: "secret"])
        }
        do {
            _ = try await offline.refresh("secret")
            XCTFail("Expected a connection failure")
        } catch let failure as GoogleOAuth.Failure {
            XCTAssertEqual(failure, .connection)
            XCTAssertFalse(failure.localizedDescription.contains("secret"))
        }
    }
}

private actor RequestCapture {
    private(set) var request: URLRequest?
    func save(_ request: URLRequest) { self.request = request }
}
#endif
