#if os(macOS)
import Foundation
import XCTest
@testable import KeylineCore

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
        let off = try await search.search(String(repeating: "x", count: 1025), fullText: true, scope: .off)
        XCTAssertTrue(off.items.isEmpty)
        XCTAssertFalse(off.partial)
        let computer = try await search.search("Keyline", fullText: false, scope: .computer)
        XCTAssertLessThanOrEqual(computer.items.count, 160)
    }

    @MainActor
    func testSingleTermsNeverUseSingletonGroups() async {
        for term in ["x", "report", "#maybee", "O'Brien", "100%", "a*b", "a?b", "a\\b", "\""] {
            let title = SpotlightFileSearch.filenamePredicate([term])
            let content = SpotlightFileSearch.contentPredicate([term])
            XCTAssertFalse(title is NSCompoundPredicate)
            XCTAssertFalse(content is NSCompoundPredicate)
            let document = [NSMetadataItemFSNameKey: "My \(term).pdf", "kMDItemTextContent": "unrelated"]
            XCTAssertTrue(title.evaluate(with: document), term)
            XCTAssertFalse(content.evaluate(with: document), term)
            XCTAssertTrue(content.evaluate(with: ["kMDItemTextContent": "word \(term) here"]), term)
        }
        for term in ["a*b", "a?b"] {
            let title = SpotlightFileSearch.filenamePredicate([term])
            XCTAssertFalse(title.evaluate(with: [NSMetadataItemFSNameKey: "axb.pdf"]))
        }
        let initials = SpotlightFileSearch.filenamePredicate(["mr"]) as? NSCompoundPredicate
        XCTAssertEqual(initials?.compoundPredicateType, .or)
        XCTAssertEqual(initials?.subpredicates.count, 4)
        XCTAssertTrue(initials?.subpredicates.allSatisfy { !($0 is NSCompoundPredicate) } == true)
        let content = SpotlightFileSearch.contentPredicate(["annual", "report"])
        XCTAssertTrue(content.evaluate(with: ["kMDItemTextContent": "Report for annual meeting"]))
        XCTAssertFalse(content.evaluate(with: ["kMDItemTextContent": "Quarterly report"]))
    }

    // NSMetadataQuery validates predicates differently from evaluate(with:).
    // Run the actual engine even on CI hosts with no indexed user documents.
    @MainActor
    func testLiveSpotlightQueries() async throws {
        let search = SpotlightFileSearch()
        for (query, fullText) in [("x", false), ("mr", false), ("Keyline probe", false),
                                  ("#maybee", true), ("O'Brien", false), ("a*b?", true),
                                  ("annual report", true)] {
            let result = try await search.search(query, fullText: fullText)
            XCTAssertLessThanOrEqual(result.items.count, 160)
            XCTAssertTrue(result.items.allSatisfy { item in
                item.url.map { SpotlightScope.home.includes($0) } == true
            })
            XCTAssertEqual(Set(result.items.map(\.id)).count, result.items.count)
            XCTAssertTrue(result.items.allSatisfy { $0.source == .files && $0.url?.isFileURL == true })
        }
    }

    @MainActor
    func testRapidReplacementAndInputLimits() async throws {
        let search = SpotlightFileSearch()
        for text in ["k", "ke", "key", "keyl", "keyline"] {
            let old = Task { try await search.search(text, fullText: true) }
            await Task.yield()
            old.cancel()
            do { _ = try await old.value } catch is CancellationError {}
        }
        _ = try await search.search("fresh", fullText: false)
        let blank = try await search.search(" \n\t ", fullText: true)
        XCTAssertTrue(blank.items.isEmpty)
        XCTAssertFalse(blank.partial)
        for input in [String(repeating: "x ", count: 25), String(repeating: "é", count: 513)] {
            do {
                _ = try await search.search(input, fullText: true)
                XCTFail("Oversized query was accepted")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("too long"))
            }
        }
    }
}
#endif
