#if os(macOS)
import Foundation
import SQLite3
import XCTest
@testable import KeylineCore

final class AppleMailSourceTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: home)
        super.tearDown()
    }

    private func database(_ version: Int = 10) -> URL {
        home.appendingPathComponent("Library/Mail/V\(version)/MailData/Envelope Index")
    }

    // Keep the writer open so a reader that ignores committed WAL frames fails.
    private func withStore(_ test: (OpaquePointer) throws -> Void) throws {
        let path = database()
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let status = sqlite3_open(path.path, &handle)
        defer { sqlite3_close(handle) }
        let db = try XCTUnwrap(handle)
        XCTAssertEqual(status, SQLITE_OK)
        try execute(db, """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE subjects(subject TEXT);
            CREATE TABLE addresses(comment TEXT, address TEXT);
            CREATE TABLE mailboxes(url TEXT);
            CREATE TABLE messages(deleted INTEGER, subject_prefix TEXT, subject INTEGER, sender INTEGER,
                                  mailbox INTEGER, message_id INTEGER, date_received INTEGER);
            INSERT INTO subjects VALUES ('Quarterly forecast'), ('Budget 50%_final'), ('Deleted draft');
            INSERT INTO addresses VALUES ('Iris Calder', 'iris@sample.example');
            INSERT INTO mailboxes VALUES ('imap://account/INBOX');
            INSERT INTO messages VALUES (0, 'Re: ', 1, 1, 1, 101, 1700000020),
                                        (0, NULL, 2, 1, 1, 102, 1700000010),
                                        (1, NULL, 3, 1, 1, 103, 1700000030);
            """)
        try test(db)
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        guard status == SQLITE_OK else {
            throw NSError(domain: "MailFixture", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    func testNewestStoreUsesMessageIDsAndPreservesLearningAcrossCopies() throws {
        let old = database(9)
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("obsolete".utf8).write(to: old)
        try withStore { db in
            try execute(db, """
                ALTER TABLE messages ADD COLUMN global_message_id INTEGER;
                CREATE TABLE message_global_data(message_id_header TEXT);
                INSERT INTO message_global_data VALUES ('<plan+7@sample.example>'), ('https://sample.example');
                UPDATE messages SET global_message_id = ROWID;
                INSERT INTO messages VALUES (0, 'Re: ', 1, 1, 1, 101, 1700000000, 1);
                """)
            let reader = AppleMailSource(homeDirectory: home)
            let snapshot = try reader.load()
            XCTAssertFalse(snapshot.hasOlder)
            XCTAssertEqual(snapshot.items.map(\.title), ["Re: Quarterly forecast", "Budget 50%_final"])
            let first = try XCTUnwrap(snapshot.items.first)
            XCTAssertEqual(first.source, .mail)
            XCTAssertTrue(first.id.hasPrefix("mail:local:"))
            XCTAssertFalse(first.id.contains("sample.example"))
            XCTAssertEqual(try XCTUnwrap(first.url), MailMessageLink.url(for: "<plan+7@sample.example>"))
            XCTAssertNil(snapshot.items.last?.url)

            var usage = SearchUsage()
            usage.recordOpen(first, query: "fav")
            XCTAssertNil(usage.forCloudSync().preferredID(for: "fav"))
            try execute(db, "UPDATE messages SET deleted = 1 WHERE ROWID = 1")
            let refreshed = try reader.load()
            let index = SearchIndex(items: refreshed.items)
            XCTAssertEqual(index.search("fav", usage: usage, source: .mail).first?.id, first.id)
        }
    }

    func testTitleModeExcludesSendersAndSnippets() throws {
        try withStore { db in
            try execute(db, """
                ALTER TABLE messages ADD COLUMN summary INTEGER;
                CREATE TABLE summaries(summary TEXT);
                INSERT INTO summaries VALUES ('Confidential quasar excerpt');
                UPDATE messages SET summary = 1 WHERE ROWID = 1;
                """)
            let reader = AppleMailSource(homeDirectory: home)
            let items = try reader.load().items
            let index = SearchIndex(items: items)
            for term in ["Calder", "iris@sample.example", "quasar"] {
                XCTAssertTrue(index.search(term, source: .mail).isEmpty)
                XCTAssertTrue(try reader.matches(term, fullText: false).isEmpty)
                XCTAssertEqual(try reader.matches(term, fullText: true).first?.id, items.first?.id)
            }
            XCTAssertFalse(items.contains { $0.detail.contains("quasar") })
            XCTAssertTrue(try reader.matches("Deleted draft", fullText: true).isEmpty)
        }
    }

    func testLegacyRowsAndLiteralSubjectSearchBeyondTheRecentWindow() throws {
        try withStore { db in
            let reader = AppleMailSource(homeDirectory: home, limit: 1)
            let recent = try reader.load()
            XCTAssertTrue(recent.hasOlder)
            XCTAssertEqual(recent.items.map(\.title), ["Re: Quarterly forecast"])
            XCTAssertNil(recent.items.first?.url, "Numeric message hashes are not RFC Message-IDs")
            XCTAssertEqual(try reader.matches("50%_", fullText: false).map(\.title), ["Budget 50%_final"])
            XCTAssertTrue(try reader.matches("B%dget", fullText: false).isEmpty)
            XCTAssertTrue(try reader.matches("B_dget", fullText: false).isEmpty)
            XCTAssertTrue(try reader.matches("' OR 1=1 --", fullText: false).isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: database().path + "-wal"))
            try execute(db, "UPDATE messages SET deleted = 1 WHERE ROWID = 1")
            XCTAssertEqual(try reader.load().items.map(\.title), ["Budget 50%_final"])
        }
    }

    func testOlderAbbreviationValidatesIdentityAndSkipsReusedRow() throws {
        try withStore { db in
            let reader = AppleMailSource(homeDirectory: home, limit: 1)
            let older = try XCTUnwrap(reader.matches("budget", fullText: false).first)
            var usage = SearchUsage()
            usage.setPreferred(older, for: "fin")
            let (number, id) = try XCTUnwrap(usage.learnedMailRow(query: "fin", source: .mail, fullText: false))
            XCTAssertEqual(try reader.savedItem(rowID: number, id: id), older)
            XCTAssertNil(usage.forCloudSync().learnedMailRow(query: "fin", source: .mail, fullText: false))
            try execute(db, "UPDATE messages SET subject=1 WHERE ROWID=2")
            XCTAssertNil(try reader.savedItem(rowID: number, id: id))
        }
    }

    func testMissingAndMalformedDatabasesAreNeverCreatedOrReplaced() throws {
        let reader = AppleMailSource(homeDirectory: home)
        let path = database()
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertThrowsError(try reader.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        let invalid = Data("unrecognized mail format".utf8)
        try invalid.write(to: path)
        XCTAssertThrowsError(try reader.load())
        XCTAssertEqual(try Data(contentsOf: path), invalid)
    }
}
#endif
