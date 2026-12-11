import Foundation
import XCTest
@testable import KeylineCore

final class MailSetupTests: XCTestCase {
    private let example = "aBcD-efgh-ijkl-mnop"

    func testPastedAppPasswordsKeepCaseAndNormalizeOnlyGrouping() throws {
        for pasted in [example, "aBcDefghijklmnop", "aBcD efgh ijkl mnop",
                       "\t aBcD‑efgh–ijkl—mnop\r\n", "aBcD - efgh - ijkl - mnop"] {
            let credentials = try MailCredentials(username: " test-user@icloud.com\n", password: pasted)
            XCTAssertEqual(credentials.username, "test-user@icloud.com")
            XCTAssertEqual(credentials.password, example)
        }
        XCTAssertEqual(try MailCredentials(username: "tester", password: example).username, "tester")
    }

    func testRejectMalformedAddressBeforeSendingAnythingToMail() {
        for name in ["", "  ", "test@", "@icloud.com", "a@b@c", "a name", "user\r\nLOGIN", "a<b>"] {
            XCTAssertThrowsError(try MailCredentials(username: name, password: example)) { error in
                XCTAssertEqual(error as? MailSourceError, .invalidUsername)
            }
        }
    }

    func testRejectMalformedPasswordsWithoutEchoingThem() {
        for value in ["test", "abcd-efgh-ijkl", "abcd-efgh-ijkl-ZZZZZ", "abcd\nefgh-ijkl-mnop",
                      "abcd-efgh-ijkl-mn😀", "abcd-efgh-ijkl-\"nop", "abcd-a\u{00}cd-efgh-hijk"] {
            XCTAssertThrowsError(try MailCredentials(username: "tester", password: value)) { error in
                XCTAssertEqual(error as? MailSourceError, .invalidAppPassword)
                XCTAssertFalse(error.localizedDescription.contains(value))
            }
        }
    }

    func testCredentialDiagnosticsAreRedactedAndExistingKeychainItemsStillDecode() throws {
        let oldPayload = Data(#"{"username":"tester","password":"existing-keychain-value"}"#.utf8)
        let old = try JSONDecoder().decode(MailCredentials.self, from: oldPayload)
        XCTAssertEqual(old.username, "tester")
        XCTAssertEqual(old.password, "existing-keychain-value")
        for rendered in [String(describing: old), String(reflecting: old)] {
            XCTAssertFalse(rendered.contains(old.username))
            XCTAssertFalse(rendered.contains(old.password))
        }
        let current = try MailCredentials(username: "tester", password: example)
        let roundTrip = try JSONDecoder().decode(MailCredentials.self, from: JSONEncoder().encode(current))
        XCTAssertEqual(roundTrip.password, current.password)
    }

    func testSessionOnlyStatusCanExplainKeychainFailureWithoutCredentials() throws {
        let message = MailSourceError.keychain(-12345).localizedDescription
        let snapshot = MailSnapshot(username: "tester", items: [], updatedAt: Date(),
                                    credentialsPersisted: false, credentialWarning: message)
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(MailSnapshot.self, from: encoded)
        XCTAssertFalse(decoded.credentialsPersisted)
        XCTAssertEqual(decoded.credentialWarning, message)
        let metadata = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(metadata["password"])
        XCTAssertTrue(message.contains("-12345"))
    }
}
