import Foundation
import XCTest
@testable import KeylineCore

final class GoogleClientTests: XCTestCase {
    private let bundle = "org.example.keyline"
    private let id = "1234567890-abc123.apps.googleusercontent.com"
    private let scheme = "com.googleusercontent.apps.1234567890-abc123"

    private func parse(_ data: Data) throws -> GoogleClient {
        try GoogleClient.parse(data, bundleID: bundle)
    }

    func testPastedClientIDAndReversedIDProduceTheSameCallback() throws {
        let client = try parse(Data("\u{FEFF}  \(id)\r\n".utf8))
        XCTAssertEqual(client.id, id)
        XCTAssertEqual(client.scheme, scheme)
        XCTAssertEqual(try parse(Data(scheme.utf8)), client)
    }

    func testAppleConfigurationRoundTripsBothPlistFormats() throws {
        let config = ["CLIENT_ID": id, "REVERSED_CLIENT_ID": scheme, "BUNDLE_ID": bundle,
                      "API_KEY": "ignored", "PROJECT_ID": "ignored"]
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            let data = try PropertyListSerialization.data(fromPropertyList: config, format: format, options: 0)
            let client = try parse(data)
            XCTAssertEqual(client, try parse(Data(id.utf8)))
            XCTAssertFalse(String(describing: client).contains("ignored"))
        }
    }

    func testPublicJSONMustIdentifyAnAppleClient() throws {
        let configs: [[String: Any]] = [
            ["client_id": id, "client_type": 2, "ios_info": ["bundle_id": bundle]],
            ["clientId": id, "bundleId": bundle, "type": "iOS"],
            ["ios": ["client_id": id, "bundle_id": bundle]]
        ]
        for config in configs {
            let bytes = try JSONSerialization.data(withJSONObject: config)
            XCTAssertEqual(try parse(bytes).id, id)
        }
        XCTAssertThrowsError(try parse(JSONSerialization.data(withJSONObject: ["client_id": id])))
    }

    func testWrongBundleAndMismatchedCallbacksAreRejected() throws {
        let configs: [[String: Any]] = [
            ["CLIENT_ID": id, "BUNDLE_ID": "org.example.other"],
            ["client_id": id, "ios_info": ["bundle_id": "org.example.other"]],
            ["client_id": id, "bundle_id": bundle, "BUNDLE_ID": "org.example.other"],
            ["CLIENT_ID": id, "REVERSED_CLIENT_ID": scheme + "different"],
            ["CLIENT_ID": id, "REVERSED_CLIENT_ID": 0]
        ]
        for config in configs {
            XCTAssertThrowsError(try parse(JSONSerialization.data(withJSONObject: config)))
        }
    }

    func testSecretsDesktopAndWebClientsNeverReachTheAppOrErrors() throws {
        let marker = "DO-NOT-LOG-THIS"
        let configs: [[String: Any]] = [
            ["installed": ["client_id": id, "client_secret": marker]],
            ["web": ["client_id": id]],
            ["client_id": id, "client_secret": marker, "bundle_id": bundle],
            ["client_id": id, "refresh_token": marker, "bundle_id": bundle],
            ["client_id": id, "bundle_id": bundle, "type": "service_account", "private_key": marker],
            ["client_id": id, "bundle_id": bundle, "client_type": 3],
            ["client_id": id, "bundle_id": bundle, "extra": ["access_token": marker]]
        ]
        var inputs = try configs.map { try JSONSerialization.data(withJSONObject: $0) }
        inputs += [Data(marker.utf8), Data("{\"client_secret\":\"\(marker)".utf8)]
        for data in inputs {
            XCTAssertThrowsError(try parse(data)) { error in
                XCTAssertFalse(error.localizedDescription.contains(marker))
                XCTAssertTrue(error is GoogleClient.ImportError)
            }
        }
    }

    func testMalformedSchemesURLsAndOversizedFilesAreRejected() {
        let invalid = ["", "unconfigured.apps.googleusercontent.com", "apps.googleusercontent.com",
                       "com.googleusercontent.apps.-abc", "abc-012.apps.googleusercontent.com",
                       "123-.apps.googleusercontent.com", "１２３-abc.apps.googleusercontent.com",
                       id + ".example", "https://" + id, scheme + ":/oauthredirect",
                       id + "\n" + scheme, "1-x?y.apps.googleusercontent.com"]
        for text in invalid { XCTAssertThrowsError(try parse(Data(text.utf8))) }
        XCTAssertThrowsError(try parse(Data(repeating: 65, count: GoogleClient.maximumBytes + 1))) { error in
            guard case GoogleClient.ImportError.tooLarge = error else { return XCTFail("Unexpected import error") }
        }
    }
}
