import Foundation
import XCTest
@testable import KeylineCore

final class SpotlightFilenameTests: XCTestCase {
    func testOldContentMatchCannotReappearThroughLearningButExplicitAliasesSurvive() throws {
        let row = SearchItem(id: "spotlight:legacy", title: "Minutes.txt", detail: "",
                             url: URL(fileURLWithPath: "/tmp/Minutes.txt"), source: .files, icon: "doc")
        var usage = SearchUsage()
        usage.recordOpen(row, query: "some body text", fullText: true)
        let restored = try JSONDecoder().decode(SearchUsage.self, from: JSONEncoder().encode(usage))
        XCTAssertNil(restored.learnedID(for: "some body text", source: .files, fullText: true))
        usage.setPreferred(row, for: "minutes alias", fullText: true)
        XCTAssertEqual(usage.learnedID(for: "minutes alias", source: .files, fullText: true), row.id)
        usage.recordOpen(row, query: "min")
        XCTAssertEqual(usage.learnedID(for: "min", source: .files, fullText: true), row.id)
        usage.recordOpen(row, query: "minut", fullText: true)
        XCTAssertEqual(usage.learnedID(for: "minut", source: .files, fullText: true), row.id)
    }

    func testMatchesTheFilenameOnlyEvenIfTheFolderOrDocumentContainsTheQuery() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("Budget 2026")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let note = root.appendingPathComponent("Minutes.txt")
        try Data("Budget 2026".utf8).write(to: note)
        let query = SpotlightFilenameQuery(["budget", "2026"])
        XCTAssertFalse(query.matches(note))
        XCTAssertFalse(query.matches(root.appendingPathComponent("Budget notes.txt")))
        XCTAssertTrue(query.matches(root.appendingPathComponent("2026 BUDGET.txt")))
        XCTAssertTrue(query.matches(root))
        XCTAssertFalse(query.matches(try XCTUnwrap(URL(string: "https://example.org/budget2026"))))
    }

    func testFilenameInitialsAreAnchoredAndSymbolsStayLiteral() {
        func matches(_ query: String, _ title: String) -> Bool {
            SpotlightFilenameQuery([query]).matches(URL(fileURLWithPath: "/tmp/" + title))
        }
        for title in ["Monthly Report.pdf", "Monthly-Report", "Mónthly_Réport"] {
            XCTAssertTrue(matches("mr", title))
        }
        XCTAssertFalse(matches("mr", "Mirror.jpg"))
        XCTAssertTrue(matches("résumé", "Resume 2026.pages"))
        XCTAssertTrue(matches("#budget", "Notes #budget.txt"))
        XCTAssertFalse(matches("#budget", "Budget.txt"))
        XCTAssertFalse(matches("a*b", "aXb.txt"))
        XCTAssertTrue(matches("a*b", "a*b.txt"))
        XCTAssertTrue(matches(".pdf", "Invoice.PDF"))
        XCTAssertFalse(matches("", "Anything"))
    }
}

#if os(macOS)
final class SpotlightQueryTests: XCTestCase {
    func testScopeDefaultsToRealHomeAndPersistsChoice() throws {
        let suite = "Keyline-Scope-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SpotlightScope(defaults: defaults), .home)
        defaults.set("unknown", forKey: SpotlightScope.preferenceKey)
        XCTAssertEqual(SpotlightScope(defaults: defaults), .home)
        for scope in SpotlightScope.allCases {
            defaults.set(scope.rawValue, forKey: SpotlightScope.preferenceKey)
            XCTAssertEqual(SpotlightScope(defaults: defaults), scope)
        }
        let home = try XCTUnwrap(SpotlightScope.home.searchScopes as? [URL])
        XCTAssertEqual(home, [FolderCatalog.accountHome])
        XCTAssertFalse(home[0].path.contains("/Library/Containers/"))
        XCTAssertEqual(SpotlightScope.computer.searchScopes as? [String], [NSMetadataQueryLocalComputerScope])
        XCTAssertNil(SpotlightScope.off.searchScopes)
    }

    func testHomeBoundaryAllowsCloudStorageButRejectsSiblingAccounts() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let disk = URL(fileURLWithPath: "/", isDirectory: true)
        let sync = home.appendingPathComponent("Library/CloudStorage/GoogleDrive-test/My Drive/Plan.gdoc")
        let sibling = URL(fileURLWithPath: "/Users/example-old/Documents/Plan.gdoc")
        for grant in [disk, home, home.appendingPathComponent("Documents")] {
            XCTAssertTrue(SpotlightScope.home.overlaps(grant, home: home))
            XCTAssertFalse(SpotlightScope.off.overlaps(grant, home: home))
        }
        XCTAssertTrue(SpotlightScope.home.includes(sync, home: home))
        XCTAssertFalse(SpotlightScope.home.includes(disk, home: home))
        XCTAssertFalse(SpotlightScope.home.includes(sibling, home: home))
        XCTAssertFalse(SpotlightScope.home.overlaps(sibling, home: home))
        XCTAssertFalse(SpotlightScope.home.includes(home.appendingPathComponent("../other/Plan.gdoc"), home: home))
        XCTAssertTrue(SpotlightScope.computer.includes(sibling, home: home))
        XCTAssertFalse(SpotlightScope.off.includes(sync, home: home))
    }

    @MainActor
    func testDisabledAndComputerSearch() async throws {
        let search = SpotlightFileSearch()
        let off = try await search.search(String(repeating: "x", count: 1025), scope: .off)
        XCTAssertTrue(off.items.isEmpty)
        XCTAssertFalse(off.partial)
        let computer = try await search.search("Keyline", scope: .computer)
        XCTAssertLessThanOrEqual(computer.items.count, 160)
    }

    @MainActor
    func testSingleTermsNeverUseSingletonGroups() async {
        for term in ["x", "report", "#maybee", "O'Brien", "100%", "a*b", "a?b", "a\\b", "\""] {
            let title = SpotlightFileSearch.filenamePredicate([term])
            XCTAssertFalse(title is NSCompoundPredicate)
            let document = [NSMetadataItemFSNameKey: "My \(term).pdf", "kMDItemTextContent": "unrelated"]
            XCTAssertTrue(title.evaluate(with: document), term)
            XCTAssertFalse(title.evaluate(with: [NSMetadataItemFSNameKey: "note.pdf", "kMDItemTextContent": "word \(term) here"]), term)
        }
        for term in ["a*b", "a?b"] {
            let title = SpotlightFileSearch.filenamePredicate([term])
            XCTAssertFalse(title.evaluate(with: [NSMetadataItemFSNameKey: "axb.pdf"]))
        }
        let initials = SpotlightFileSearch.filenamePredicate(["mr"]) as? NSCompoundPredicate
        XCTAssertEqual(initials?.compoundPredicateType, .or)
        XCTAssertEqual(initials?.subpredicates.count, 4)
        XCTAssertTrue(initials?.subpredicates.allSatisfy { !($0 is NSCompoundPredicate) } == true)
        let title = SpotlightFileSearch.filenamePredicate(["annual", "report"])
        XCTAssertTrue(title.evaluate(with: [NSMetadataItemFSNameKey: "Report for annual meeting"]))
        XCTAssertFalse(title.evaluate(with: [NSMetadataItemFSNameKey: "Quarterly report", "kMDItemTextContent": "annual"]))
    }

    // NSMetadataQuery validates predicates differently from evaluate(with:).
    // Run the actual engine even on CI hosts with no indexed user documents.
    @MainActor
    func testLiveSpotlightQueries() async throws {
        let search = SpotlightFileSearch()
        for query in ["x", "mr", "Keyline probe", "#maybee", "O'Brien", "a*b?", "annual report"] {
            let result = try await search.search(query)
            let filename = SpotlightFilenameQuery(query.split(separator: " ").map(String.init))
            XCTAssertLessThanOrEqual(result.items.count, 160)
            XCTAssertTrue(result.items.allSatisfy { item in
                item.url.map { SpotlightScope.home.includes($0) && filename.matches($0) && item.title == $0.lastPathComponent } == true
            })
            XCTAssertEqual(Set(result.items.map(\.id)).count, result.items.count)
            XCTAssertTrue(result.items.allSatisfy { $0.source == .files && $0.url?.isFileURL == true })
        }
    }

    @MainActor
    func testRapidReplacementAndInputLimits() async throws {
        let search = SpotlightFileSearch()
        for text in ["k", "ke", "key", "keyl", "keyline"] {
            let old = Task { try await search.search(text) }
            await Task.yield()
            old.cancel()
            do { _ = try await old.value } catch is CancellationError {}
        }
        _ = try await search.search("fresh")
        let blank = try await search.search(" \n\t ")
        XCTAssertTrue(blank.items.isEmpty)
        XCTAssertFalse(blank.partial)
        for input in [String(repeating: "x ", count: 25), String(repeating: "é", count: 513)] {
            do {
                _ = try await search.search(input)
                XCTFail("Oversized query was accepted")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("too long"))
            }
        }
    }
}
#endif
