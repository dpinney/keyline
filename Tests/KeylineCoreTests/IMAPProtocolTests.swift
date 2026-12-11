import Foundation
import XCTest
@testable import KeylineCore

final class IMAPProtocolTests: XCTestCase {
    func testFetchParserUsesExactLiteralSizeAndTaggedReply() throws {
        let header = "From: Alice <alice@example.com>\r\nSubject: Team update\r\n" +
            "Message-ID: <team.1+test@example.com>\r\nDate: Tue, 10 Dec 2024 12:30:00 +0000\r\n\r\n"
        let prefix = "* 42 FETCH (BODY[HEADER.FIELDS (SUBJECT FROM DATE MESSAGE-ID)]<0> {\(header.utf8.count)}\r\n"
        let server = prefix + header + " UID 8192)\r\nK4 OK FETCH done {trailing text}\r\n"
        var parser = IMAPResponseParser()
        let bytes = Array(server.utf8)
        for offset in stride(from: 0, to: prefix.utf8.count + 6, by: 1) {
            parser.append(Data([bytes[offset]]))
            XCTAssertNil(try parser.nextResponse())
        }
        parser.append(Data(bytes.dropFirst(prefix.utf8.count + 6)))
        let fetched = try XCTUnwrap(parser.nextResponse())
        XCTAssertEqual(fetched.fetchUID?.sequence, 42)
        XCTAssertEqual(fetched.fetchUID?.uid, 8192)
        XCTAssertEqual(fetched.headerBytes, Data(header.utf8))
        let item = IMAPHeader(try XCTUnwrap(fetched.headerBytes)).searchItem(accountID: "test-id", uidValidity: 7, uid: 8192)
        XCTAssertEqual(item.id, "mail:test-id:INBOX:7:8192")
        XCTAssertEqual(item.source, .mail)
        XCTAssertEqual(item.title, "Team update")
        XCTAssertEqual(item.detail, "Alice <alice@example.com> · Tue, 10 Dec 2024 12:30:00 +0000")
        XCTAssertEqual(item.url?.absoluteString, "message://%3Cteam.1%2Btest%40example.com%3E")
        XCTAssertTrue(MailMessageLink.isValid(try XCTUnwrap(item.url)))
        let tagged = try XCTUnwrap(parser.nextResponse())
        XCTAssertEqual(tagged.status(for: "K4"), .ok)
        XCTAssertNil(tagged.status(for: "K"))
        XCTAssertNil(try parser.nextResponse())
    }

    func testServerFlagsQuotedDataAndInputLimits() throws {
        var parser = IMAPResponseParser()
        parser.append(Data("* 123 EXISTS\r\n* OK [UIDVALIDITY 975] mailbox UID validity\r\n".utf8))
        XCTAssertEqual(try parser.nextResponse()?.exists, 123)
        XCTAssertEqual(try parser.nextResponse()?.uidValidity, 975)

        let quoted = #"* 2 FETCH (BODY[HEADER.FIELDS (SUBJECT)]<0> "Subject: a \"quote\" and UID 1234 " UID 44)"#
        parser.append(Data((quoted + "\r\n").utf8))
        let reply = try XCTUnwrap(parser.nextResponse())
        XCTAssertEqual(reply.fetchUID?.uid, 44)
        XCTAssertEqual(IMAPHeader(try XCTUnwrap(reply.headerBytes)).subject, "a \"quote\" and UID 1234")

        parser.append(Data("* 4 FETCH (UID 42 BODY[HEADER.FIELDS (SUBJECT)]<0> {8193}\r\n".utf8))
        XCTAssertThrowsError(try parser.nextResponse()) { error in
            XCTAssertEqual(error as? MailSourceError, .responseTooLarge)
        }
        XCTAssertEqual(try IMAPWire.quote("a\"b\\c"), #""a\"b\\c""#)
        XCTAssertThrowsError(try IMAPWire.quote("a\r\nX LOGOUT"))
    }

    func testMIMEAndHeaderInjection() {
        let header = IMAPHeader(Data((
            "Subject: =?UTF-8?Q?Caf=C3=A9?=\r\n" +
            "\t=?utf-8?Q?_Tuesday?=\r\n" +
            "From: =?UTF-8?B?Sm9zw6k=?= <jose@example.com>\r\n" +
            "Message-ID: <safe@example.com>?other=data\r\n\r\n" +
            "Date: forged"
        ).utf8))
        XCTAssertEqual(header.subject, "Café Tuesday")
        XCTAssertEqual(header.sender, "José <jose@example.com>")
        XCTAssertEqual(header.date, "")
        XCTAssertNil(header.messageURL)
        XCTAssertNil(MailMessageLink.url(for: "<x@example.com%3E>"))
        XCTAssertNil(MailMessageLink.url(for: "<someone\r\n@example.com>"))
    }

    func testMailSearchQuotesASCIIAndUsesAUTF8Literal() throws {
        let ascii = try IMAPWire.textSearch(#" plan "B"\2026 "#)
        XCTAssertEqual(ascii.command, #"UID SEARCH TEXT "plan \"B\"\\2026""#)
        XCTAssertNil(ascii.literal)

        let unicode = try IMAPWire.textSearch("Café")
        XCTAssertEqual(unicode.command, "UID SEARCH CHARSET UTF-8 TEXT {5}")
        XCTAssertEqual(unicode.literal, Data("Café".utf8))

        for input in ["one\r\nK3 LOGOUT", "one\0two", String(repeating: "a", count: 513)] {
            XCTAssertThrowsError(try IMAPWire.textSearch(input)) {
                XCTAssertEqual($0 as? MailSourceError, .invalidSearch)
            }
        }
    }

    func testMailSearchParsesClassicAndExtendedUIDsWithBoundedResults() throws {
        var parser = IMAPResponseParser()
        let manyUIDs = (1...18_000).map(String.init).joined(separator: " ")
        parser.append(Data(("* SEARCH " + manyUIDs + "\r\n" +
            "* ESEARCH (TAG \"K3\") UID ALL 3,40:20,4294967290:4294967295 COUNT 28\r\n" +
            "* SEARCH\r\n" +
            "+ Ready for literal data\r\n").utf8))
        XCTAssertEqual(try parser.nextResponse()?.searchUIDs(limit: 2), [18_000, 17_999])
        XCTAssertEqual(try parser.nextResponse()?.searchUIDs(limit: 3), [UInt32.max, UInt32.max - 1, UInt32.max - 2])
        XCTAssertEqual(try parser.nextResponse()?.searchUIDs(limit: 3), [])
        XCTAssertEqual(try parser.nextResponse()?.words.first, "+")
        XCTAssertNil(try parser.nextResponse())
    }
}
