#if os(macOS)
import Foundation
import XCTest
@testable import KeylineCore

final class AppleMailMessageTests: XCTestCase {
    private let account = UUID().uuidString
    private let store = UUID().uuidString
    private let expected = MailMessageLink.url(for: "<test+17@sender.example>")

    private func fixture() throws -> URL {
        // On macOS /tmp and /var are symlinks, intentionally rejected by the resolver.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func write(_ message: String, to url: URL, size: Int? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("\(size ?? message.utf8.count)   \n\(message)<plist/>".utf8).write(to: url)
    }

    func testNestedMailboxAndPartitionedPartialHeader() throws {
        let root = try fixture()
        let path = "\(account)/[Gmail].mbox/All Mail.mbox/\(store)/Data/2/1/Messages/12345.partial.emlx"
        try write("Subject: Re: =?UTF-8?Q?Coffee_=E2=98=95?=\nMessage-ID:\n <test+17@sender.example>\n\nBody",
                  to: root.appendingPathComponent(path))
        let mailbox = "imap://\(account)/%5BGmail%5D/All%20Mail"
        let result = try AppleMailMessage.link(versionFolder: root, mailbox: mailbox, rowID: 12345, subject: "Re: Coffee ☕")
        XCTAssertEqual(try XCTUnwrap(result), expected)
        XCTAssertNil(try AppleMailMessage.link(versionFolder: root, mailbox: mailbox, rowID: 12345, subject: "Wrong"))
        XCTAssertNil(try AppleMailMessage.link(versionFolder: root, mailbox: mailbox, rowID: 12346, subject: "Re: Coffee ☕"))
    }

    func testMissingForgedTruncatedAndConflictingIDsFailClosed() throws {
        let root = try fixture()
        let path = root.appendingPathComponent("\(account)/INBOX.mbox/\(store)/Data/Messages/17.emlx")
        func lookup() throws -> URL? {
            try AppleMailMessage.link(versionFolder: root, mailbox: "imap://\(account)/INBOX", rowID: 17, subject: "A")
        }
        let valid = "Subject: A\r\nMessage-ID: <test+17@sender.example>\r\n\r\n"
        XCTAssertNil(try lookup())
        try write("Subject: A\r\n\r\n\(valid)", to: path)
        XCTAssertNil(try lookup())
        try write("Subject: A\nMessage-ID: <file:///etc>\n\n", to: path)
        XCTAssertNil(try lookup())
        try write(valid, to: path, size: 12)
        XCTAssertNil(try lookup())
        try write("X-Padding: " + String(repeating: "a", count: 65536) + "\n" + valid, to: path)
        XCTAssertNil(try lookup())
        try write(valid, to: path)
        XCTAssertEqual(try XCTUnwrap(lookup()), expected)
        try write("Subject: A\nMessage-ID: <other@sender.example>\n\n", to:
                    path.deletingLastPathComponent().appendingPathComponent("17.partial.emlx"))
        XCTAssertNil(try lookup())
    }

    func testNeverFollowsSymlinksOrEscapesSelectedMailbox() throws {
        let root = try fixture()
        let outside = try fixture()
        let message = outside.appendingPathComponent("\(store)/Data/Messages/17.emlx")
        try write("Subject: A\nMessage-ID: <test+17@sender.example>\n\n", to: message)
        let mailbox = root.appendingPathComponent("\(account)/INBOX.mbox")
        let manager = FileManager.default
        try manager.createDirectory(at: mailbox.deletingLastPathComponent(), withIntermediateDirectories: true)
        func lookup(_ folder: String = "INBOX") throws -> URL? {
            try AppleMailMessage.link(versionFolder: root, mailbox: "local://\(account)/\(folder)", rowID: 17, subject: "A")
        }
        try manager.createSymbolicLink(at: mailbox, withDestinationURL: outside)
        XCTAssertNil(try lookup())
        try manager.removeItem(at: mailbox)
        let target = mailbox.appendingPathComponent("\(store)/Data/Messages/17.emlx")
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: target, withDestinationURL: message)
        XCTAssertNil(try lookup())
        try manager.removeItem(at: target)
        try manager.copyItem(at: message, to: target)
        XCTAssertEqual(try XCTUnwrap(lookup()), expected)
        for folder in ["INBOX%00", "%2E%2E/INBOX", "%2E%2FINBOX", "INBOX?query", "Trash", "INBOX#extra"] {
            XCTAssertNil(try lookup(folder))
        }
    }
}
#endif
