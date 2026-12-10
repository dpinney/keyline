#if os(macOS) || os(Linux)
import Foundation
import XCTest
@testable import KeylineCore

#if os(macOS)
import SQLite3
#else
import CSQLite
#endif

final class SafariLiveHistoryTests: XCTestCase {
    func testReadsChangesAndDeletionsFromAnOpenWAL() throws {
        try withHome { home, source in
            let location = database(for: home)
            try withDatabase(location) { database in
                try execute(database, """
                    PRAGMA journal_mode=WAL;
                    PRAGMA wal_autocheckpoint=0;
                    INSERT INTO history_items VALUES (1, 'https://example.com/report');
                    INSERT INTO history_visits VALUES (1, 1, 724692800, 'First draft');
                    """)
                let manager = FileManager.default
                let parent = location.deletingLastPathComponent().path
                let files = [location.path, location.path + "-wal", location.path + "-shm"]
                for path in files { try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: path) }
                try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent)
                defer {
                    try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent)
                    for path in files { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path) }
                }
                let first = try XCTUnwrap(source.load().items.first)
                XCTAssertEqual(first.title, "First draft")
                XCTAssertTrue(manager.fileExists(atPath: location.path + "-wal"))

                try execute(database, """
                    INSERT INTO history_visits VALUES (2, 1, 724692801, 'Published report');
                    INSERT INTO history_items VALUES (2, 'https://example.com/data');
                    INSERT INTO history_visits VALUES (3, 2, 724692800, 'Underlying data');
                    """)
                let updated = try source.load().items
                XCTAssertEqual(updated.map(\.title), ["Published report", "Underlying data"])
                XCTAssertEqual(updated.first?.id, first.id)
                XCTAssertEqual(SearchIndex(items: updated).search("published report").first?.id, first.id)

                try execute(database, "DELETE FROM history_visits;")
                XCTAssertEqual(try source.load().items, [])
            }
        }
    }

    func testReadsCheckpointedHistoryFromAReadOnlyDirectoryAfterSafariCloses() throws {
        try withHome { home, source in
            let location = database(for: home)
            try withDatabase(location) { database in
                try execute(database, """
                    PRAGMA journal_mode=WAL;
                    INSERT INTO history_items VALUES (1, 'https://example.com/report');
                    INSERT INTO history_visits VALUES (1, 1, 724692800, 'Saved report');
                    PRAGMA wal_checkpoint(TRUNCATE);
                    """)
            }
            let manager = FileManager.default
            // Apple’s SQLite can retain the empty sidecars after the last connection closes.
            let wal = location.path + "-wal"
            if manager.fileExists(atPath: wal) {
                let attributes = try manager.attributesOfItem(atPath: wal)
                let size = try XCTUnwrap(attributes[.size] as? NSNumber)
                guard size.intValue == 0 else { return XCTFail("The fixture WAL was not fully checkpointed") }
                try manager.removeItem(atPath: wal)
            }
            let sharedMemory = location.path + "-shm"
            if manager.fileExists(atPath: sharedMemory) { try manager.removeItem(atPath: sharedMemory) }

            let parent = location.deletingLastPathComponent().path
            try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: location.path)
            try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent)
            defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent) }
            XCTAssertFalse(manager.fileExists(atPath: wal))
            XCTAssertEqual(try source.load().items.map(\.title), ["Saved report"])
            XCTAssertFalse(manager.fileExists(atPath: wal))
        }
    }

    func testMergesProfilesAndPreservesImportedHistoryIdentity() throws {
        try withHome { home, source in
            try withDatabase(database(for: home)) { database in
                try execute(database, """
                    INSERT INTO history_items VALUES (1, 'https://EXAMPLE.com/report');
                    INSERT INTO history_visits VALUES (1, 1, 724692900, 'First draft');
                    """)
            }
            try withDatabase(database(for: home, profile: "28746C92-EAA1-4553-9526-42CC329D254B")) { database in
                try execute(database, """
                    INSERT INTO history_items VALUES (1, 'https://example.com/report');
                    INSERT INTO history_visits VALUES (1, 1, 724692999, '  Published   report  ');
                    INSERT INTO history_items VALUES (2, 'http://example.com/tool');
                    INSERT INTO history_visits VALUES (2, 2, 724692800, NULL);
                    INSERT INTO history_items VALUES (3, 'https://name:password@example.com/');
                    INSERT INTO history_visits VALUES (3, 3, 724692800, 'Embedded credentials');
                    INSERT INTO history_items VALUES (4, 'file:///secret.txt');
                    INSERT INTO history_visits VALUES (4, 4, 724692800, 'Local file');
                    """)
            }

            let live = try source.load().items
            XCTAssertEqual(live.map(\.title), ["Published report", "example.com/tool"])
            XCTAssertEqual(live.map(\.source), [.safari, .safari])
            XCTAssertEqual(live.first?.url?.absoluteString, "https://example.com/report")

            let exportURL = home.appendingPathComponent("History.json")
            try Data("""
                {"metadata":{"data_type":"history","browser_name":"Safari"},"history":[
                {"url":"https://example.com/report","title":"Published report","time_usec":1703000199000000}]}
                """.utf8).write(to: exportURL)
            let importer = SafariHistorySource(directory: home.appendingPathComponent("index", isDirectory: true))
            let imported = try importer.importHistory(url: exportURL)
            XCTAssertEqual(live.first, imported.first)
        }
    }

    func testDifferentiatesMissingEmptyAndUnsupportedDatabases() throws {
        try withHome { home, source in
            let location = database(for: home)
            XCTAssertThrowsError(try source.load()) { error in
                XCTAssertEqual(error as? SafariLiveHistorySource.ReadError, .unavailable)
            }
            try withDatabase(location) { database in
                let empty = try source.load()
                XCTAssertEqual(empty.items, [])
                XCTAssertNil(empty.warning)
                try execute(database, "DROP TABLE history_visits;")
                XCTAssertThrowsError(try source.load()) { error in
                    XCTAssertEqual(error as? SafariLiveHistorySource.ReadError, .unsupportedSchema)
                }
            }
        }
    }

    func testReportsPartialCoverageWhenAProfileCannotBeRead() throws {
        try withHome { home, source in
            try withDatabase(database(for: home)) { database in
                try execute(database, """
                    INSERT INTO history_items VALUES (1, 'https://example.com/');
                    INSERT INTO history_visits VALUES (1, 1, 724692800, 'Default history');
                    """)
            }
            let profile = database(for: home, profile: "28746C92-EAA1-4553-9526-42CC329D254B")
            try withDatabase(profile) { database in
                try execute(database, "DROP TABLE history_visits;")
            }
            let snapshot = try source.load()
            XCTAssertEqual(snapshot.items.map(\.title), ["Default history"])
            XCTAssertEqual(snapshot.warning, .unsupportedSchema)
        }
    }

    private func database(for home: URL, profile: String? = nil) -> URL {
        if let profile {
            return home.appendingPathComponent(
                "Library/Containers/com.apple.Safari/Data/Library/Safari/Profiles/\(profile)/History.db"
            )
        }
        return home.appendingPathComponent("Library/Safari/History.db")
    }

    private func withHome(_ body: (URL, SafariLiveHistorySource) throws -> Void) throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        try body(home, SafariLiveHistorySource(homeDirectory: home))
    }

    private func withDatabase(_ location: URL, _ body: (OpaquePointer) throws -> Void) throws {
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let status = sqlite3_open(location.path, &handle)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(status, SQLITE_OK)
        let database = try XCTUnwrap(handle)
        try execute(database, """
            CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT NOT NULL);
            CREATE TABLE history_visits (id INTEGER PRIMARY KEY, history_item INTEGER, visit_time REAL, title TEXT);
            CREATE INDEX history_visits__last_visit ON history_visits (history_item, visit_time DESC);
            """)
        try body(database)
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        let status = sqlite3_exec(database, sql, nil, nil, nil)
        guard status == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(database))
            throw NSError(domain: "SQLite3", code: Int(status), userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}
#endif
