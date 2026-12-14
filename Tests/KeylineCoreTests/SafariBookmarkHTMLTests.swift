import Foundation
import XCTest
@testable import KeylineCore

final class SafariBookmarkHTMLTests: XCTestCase {
    private func parse(_ html: String) throws -> [SafariBookmarkSource.Entry] {
        try SafariBookmarkHTML.parse(Data(html.utf8))
    }

    func testSafariExportPreservesFavoriteFoldersAndUnicode() throws {
        let entries = try parse("""
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <HTML><META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
            <Title>Signets</Title><H1>Signets</H1>
            <DT><H3 FOLDED>BookmarksBar</H3>
            <DL><p>
                <DT><H3>One &amp; Two</H3>
                <DL><p>
                    <DT><A HREF="https://sample.example/?x=1&amp;y=2">Café &#x1F4DA; &lt;3</A>
                </DL><p>
                <DT><A HREF='https://jp.example/'>日本 &quot;計画&quot;</A>
            </DL><p>
            <DT><H3 FOLDED>BookmarksMenu</H3>
            <DL><p><DT><A HREF=https://other.example/>Text&#39;s&nbsp;here</A></DL><p>
            </HTML>
            """)
        XCTAssertEqual(entries, [
            .init(title: "Café 📚 <3", url: "https://sample.example/?x=1&y=2", folders: ["Favorites", "One & Two"]),
            .init(title: "日本 \"計画\"", url: "https://jp.example/", folders: ["Favorites"]),
            .init(title: "Text's here", url: "https://other.example/", folders: [])
        ])
    }

    func testIgnoresReadingListAndNonLinkMarkup() throws {
        let entries = try parse("""
            <!doctype netscape-bookmark-file-1>
            <!-- This is an automatically generated file. <DT><A HREF="https://bogus/">Bogus</A> -->
            <dl>
            <dt><h3 id='com.apple.ReadingList'>Liste de lecture</h3><dl>
                <dt><h3>One</h3><dl><dt><a href="https://reader/">Read</a></dl>
                <dt><a href="https://reader2/">Read 2</a>
            </dl>
            <dt><h3>com.apple.ReadingList</h3><dl><dt><a href='https://reader3/'>Read 3</a></dl>
            <dt><h3>Work</h3><dl>
                <script>"<dt><a href='https://bogus/'>Bogus</a>"</script>
                <dt><a data-href="https://bogus/">No link</a>
                <dt><a add_date="1" title='a > b href="https://bogus/"'
                       HrEf = 'https://real.example/?q=a&amp;amp;b' icon="ignored"> Real <b>site</b> </a>
            </dl></dl>
            """)
        XCTAssertEqual(entries, [.init(title: "Real site", url: "https://real.example/?q=a&amp;b", folders: ["Work"])])
    }

    func testRejectsUnrelatedOrDamagedDocumentsAndExcessiveNesting() throws {
        for html in ["", "<html><a href='https://sample.example/'>Just a page</a></html>",
                     "<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF='truncated",
                     "<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF='https://sample.example/'>Missing close",
                     "<!DOCTYPE NETSCAPE-Bookmark-file-1>" + String(repeating: "<dl>", count: 65) + String(repeating: "</dl>", count: 65)] {
            XCTAssertThrowsError(try parse(html))
        }
        XCTAssertThrowsError(try SafariBookmarkHTML.parse(Data([0xff, 0, 0xf0])))
    }
}
