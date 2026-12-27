import Foundation
import XCTest
import ZIPFoundation
@testable import KeylineCore

final class SafariBookmarkSourceTests: XCTestCase {
    private typealias Entry = SafariBookmarkSource.Entry
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: SafariBookmarkSource { SafariBookmarkSource(directory: root) }
    private let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><DT><H3>BookmarksBar</H3><DL>
        <DT><A HREF="https://portal.example/bluejay">Field Notes</A>
        </DL></DL>
        """

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testImportPersistsAndFailedReplacementLeavesPreviousSnapshot() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Bookmarks.html")
        try Data(html.utf8).write(to: file)
        let original = try source.importBookmarks(url: file)
        XCTAssertEqual(original.map(\.title), ["Field Notes"])
        XCTAssertTrue(try XCTUnwrap(original.first).detail.contains("Favorites"))
        for replacement in ["broken", html.replacingOccurrences(of: "https:", with: "file:")] {
            try Data(replacement.utf8).write(to: file)
            XCTAssertThrowsError(try source.importBookmarks(url: file))
            XCTAssertEqual(try source.load(), original)
        }
        try Data(html.replacingOccurrences(of: "Field Notes", with: "New Title").utf8).write(to: file)
        XCTAssertEqual(try source.importBookmarks(url: file).map(\.title), ["New Title"])
        XCTAssertEqual(try source.load().first?.id, original.first?.id)
        try source.clear()
        XCTAssertTrue(try source.load().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testOnlyWebLinksAreIndexedAndDuplicatesKeepDistinctNames() throws {
        let urls = [
            "https://PORTAL.example/page", "https://portal.example/page", "http://other.example/",
            "file:///etc/hosts", "data:text/plain,hello", "javascript:window.close()", "keyline://search",
            "https:///missing", "https://user:pass@private.example/", "https://portal.example/\\x",
            "https://portal.example/a\nb", "https://example.org/" + String(repeating: "a", count: 8192)
        ]
        var entries = urls.map { Entry(title: "Saved", url: $0, folders: []) }
        entries.append(Entry(title: "Shortcut", url: "https://portal.example/page", folders: []))
        let rows = try SafariBookmarkSource.items(entries)
        XCTAssertEqual(rows.map(\.title), ["Saved", "Saved", "Shortcut"])
        XCTAssertEqual(rows.compactMap { $0.url?.absoluteString },
                       ["https://portal.example/page", "http://other.example/", "https://portal.example/page"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 3)
    }

    func testLearningSurvivesMovesAndRenamesAndRemainsLocal() throws {
        let url = "https://portal.example/bluejay"
        let old = try XCTUnwrap(SafariBookmarkSource.items([Entry(title: "Notes", url: url, folders: [])]).first)
        let row = try XCTUnwrap(SafariBookmarkSource.items([
            Entry(title: "Field Notes", url: url, folders: ["Quasar"])
        ]).first)
        let index = SearchIndex(items: [row])
        XCTAssertEqual(index.search("fn", source: .bookmark), [row])
        for key in ["quasar", "bluejay"] {
            XCTAssertTrue(index.search(key).isEmpty)
            XCTAssertEqual(index.search(key, source: .bookmark, fullText: true), [row])
        }
        var usage = SearchUsage()
        usage.recordOpen(old, query: "zebra")
        XCTAssertEqual(usage.learnedID(for: "zebra", source: .bookmark, fullText: false), row.id)
        XCTAssertEqual(index.search("zebra", usage: usage), [row])
        XCTAssertEqual(usage.openCount(for: row), 1)
        XCTAssertEqual(usage.forCloudSync().openCount(for: row), 0)
        XCTAssertNil(usage.forCloudSync().preferredID(for: "zebra"))
    }

    func testSamePageKeepsLearnedHistoryTargetAfterRanking() throws {
        let saved = try XCTUnwrap(SafariBookmarkSource.items([
            Entry(title: "Journal", url: "https://portal.example", folders: [])
        ]).first)
        let history = try XCTUnwrap(SafariHistorySource().searchItems(from: [
            .init(url: try XCTUnwrap(URL(string: "https://portal.example/")), title: "Journal", lastVisitMicroseconds: 1)
        ]).first)
        var usage = SearchUsage()
        let index = SearchIndex(items: [saved, history])
        usage.recordOpen(history, query: "journal")
        let ranked = index.search("journal", usage: usage)
        XCTAssertEqual(ranked.count, 2)
        XCTAssertEqual(SafariBookmarkSource.uniquePages(in: ranked), [history])
        XCTAssertEqual(index.search("journal", usage: usage, source: .bookmark), [saved])
        usage.setPreferred(saved, for: "journal")
        XCTAssertEqual(SafariBookmarkSource.uniquePages(in: index.search("journal", usage: usage)), [saved])
    }

    func testLateBookmarkDoesNotReplaceSelectedHistoryRow() throws {
        let saved = try XCTUnwrap(SafariBookmarkSource.items([
            Entry(title: "Journal", url: "https://portal.example", folders: [])
        ]).first)
        let history = try XCTUnwrap(SafariHistorySource().searchItems(from: [
            .init(url: try XCTUnwrap(URL(string: "https://portal.example/")), title: "Project Journal", lastVisitMicroseconds: 1)
        ]).first)
        let unrelated = SearchItem(id: "drive:journal", title: "Journal A", detail: "", url: saved.url,
                                   source: .drive, icon: "doc")
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [history, unrelated])
        let selected = try XCTUnwrap(ranking.search("journal").dropFirst().first)
        XCTAssertEqual(selected, history)
        ranking.index = SearchIndex(items: [history, unrelated, saved])
        let ranked = ranking.search("journal", retaining: selected.id)
        XCTAssertEqual(SafariBookmarkSource.uniquePages(in: ranked), [saved, unrelated])
        let displayed = SafariBookmarkSource.uniquePages(in: ranked, retaining: selected.id)
        XCTAssertEqual(displayed.count, 2)
        XCTAssertTrue(displayed.contains(history))
        XCTAssertTrue(displayed.contains(unrelated))
        XCTAssertEqual(SafariBookmarkSource.uniquePages(in: [saved], retaining: selected.id), [saved])
    }

    func testLocalizedZIPKeepsBookmarksAndHistorySeparate() throws {
        let folder = root.appendingPathComponent("Safari")
        let zip = root.appendingPathComponent("Safari.zip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(html.utf8).write(to: folder.appendingPathComponent("Favoris.html"))
        let history = """
            {"metadata":{"browser_name":"Safari","data_type":"history"},
             "history":[{"url":"https://history.example/","title":"Visited","time_usec":1000}]}
            """
        try Data(history.utf8).write(to: folder.appendingPathComponent("Historique.json"))
        try Data("URL,Password\nhttps://private.example/,secret".utf8).write(to: folder.appendingPathComponent("Passwords.csv"))
        try FileManager.default.zipItem(at: folder, to: zip, compressionMethod: .deflate)
        try FileManager.default.removeItem(at: folder)
        let visits = SafariHistorySource(directory: root)
        XCTAssertEqual(try source.importBookmarks(url: zip).map(\.title), ["Field Notes"])
        XCTAssertTrue(try visits.load().isEmpty)
        XCTAssertEqual(try visits.importHistory(url: zip).map(\.title), ["Visited"])
        XCTAssertEqual(try source.load().map(\.title), ["Field Notes"])
        let cached = try Data(contentsOf: root.appendingPathComponent("bookmarks.json"))
        XCTAssertFalse(String(decoding: cached, as: UTF8.self).contains("secret"))
    }

    #if os(macOS)
    func testLiveRefreshDetectsUnchangedReplacedAndDeletedFiles() throws {
        let path = root.appendingPathComponent("Library/Safari/Bookmarks.plist")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        func write(_ title: String) throws {
            let leaf: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://portal.example/",
                                       "URIDictionary": ["title": title]]
            let tree: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Children": [leaf]]
            let data = try PropertyListSerialization.data(fromPropertyList: tree, format: .binary, options: 0)
            try data.write(to: path, options: .atomic)
        }
        try write("Old")
        let first = try XCTUnwrap(source.live(after: nil, home: root))
        XCTAssertEqual(first.items.map(\.title), ["Old"])
        XCTAssertNil(try source.live(after: first.stamp, home: root))
        try write("New")
        let next = try XCTUnwrap(source.live(after: first.stamp, home: root))
        XCTAssertEqual(next.items.map(\.title), ["New"])
        XCTAssertEqual(first.items.first?.id, next.items.first?.id)
        try FileManager.default.removeItem(at: path)
        XCTAssertThrowsError(try source.live(after: next.stamp, home: root)) { error in
            XCTAssertEqual(error as? SafariBookmarkSource.Failure, .unavailable)
        }
        XCTAssertTrue(try source.load().isEmpty)
    }
    #endif
}
