import Foundation
import XCTest
@testable import KeylineCore

final class LauncherFilesTests: XCTestCase {
    func testSearchLinksKeepJoiningCharactersInsideWordsAndEmoji() throws {
        func request(_ query: String) throws -> LauncherRequest? {
            var parts = try XCTUnwrap(URLComponents(string: "keyline://search"))
            parts.queryItems = [URLQueryItem(name: "q", value: query)]
            return LauncherRequest(url: try XCTUnwrap(parts.url))
        }
        for text in ["کوه\u{200C}نورد", "Team 👩🏽‍💻", "👨‍👩‍👦 Notes", "क्\u{200D}ष"] {
            XCTAssertEqual(try request(text)?.query, text)
        }
        for text in ["a\u{202E}b", "a\u{200B}b", "a\u{2028}b", "a\u{0000}b", "\u{200C}",
                     "a\u{200D}", "\u{200D}b", "a\u{200C} b", "a \u{200D}b", "a\u{200C}\u{200D}b"] {
            XCTAssertNil(try request(text))
        }
    }

    func testInterruptedQuickLookCleanupOnlyRemovesOldPreviewFiles() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let old = try PreviewFiles.create(in: root)
        let empty = try PreviewFiles.create(in: root)
        let active = try PreviewFiles.create(in: root)
        let other = try PreviewFiles.create(in: root)
        let linked = try PreviewFiles.create(in: root)
        let directory = root.appendingPathComponent("unrelated")
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let untouched = directory.appendingPathComponent("Plain.txt")
        let text = Data("Example".utf8)
        try text.write(to: untouched)
        try text.write(to: old.appendingPathComponent("Fastmail Message.txt"))
        try text.write(to: active.appendingPathComponent("Card.txt"))
        try text.write(to: other.appendingPathComponent("keep.pdf"))
        try files.createSymbolicLink(at: linked.appendingPathComponent("link.txt"), withDestinationURL: untouched)
        let link = root.appendingPathComponent("keyline-preview-" + UUID().uuidString)
        try files.createSymbolicLink(at: link, withDestinationURL: directory)
        let launch = Date().addingTimeInterval(1)
        try files.setAttributes([.modificationDate: launch.addingTimeInterval(60)], ofItemAtPath: active.path)
        PreviewFiles.cleanInterrupted(before: launch, in: root)
        for folder in [old, empty] { XCTAssertFalse(files.fileExists(atPath: folder.path)) }
        for folder in [active, directory, other, linked, link] { XCTAssertTrue(files.fileExists(atPath: folder.path)) }
        XCTAssertEqual(try Data(contentsOf: untouched), text)
    }

    func testQuickLookUsesOneBoundedFilenameForDecoratedSeparators() {
        for separator in ["/", "/\u{FE0F}", "/\u{0338}", ":", ":\u{FE0F}", "\n", "\0"] {
            XCTAssertEqual(PreviewFiles.metadataFilename("May\(separator)June"), "May June.txt")
        }
        XCTAssertEqual(PreviewFiles.metadataFilename("/\u{FE0F}"), "Preview.txt")
        XCTAssertEqual(PreviewFiles.metadataFilename("東京 👩🏽‍💻"), "東京 👩🏽‍💻.txt")
        XCTAssertEqual(PreviewFiles.metadataFilename(String(repeating: "a", count: 90)),
                       String(repeating: "a", count: 80) + ".txt")
        let long = PreviewFiles.metadataFilename(String(repeating: "🐦‍🔥", count: 90))
        XCTAssertLessThanOrEqual(long.utf8.count, 184)
        XCTAssertTrue(long.hasSuffix("🐦‍🔥.txt"))
    }

    func testOnlySearchRoutesCanPrefillTheTitleField() throws {
        func request(_ value: String) throws -> String? {
            LauncherRequest(url: try XCTUnwrap(URL(string: value)))?.query
        }
        XCTAssertEqual(try request("keyline://search"), "")
        XCTAssertEqual(try request("keyline://search?q=Grid%20Plan%20%23maybee&open=1"), "Grid Plan #maybee")
        XCTAssertNil(try request("keyline://open?q=something"))
        XCTAssertNil(try request("keyline://search/file"))
        XCTAssertNil(try request("keyline://search?q=title%0Asecond"))
        XCTAssertNil(try request("https://search?q=book"))
        XCTAssertNil(try request("keyline://search?q=" + String(repeating: "a", count: 1_025)))
    }

}
