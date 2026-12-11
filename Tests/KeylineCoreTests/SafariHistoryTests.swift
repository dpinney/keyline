import Foundation
import XCTest
@testable import KeylineCore

#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

final class SafariHistoryTests: XCTestCase {
    func testImportsHistoryAndKeepsOnlyTheLatestWebVisitPerURL() throws {
        try withFixture { directory, source in
            let url = try write(
                export([
                    #"{"url":"https://EXAMPLE.org/research","title":"Older","time_usec":1730000000000000,"visits_count":2}"#,
                    #"{"url":"https://example.org/research","title":"Research   notes","time_usec":1731000000000000,"visits_count":3}"#,
                    #"{"url":"https://example.net/a","time_usec":1720000000000000}"#,
                    #"{"url":"javascript:alert(0)","title":"Script","time_usec":1730000000000000}"#,
                    #"{"url":"https://user:password@example.org/","time_usec":1730000000000000}"#,
                    #"{"url":"https://bad.example.org/","time_usec":"invalid"}"#,
                    #"null"#,
                ]),
                to: directory.appendingPathComponent("履歴 — 仕事.json")
            )

            XCTAssertEqual(try source.load(), [])
            let items = try source.importHistory(url: url)
            XCTAssertEqual(items.map(\.title), ["Research notes", "example.net/a"])
            XCTAssertEqual(items.map(\.source), [.safari, .safari])
            XCTAssertEqual(items.first?.url?.absoluteString, "https://example.org/research")
            XCTAssertTrue(items[0].detail.hasPrefix("example.org/research · "))
            let index = SearchIndex(items: items)
            XCTAssertTrue(index.search("example.org/research").isEmpty)
            XCTAssertEqual(index.search("example.org/research", fullText: true).first?.id, items[0].id)
            XCTAssertEqual(try source.load(), items)
        }
    }

    func testRejectsNonHistoryAndMalformedExportsWithoutChangingSavedHistory() throws {
        try withFixture { directory, source in
            let history = try write(
                export([#"{"url":"https://example.com","title":"Start","time_usec":1730000000000000}"#]),
                to: directory.appendingPathComponent("History.json")
            )
            let original = try source.importHistory(url: history)

            let cards = try write(
                #"{"metadata":{"browser_name":"Safari","data_type":"payment_cards"},"payment_cards":[{"card_number":"0000000000000000"}]}"#,
                to: directory.appendingPathComponent("History — renamed.json")
            )
            let broken = try write(
                #"{"metadata":{"browser_name":"Safari","data_type":"history"},"history":"invalid"}"#,
                to: directory.appendingPathComponent("History — broken.json")
            )
            XCTAssertThrowsError(try source.importHistory(url: cards))
            XCTAssertThrowsError(try source.importHistory(url: broken))
            XCTAssertEqual(try source.load(), original)
        }
    }

    func testNewSnapshotReplacesOldHistoryAndClearIsIdempotent() throws {
        try withFixture { directory, source in
            let history = directory.appendingPathComponent("History.json")
            let first = try source.importHistory(url: write(
                export([
                    #"{"url":"https://example.com","title":"Old title","time_usec":1730000000000000}"#,
                    #"{"url":"https://example.org","title":"Old item","time_usec":1730000000000000}"#,
                ]),
                to: history
            ))
            let second = try source.importHistory(url: write(
                export([#"{"url":"https://example.com","title":"New title","time_usec":1731000000000000}"#]),
                to: history
            ))
            XCTAssertEqual(second.map(\.title), ["New title"])
            XCTAssertEqual(first.first { $0.title == "Old title" }?.id, second.first?.id)
            XCTAssertEqual(try source.load(), second)

            try source.clear()
            try source.clear()
            XCTAssertEqual(try source.load(), [])
        }
    }

    func testRejectsOversizedJSONBeforeReadingIt() throws {
        try withFixture { directory, source in
            let history = try write("", to: directory.appendingPathComponent("History.json"))
            let file = try FileHandle(forWritingTo: history)
            defer { try? file.close() }
            try file.truncate(atOffset: 25 * 1_024 * 1_024)
            XCTAssertThrowsError(try source.importHistory(url: history)) { error in
                XCTAssertTrue(error.localizedDescription.contains("too large"))
            }
            XCTAssertEqual(try source.load(), [])
        }
    }

    #if canImport(ZIPFoundation)
    func testImportsLocalizedHistoryForAllProfilesAndIgnoresOtherArchiveEntries() throws {
        try withFixture { directory, source in
            let path = directory.appendingPathComponent("Safari.zip")
            let archive = try Archive(url: path, accessMode: .create)
            try add(to: archive, path: "Historique — Personnel.json", text: export([
                #"{"url":"https://personal.example.com","title":"Personal","time_usec":1730000000000000}"#,
                #"{"url":"https://shared.example.com","title":"Older","time_usec":1730000000000000}"#,
            ]))
            try add(to: archive, path: "履歴—仕事.json", text: export([
                #"{"url":"https://work.example.com","title":"Work","time_usec":1730500000000000}"#,
                #"{"url":"https://shared.example.com","title":"Shared","time_usec":1731000000000000}"#,
            ]))
            try add(
                to: archive,
                path: "Geschichte.json",
                text: #"{"metadata":{"browser_name":"Safari","data_type":"extensions"},"extensions":[{"identifier":"ignored"}]}"#
            )
            try add(
                to: archive,
                path: "PaymentCards.json",
                text: #"{"metadata":{"browser_name":"Safari","data_type":"payment_cards"},"payment_cards":[{"card_number":"0000000000000000"}]}"#
            )
            try add(to: archive, path: "Passwords.csv", text: "ignored")
            try add(to: archive, path: "__MACOSX/._History.json", text: "ignored")

            let items = try source.importHistory(url: path)
            XCTAssertEqual(items.map(\.title), ["Shared", "Work", "Personal"])
            XCTAssertEqual(try source.load(), items)
        }
    }

    private func add(to archive: Archive, path: String, text: String) throws {
        let data = Data(text.utf8)
        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) {
            position, size in
            let start = Int(position)
            return data.subdata(in: start..<(start + size))
        }
    }
    #endif

    private func export(_ entries: [String]) -> String {
        """
        {"metadata":{"browser_name":"Safari","browser_version":"18.2","data_type":"history",
        "export_time_usec":1731000000000000,"schema_version":1},"history":[\(entries.joined(separator: ","))]}
        """
    }

    private func write(_ text: String, to url: URL) throws -> URL {
        try Data(text.utf8).write(to: url)
        return url
    }

    private func withFixture(_ body: (URL, SafariHistorySource) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = SafariHistorySource(directory: directory.appendingPathComponent("index", isDirectory: true))
        try body(directory, source)
    }
}
