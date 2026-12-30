import Foundation
import XCTest
@testable import KeylineCore

final class GoogleClientTests: XCTestCase {
    private let id = "1234567890-abc123.apps.googleusercontent.com"
    private let scheme = "com.googleusercontent.apps.1234567890-abc123"

    private func parse(_ data: Data) throws -> GoogleClient {
        try GoogleClient.parse(data)
    }

    func testEmbeddedClientIDAndReversedIDProduceTheSameCallback() throws {
        let client = try parse(Data("\u{FEFF}  \(id)\r\n".utf8))
        XCTAssertEqual(client.id, id)
        XCTAssertEqual(client.scheme, scheme)
        XCTAssertEqual(try parse(Data(scheme.utf8)), client)
    }

    func testOnlyThePublicIdentifierCanBeLoaded() {
        for value in ["", "invalid", "https://" + id, "123-a.apps.googleusercontent.com.evil.example",
                      "123-a.apps.googleusercontent.com/?", "123-🍎.apps.googleusercontent.com",
                      "com.googleusercontent.apps.a:b", #"{"client_secret":"forbidden"}"#,
                      String(repeating: "1", count: 512) + id] {
            XCTAssertThrowsError(try parse(Data(value.utf8)))
        }
    }
}
