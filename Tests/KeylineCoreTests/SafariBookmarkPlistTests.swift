import Foundation
import XCTest
@testable import KeylineCore

final class SafariBookmarkPlistTests: XCTestCase {
    private typealias Node = [String: Any]
    private typealias Entry = SafariBookmarkSource.Entry

    private func folder(_ title: String, _ children: [Node]) -> Node {
        ["WebBookmarkType": "WebBookmarkTypeList", "Title": title, "Children": children]
    }

    private func link(_ name: String, _ url: String) -> Node {
        ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": url,
         "URIDictionary": ["title": name], "ReadingListNonSync": ["neverFetchMetadata": false]]
    }

    private func data(_ root: Node, _ format: PropertyListSerialization.PropertyListFormat = .binary) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: root, format: format, options: 0)
    }

    func testBinaryAndXMLPreserveOrderAndNestedFavorites() throws {
        var renamed = link("Old title", "https://example.com/a?x=1&y=2")
        renamed["Title"] = "Résumé ⚡"
        let root = folder("", [
            folder("BookmarksBar", [folder("Boston", [renamed])]),
            folder("bookmarksMENU", [link("News", "https://example.com/news")]),
            folder("Work", [folder("BookmarksBar", [link("Tools", "https://example.com/tools")])])
        ])
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            let rows = try SafariBookmarkPlist.parse(data(root, format))
            XCTAssertEqual(rows, [
                Entry(title: "Résumé ⚡", url: "https://example.com/a?x=1&y=2", folders: ["Favorites", "Boston"]),
                Entry(title: "News", url: "https://example.com/news", folders: []),
                Entry(title: "Tools", url: "https://example.com/tools", folders: ["Work", "BookmarksBar"])
            ])
        }
    }

    func testReadingListAndHistoryProxiesAreExcludedButUserFoldersRemain() throws {
        let leaf = link("Link", "https://example.com")
        var tagged = leaf
        tagged["ReadingList"] = ["DateAdded": Date(timeIntervalSince1970: 1)]
        var localized = folder("Favoris", [leaf])
        localized["WebBookmarkIdentifier"] = "bookmarksBAR"
        let root: Node = ["WebBookmarkFileVersion": 1, "Children": [
            ["WebBookmarkType": "WebBookmarkTypeProxy", "WebBookmarkIdentifier": "History", "Children": [leaf]],
            folder("COM.APPLE.ReadingList", [leaf]),
            tagged,
            folder("History", [leaf]),
            localized,
            ["WebBookmarkType": "WebBookmarkTypeList", "Title": "Empty"]
        ] as [Node]]
        XCTAssertEqual(try SafariBookmarkPlist.parse(data(root)), [
            Entry(title: "Link", url: "https://example.com", folders: ["History"]),
            Entry(title: "Link", url: "https://example.com", folders: ["Favorites"])
        ])
    }

    func testEmptyLibraryIsDistinctFromInvalidOrUnrelatedData() throws {
        XCTAssertTrue(try SafariBookmarkPlist.parse(data(folder("", []))).isEmpty)
        XCTAssertThrowsError(try SafariBookmarkPlist.parse(Data("broken".utf8)))
        XCTAssertThrowsError(try SafariBookmarkPlist.parse(data(["Children": []])))
        XCTAssertThrowsError(try SafariBookmarkPlist.parse(data(link("A", "https://example.com"))))
        XCTAssertThrowsError(try SafariBookmarkPlist.parse(data(folder("", [
            ["WebBookmarkType": "WebBookmarkTypeList", "Children": "broken"]
        ]))))
    }

    func testBoundsOnLabelsAndFolderNesting() throws {
        let long = String(repeating: "x", count: 600)
        var tree = folder(long, [link(long, "https://example.com")])
        let first = try XCTUnwrap(SafariBookmarkPlist.parse(data(folder("", [tree]))).first)
        XCTAssertEqual(first.title.count, 512)
        XCTAssertEqual(first.folders.first?.count, 512)
        for _ in 0..<65 { tree = folder("Deeper", [tree]) }
        let deep = try data(tree)
        XCTAssertThrowsError(try SafariBookmarkPlist.parse(deep))
    }
}
