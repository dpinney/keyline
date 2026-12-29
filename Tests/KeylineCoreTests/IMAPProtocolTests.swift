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

        let subject = try IMAPWire.textSearch(#" plan "B"\2026 "#, subjectOnly: true)
        XCTAssertEqual(subject.command, #"UID SEARCH SUBJECT "plan \"B\"\\2026""#)
        XCTAssertNil(subject.literal)
        let international = try IMAPWire.textSearch("Café", subjectOnly: true)
        XCTAssertEqual(international.command, "UID SEARCH CHARSET UTF-8 SUBJECT {5}")
        XCTAssertEqual(international.literal, unicode.literal)

        for input in ["one\r\nK3 LOGOUT", "one\0two", String(repeating: "a", count: 513)] {
            XCTAssertThrowsError(try IMAPWire.textSearch(input, subjectOnly: true))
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

    private func replies(_ wire: String) throws -> [IMAPResponse] {
        var parser = IMAPResponseParser()
        parser.append(Data((wire + "\r\n").utf8))
        var responses: [IMAPResponse] = []
        while let response = try parser.nextResponse() { responses.append(response) }
        return responses
    }

    private func selected(_ count: Int) throws -> [IMAPResponse] {
        try replies("* \(count) EXISTS\r\n* OK [UIDVALIDITY 7] selected")
    }

    private func message(_ uid: Int, id: String, subject: String) throws -> IMAPResponse {
        let header = "Subject: \(subject)\r\nTo: Alex\r\nMessage-ID: <\(id)@example.com>\r\n\r\n"
        let wire = "* 1 FETCH (UID \(uid) BODY[HEADER.FIELDS (SUBJECT TO MESSAGE-ID)] {\(header.utf8.count)}\r\n"
        return try XCTUnwrap(replies(wire + header + ")").first)
    }

    func testListDiscoversSpecialUseAndRejectsUnsafeOrUnselectableNames() throws {
        let listing = try replies([
            #"* LIST () "/" "Sent Messages""#,
            #"* LIST (\NoSelect \Archive) "/" Archive"#,
            #"* LIST (\Sent \HasNoChildren) "/" "Old/Envoy\"es""#,
            #"* LIST (\Archive) NIL {8}"# + "\r\nDeposits",
            #"* LIST (\Sent) "/" {8}"# + "\r\nA\r\nK1 NO",
            #"* LIST (\Trash) "/" Archive"#
        ].joined(separator: "\r\n"))
        XCTAssertEqual(IMAPMailbox.discover(listing), [
            IMAPMailbox(role: .sent, name: #"Old/Envoy"es"#),
            IMAPMailbox(role: .archive, name: "Deposits")
        ])
        let aliases = try replies("* LIST () \"/\" Sent\r\n* LIST () \"/\" \"Archive\"")
        XCTAssertEqual(IMAPMailbox.discover(aliases).map(\.role), [.sent, .archive])
        let excluded = try replies("* LIST (\\NoSelect) \"/\" Sent\r\n* LIST (\\Trash) \"/\" Archive")
        XCTAssertTrue(IMAPMailbox.discover(excluded).isEmpty)
    }

    func testHeaderIndexSeparatesFolderUIDsAndPrefersInboxForCopies() async throws {
        var folder = ""
        var windows = 0
        let result = try await IMAPMailResults.read(accountID: "example", search: nil) { command, _ in
            switch command {
            case #"LIST "" "*""#:
                return try self.replies("* LIST () \"/\" \"Sent Messages\"\r\n* LIST () \"/\" Archive")
            case "EXAMINE INBOX", #"EXAMINE "Sent Messages""#, #"EXAMINE "Archive""#:
                folder = command
                return try self.selected(1_500)
            case "FETCH 501,1500 (UID)":
                windows += 1
                return try self.replies("* 501 FETCH (UID 770)\r\n* 1500 FETCH (UID 9999)")
            default:
                XCTAssertTrue(command.hasPrefix("UID FETCH 770:9999 (UID BODY.PEEK"))
                let isSent = folder.contains("Sent")
                XCTAssertEqual(command.contains("FROM TO DATE"), isSent)
                let id = folder.contains("Archive") ? "original" : isSent ? "reply" : "original"
                return try [self.message(9999, id: id, subject: isSent ? "Reply" : "Original"),
                            self.message(1, id: "unrequested", subject: "Outside this range")]
            }
        }
        XCTAssertEqual(windows, 3)
        XCTAssertFalse(result.partial)
        XCTAssertEqual(result.items.map(\.title), ["Original", "Reply"])
        XCTAssertEqual(result.items[0].id, "mail:example:INBOX:7:9999")
        XCTAssertTrue(result.items[1].id.hasPrefix("mail:example:SENT."))
        XCTAssertEqual(result.items[1].detail, "Sent · To Alex")
        XCTAssertEqual(result.items[1].url, MailMessageLink.url(for: "<reply@example.com>"))
    }

    func testFullTextSearchRunsInEachMailboxAndSharesTheResultLimit() async throws {
        let search = try IMAPWire.textSearch("Café")
        var folder = 0
        var searches = 0
        let result = try await IMAPMailResults.read(accountID: "example", search: search) { command, literal in
            if command.hasPrefix("EXAMINE ") {
                folder += 1
                return try self.selected(100)
            }
            if command.hasPrefix("LIST ") { throw MailSourceError.commandRejected }
            if command == search.command {
                searches += 1
                XCTAssertEqual(literal, search.literal)
                return try self.replies("* ESEARCH UID ALL 1:100")
            }
            XCTAssertTrue(command.hasPrefix("UID FETCH 100,99,98"))
            return try (40...100).map { try self.message($0, id: "\(folder)-\($0)", subject: "\(folder)-\($0)") }
        }
        XCTAssertEqual(searches, 3)
        XCTAssertTrue(result.partial)
        XCTAssertNil(result.coverageWarning)
        XCTAssertEqual(result.items.count, 60)
        XCTAssertEqual(Set(result.items.map(\.id)).count, 60)
        XCTAssertEqual(result.items.prefix(3).map(\.title), ["1-100", "2-100", "3-100"])
        XCTAssertEqual(result.items.last?.title, "3-81")
    }

    func testSearchReportsTruncationEvenWhenDuplicateHeadersHideTheCutoff() async throws {
        // One Inbox message has two copies. With 61 matches all distinct
        // messages fit. With 62 matches the oldest UID is beyond the fetch.
        for count in [60, 61, 62] {
            let search = try IMAPWire.textSearch("report")
            let result = try await IMAPMailResults.read(accountID: "example", search: search) { command, _ in
                if command == "EXAMINE INBOX" { return try self.selected(count) }
                if command.hasPrefix("LIST ") { return try self.replies("* LIST () NIL Sent\r\n* LIST () NIL Archive") }
                if command.hasPrefix("EXAMINE ") { return try self.selected(0) }
                if command == search.command { return try self.replies("* ESEARCH UID ALL 1:\(count)") }
                let start = max(1, count - IMAPMailResults.searchLimit)
                let ids = (start...count).reversed().map(String.init).joined(separator: ",")
                XCTAssertTrue(command.hasPrefix("UID FETCH \(ids) ("))
                return try (start...count).map { uid in
                    try self.message(uid, id: uid == 10 ? "11" : "\(uid)", subject: "Report")
                }
            }
            XCTAssertEqual(result.items.count, min(count - 1, 60))
            XCTAssertEqual(result.partial, count == 62)
            XCTAssertNil(result.coverageWarning)
        }
    }

    func testSearchReportsMissingHeadersWithoutDiscardingOtherHits() async throws {
        let search = try IMAPWire.textSearch("report")
        let result = try await IMAPMailResults.read(accountID: "example", search: search) { command, _ in
            if command == "EXAMINE INBOX" { return try self.selected(0) }
            if command.hasPrefix("LIST ") { return try self.replies("* LIST () NIL Sent\r\n* LIST () NIL Archive") }
            if command == #"EXAMINE "Sent""# { return try self.selected(0) }
            if command == #"EXAMINE "Archive""# { return try self.selected(2) }
            if command == search.command { return try self.replies("* SEARCH 18 42") }
            XCTAssertTrue(command.hasPrefix("UID FETCH 42,18 ("))
            return try [self.message(18, id: "found", subject: "Report")]
        }
        XCTAssertEqual(result.items.map(\.title), ["Report"])
        XCTAssertTrue(result.partial)
    }

    func testRejectedSentKeepsArchiveAndReportsPartialCoverage() async throws {
        let result = try await IMAPMailResults.read(accountID: "example", search: IMAPWire.textSearch("guide")) {
            command, _ in
            switch command {
            case "EXAMINE INBOX": return try self.selected(0)
            case #"LIST "" "*""#: return try self.replies("* LIST () NIL Sent\r\n* LIST () NIL Archive")
            case #"EXAMINE "Sent""#: throw MailSourceError.commandRejected
            case #"EXAMINE "Archive""#: return try self.selected(8)
            case #"UID SEARCH TEXT "guide""#: return try self.replies("* SEARCH 8")
            default:
                XCTAssertTrue(command.hasPrefix("UID FETCH 8 ("))
                return try [self.message(8, id: "guide", subject: "Guide")]
            }
        }
        XCTAssertTrue(result.partial)
        XCTAssertTrue(result.coverageWarning?.contains("Sent") == true)
        XCTAssertEqual(result.items.first?.title, "Guide")
        XCTAssertTrue(result.items.first?.id.hasPrefix("mail:example:ARCHIVE.") == true)
        let snapshot = MailSnapshot(username: "test", items: result.items, updatedAt: Date(), credentialsPersisted: false,
                                    credentialWarning: "Session only.", coverageWarning: result.coverageWarning)
        XCTAssertEqual(snapshot.statusMessage, "Session only. iCloud Mail could not search Sent.")
    }

    func testInboxFailureAndCancellationNeverPublishPartialSuccess() async throws {
        do {
            _ = try await IMAPMailResults.read(accountID: "example", search: nil) { command, _ in
                XCTAssertEqual(command, "EXAMINE INBOX")
                throw MailSourceError.commandRejected
            }
            XCTFail("A broken Inbox must not replace the working account")
        } catch MailSourceError.commandRejected {}
        do {
            _ = try await IMAPMailResults.read(accountID: "example", search: nil) { command, _ in
                if command == "EXAMINE INBOX" { return try self.selected(0) }
                throw CancellationError()
            }
            XCTFail("A cancelled query must not publish even a completed Inbox")
        } catch is CancellationError {}
    }
}
