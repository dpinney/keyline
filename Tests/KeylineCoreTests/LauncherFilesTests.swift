import Foundation
import XCTest
@testable import KeylineCore

final class LauncherFilesTests: XCTestCase {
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

    private func row(_ id: String, path: String? = nil, source: SearchSource = .files) -> SearchItem {
        SearchItem(id: id, title: "Notes #1.pdf", detail: "", url: path.map { URL(fileURLWithPath: $0) },
                   source: source, icon: "doc")
    }

    func testSameLocationThroughPinNestedFoldersAndSpotlightKeepsRankOrSelection() {
        let root = UUID(), nested = UUID()
        let path = "/Docs/Plan/Notes #1.pdf"
        let pin = row("pin:1")
        let spot = row("spotlight:A", path: path)
        let file = row("file:\(root):Plan/Notes #1.pdf")
        let second = row("file:\(nested):Notes #1.pdf")
        let other = row("file:\(root):Draft/Notes #1.pdf")
        let drive = row("drive:cloud", source: .drive)
        let locations = FileSearchLocations(roots: [root: "/Docs", nested: "/Docs/Plan"], pins: [pin.id: path])
        let rows = [spot, file, pin, other, second, drive]
        XCTAssertEqual(locations.unique(rows, retaining: nil), [spot, other, drive])
        XCTAssertEqual(locations.unique(rows, retaining: pin.id), [pin, other, drive])
        XCTAssertEqual(locations.unique(rows, retaining: second.id), [other, second, drive])
        XCTAssertEqual(locations.unique([file, second, spot], retaining: pin.id), [file])
        XCTAssertNil(file.url)
    }

    func testPinKeepsHandoffOnlyThroughOneIndexedGrantAtTheSameLocation() {
        let root = UUID(), nested = UUID()
        let path = "/Docs/Plan/Notes #1.pdf"
        let pin = row("pin:sample")
        let spot = row("spotlight:sample", path: path)
        let file = row("file:\(root):Plan/Notes #1.pdf")
        let other = row("file:\(nested):Notes #1.pdf")
        let index = SearchIndex(items: [pin, file, other])
        var locations = FileSearchLocations(roots: [root: "/Docs"], pins: [pin.id: path])
        XCTAssertEqual(locations.grantedCopy(of: pin, in: index), file)
        XCTAssertEqual(locations.grantedCopy(of: spot, in: index), file)
        XCTAssertNil(locations.grantedCopy(of: pin, in: SearchIndex(items: [pin, other])))
        locations.roots[nested] = "/Docs/Plan"
        XCTAssertNil(locations.grantedCopy(of: pin, in: index))
        locations.roots = [root: "/Doc"]
        XCTAssertNil(locations.grantedCopy(of: pin, in: index))
        locations.roots.removeAll()
        XCTAssertNil(locations.grantedCopy(of: spot, in: index))
    }

    func testUntitledGrantsAndIdenticalNamesNeverImplySharedIdentity() {
        let root = UUID(), missing = UUID()
        let pin = row("pin:A")
        let file = row("file:\(root):Docs/Notes #1.pdf")
        let unrelated = row("file:\(missing):Docs/Notes #1.pdf")
        let malformed = row("file:\(root):Docs/../Docs/Notes #1.pdf")
        var locations = FileSearchLocations(roots: [root: "/"], pins: [pin.id: "/Docs/Notes #1.pdf"])
        let rows = [pin, file, unrelated, malformed]
        XCTAssertEqual(locations.unique(rows, retaining: file.id), [file, unrelated, malformed])
        locations.pins[pin.id] = "/Migrated/Docs/Notes #1.pdf"
        XCTAssertEqual(locations.unique(rows, retaining: nil), rows)
        locations.roots = [root: "/Migrated/"]
        XCTAssertEqual(locations.unique(rows, retaining: nil), [pin, unrelated, malformed])
        locations.roots.removeAll()
        XCTAssertEqual(locations.unique(rows, retaining: nil), rows)
    }

    func testDuplicateFilesRefillTheWindowWithoutOverridingLearnedPin() {
        let root = UUID()
        let file = row("file:\(root):Notes #1.pdf")
        let pin = row("pin:1")
        let paths = FileSearchLocations(roots: [root: "/Docs"], pins: [pin.id: "/Docs/Notes #1.pdf"])
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [file, pin] + (0..<40).map { row("z:\($0)") })
        ranking.usage.setPreferred(pin, for: "notes")
        let displayed = ranking.search("notes") { paths.unique($0, retaining: nil) }
        XCTAssertEqual(displayed.count, 32)
        XCTAssertEqual(displayed.first, pin)
        XCTAssertFalse(displayed.contains(file))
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

    func testFreshLaunchRestoresOnlyGrantedTitlesAndForgettingWinsOverDelayedSaves() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = FolderTitleCache(directory: dir)
        let a = UUID(), b = UUID()
        let first = SearchItem(id: "file:\(a.uuidString):Annual Plan.pdf", title: "Annual Plan.pdf",
                               detail: "Reports", url: nil, source: .files, icon: "doc")
        let second = SearchItem(id: "file:\(b.uuidString):Secret.txt", title: "Secret.txt",
                                detail: "Notes", url: nil, source: .files, icon: "doc")
        let other = SearchItem(id: "mail:private", title: "Sensitive", detail: "Inbox",
                               url: nil, source: .mail, icon: "envelope")
        var withMail = first
        withMail.mailMessageURL = URL(string: "https://example.org/private")
        try await cache.replace(with: [withMail, first, first, second, other], revision: 1)
        let cold = await FolderTitleCache(directory: dir).load(grants: [a])
        XCTAssertEqual(cold, [first])
        XCTAssertEqual(SearchIndex(items: cold).search("ap").first, first)
        let bytes = try Data(contentsOf: dir.appendingPathComponent("folder-titles-v1.json"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Sensitive"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private"))
        try await cache.replace(with: [], revision: 3)
        try await cache.replace(with: [first], revision: 2)
        let afterRemoval = await cache.load(grants: [a, b])
        XCTAssertTrue(afterRemoval.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }
}
