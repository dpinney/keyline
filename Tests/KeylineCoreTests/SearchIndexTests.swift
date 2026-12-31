import Foundation
import XCTest
@testable import KeylineCore

final class SearchIndexTests: XCTestCase {
    private func item(_ title: String, id: String? = nil, source: SearchSource = .drive) -> SearchItem {
        SearchItem(id: id ?? title, title: title, detail: "Body contains microgrid", url: nil, source: source, icon: "doc")
    }

    func testRepeatedFastmailSubjectKeepsNewestFirstOfflineAndWithLiveResults() {
        let newest = item("Budget", id: "fastmail:test:y", source: .mail)
        let recent = item("Budget", id: "fastmail:test:z", source: .mail)
        let older = item("Budget", id: "fastmail:test:a", source: .mail)
        let cached = SearchIndex(items: [recent, older])
        XCTAssertEqual(cached.search("Budget", source: .mail), [recent, older])
        let live = [newest, recent, older]
        XCTAssertEqual(cached.search("Budget", source: .mail, indexedTitleMatches: live), live)
        var usage = SearchUsage()
        usage.setPreferred(older, for: "Budget", source: .mail)
        XCTAssertEqual(cached.search("Budget", usage: usage, source: .mail, indexedTitleMatches: live),
                       [older, newest, recent])
    }

    func testLiteralTitleBreaksNormalizedTiesIncludingLiveArchiveSubjects() {
        let other = item("Re: Cedar!", id: "a", source: .mail)
        let exact = item("Re: Cedar", id: "z", source: .mail)
        let index = SearchIndex(items: [other, exact])
        XCTAssertEqual(index.search("  Re: Cedar ", source: .mail), [exact, other])
        XCTAssertEqual(index.search("Re: Cedar!", source: .mail), [other, exact])
        let cached = SearchIndex(items: [other])
        XCTAssertEqual(cached.search("Re: Cedar", source: .mail, indexedTitleMatches: [exact]), [exact, other])
    }

    func testInitialsCamelCaseDiacriticsAndFuzzyMatch() {
        let report = item("Café 2026 Research Notes")
        let script = item("runAllTests.py")
        let unrelated = item("Annual Review")
        let index = SearchIndex(items: [unrelated, script, report])

        XCTAssertEqual(index.search("cafe 2026 re").first, report)
        XCTAssertEqual(index.search("crn").first, report)
        XCTAssertEqual(index.search("rat").first, script)
        XCTAssertEqual(index.search("annl rev").first, unrelated)
        XCTAssertTrue(index.search("microgrid").isEmpty)
    }

    func testInitialsSurviveLargeSourceMergesAndMatchAnUnboundedScan() {
        let person = item("  Éva–Björk   Chen  ", source: .contacts)
        let report = item("energyBudgetChanges.pdf", source: .drive)
        let symbols = item(" ✨ — ", source: .calendar)
        let provider = SearchIndex(items: [person, report, symbols])
        let other = (0..<600).map { item("Electric Bike Catalog \($0)") }
        let merged = SearchIndex(items: other, reusing: [provider])
        for query in ["é", "b", "eb", "ebc", "ebcp", "bj ch", "✨"] {
            let all = merged.search(query, limit: merged.count)
            XCTAssertEqual(merged.search(query, limit: 5), Array(all.prefix(5)), query)
        }
        XCTAssertEqual(merged.search("ebc", limit: 1), [person])
        XCTAssertEqual(merged.search("ebcp", limit: 1), [report])
        XCTAssertEqual(provider.search("✨"), [symbols])
    }

    func testOneLetterRanksMatchFullScanWithScopesAndLearnedChoices() {
        let exact = item("P")
        let file = item("P.pdf", source: .drive)
        let starred = item("Field Plan")
        let preferred = item("Unrelated", source: .calendar)
        var rows = [exact, file, starred, preferred]
        for i in 0..<900 {
            let title = i.isMultiple(of: 2) ? "Plan \(i).pdf" : "Résumé photo \(i)"
            rows.append(item(title, source: i.isMultiple(of: 3) ? .calendar : .drive))
        }
        let index = SearchIndex(items: rows)
        var usage = SearchUsage()
        usage.setFavorite(true, for: starred)
        usage.recordOpen(rows[899], query: "ph")
        usage.setPreferred(preferred, for: "p", source: .calendar)
        for scope in [nil, .drive, .calendar] as [SearchSource?] {
            for query in ["p", "P", "é", "r", "1", "7", "m"] {
                let all = index.search(query, usage: usage, source: scope, limit: rows.count)
                for limit in [1, 7, 32] {
                    XCTAssertEqual(index.search(query, usage: usage, source: scope, limit: limit),
                                   Array(all.prefix(limit)), query)
                }
            }
        }
        XCTAssertEqual(index.search("P", usage: usage, limit: 3), [exact, file, starred])
        XCTAssertEqual(index.search("p", usage: usage, source: .calendar, limit: 1), [preferred])
    }

    func testLiteralFilterPreservesUnicodeAndExternalMatches() {
        let items = [item("A+B"), item("Résumé [+]"), item("Cost\u{037e} Plan"),
                     item("Log; note"), item("📄 🚀"), item("Ordinary")]
        let index = SearchIndex(items: items)
        for query in ["+", "[+]", "[", ";", "\u{037e}", "🚀", "📄", "?"] {
            XCTAssertEqual(Set(index.search(query)), Set(items.filter { $0.title.contains(query) }), query)
        }
        let body = items.last!
        XCTAssertEqual(index.search("#", fullText: true, contentMatches: [body]), [body])
    }

    func testLiteralFilterAcrossScriptsAndComposedSymbolsMatchesStringSearch() {
        let names = ["Réunion", "東京", "Связь", "مسودة", "📚 Reading", "🍎 Apple",
                     "Tasks ☑️", "Draft — notes", "Draft ≠ final", "Notes =\u{0338} final",
                     "Team 👩🏽‍💻", "Cost\u{037e} plan", "What?", "What_", "What/"]
        let rows = (0..<720).map { item("\(names[$0 % names.count]) \($0).pdf") }
        let index = SearchIndex(items: rows)
        for query in ["📚", "🍎", "☑️", "—", "≠", "=\u{0338}", "👩🏽‍💻", ";", "\u{037e}", "?", "_", "/", "🔍"] {
            let expected = rows.filter { $0.title.contains(query) }
            let all = index.search(query, limit: rows.count)
            XCTAssertEqual(Set(all.map(\.id)), Set(expected.map(\.id)), query)
            XCTAssertEqual(index.search(query), Array(all.prefix(32)), query)
        }
    }

    func testFileNameWithoutExtensionBeatsPopularPrefixesButRespectsExplicitLearning() {
        let file = item("Café Plan.PDF", source: .drive)
        let drive = item("CafePlan.docx")
        let favorite = item("Cafe Plan revisions", source: .calendar)
        let exact = item("Cafe Plan", source: .calendar)
        let rows = [favorite, file, drive, exact]
        let index = SearchIndex(items: rows)
        var usage = SearchUsage()
        usage.setFavorite(true, for: favorite)
        for _ in 0..<4 { usage.recordOpen(favorite, query: "revisions") }
        XCTAssertEqual(index.search("cafe plan", usage: usage), [exact, drive, file, favorite])
        XCTAssertEqual(index.search("cafe plan", usage: usage, source: .drive), [drive, file])
        XCTAssertEqual(index.search("CafePlan.pdf", usage: usage).first, file)
        usage.setPreferred(favorite, for: "cafe plan")
        XCTAssertEqual(index.search("cafe plan", usage: usage).first, favorite)
    }

    func testNumericSuffixesFoldersAndNonFilesStayOrdinaryPrefixes() {
        let popular = item("Demo Notes")
        let folder = SearchItem(id: "folder", title: "Demo.dir", detail: "", url: nil, source: .drive, icon: "folder")
        let ordinary = [item("Demo.2026"), item("Demo.pdf", source: .mail), folder, item("Demo.longextension")]
        let song = item("Demo.mp3", source: .drive)
        var usage = SearchUsage()
        usage.setFavorite(true, for: popular)
        let index = SearchIndex(items: ordinary + [popular, song])
        XCTAssertEqual(Array(index.search("demo", usage: usage).prefix(2)), [song, popular])
        XCTAssertEqual(index.search("Demo.2026", usage: usage).first?.title, "Demo.2026")
        XCTAssertEqual(index.search("Demo", usage: usage, indexedTitleMatches: [item("Demo.txt")])[1].title, "Demo.txt")
    }

    func testUsageRanksMatchingItemsAndBlankQuery() {
        let first = item("Kodiak Analysis")
        let second = item("Kodiak Model")
        let unrelated = item("Budget")
        let index = SearchIndex(items: [second, first, unrelated])
        var usage = SearchUsage()
        usage.recordOpen(second, query: "km")
        usage.recordOpen(unrelated, query: "budget")
        usage.recordOpen(unrelated, query: "budget")

        XCTAssertEqual(index.search("kodiak", usage: usage), [second, first])
        XCTAssertEqual(index.search("", usage: usage).first, unrelated)
        XCTAssertEqual(index.search("kodiak analysis", usage: usage).first, first)
    }

    func testFirstOpenStaysStableAfterRenameAndASecondaryOpen() throws {
        let first = item("Draft Plan", id: "drive:stable-id")
        let second = item("Deployment Plan", id: "drive:other")
        var usage = SearchUsage()
        usage.recordOpen(first, query: "dp")
        usage.recordOpen(second, query: "dp")
        usage.recordOpen(second, query: "dp")

        let renamed = item("Final Proposal", id: first.id)
        let saved = try JSONEncoder().encode(usage)
        usage = try JSONDecoder().decode(SearchUsage.self, from: saved)
        let index = SearchIndex(items: [renamed, second])

        XCTAssertEqual(index.search("DP", usage: usage).first, renamed)
        XCTAssertEqual(SearchIndex(items: [second]).search("dp", usage: usage).first, second)
        usage.setPreferred(second, for: "dp")
        XCTAssertEqual(index.search("dp", usage: usage).first, second)
        XCTAssertEqual(usage.openCount(for: second), 2)
    }

    func testSourceScopedPreferenceAndStableTies() {
        let first = item("Draft Plan", id: "one")
        let second = item("Draft Plan", id: "two")
        let calendar = item("Draft Plan", id: "event", source: .calendar)
        let index = SearchIndex(items: [second, first, calendar, second])
        var usage = SearchUsage()
        usage.recordOpen(first, query: "dp")
        usage.recordOpen(first, query: "dp")
        usage.setPreferred(second, for: "dp", source: .drive)

        XCTAssertEqual(index.count, 3)
        XCTAssertEqual(index.search("dp", source: .drive, limit: 1), [first])
        XCTAssertEqual(index.search("dp", usage: usage, source: .drive), [second, first])
        XCTAssertEqual(index.search("dp", usage: usage, source: .calendar), [calendar])
        XCTAssertEqual(index.search("dp", usage: usage).first, first)
    }

    func testSearchesOptInFieldsWithoutDisplacingTitleMatches() {
        let contact = SearchItem(id: "jane", title: "Jane Example", detail: "Electric Co-op",
                                 url: nil, source: .contacts, icon: "person.crop.circle",
                                 keywords: ["Electric Co-op", "jane@example.com", "+1 (617) 555-1212"])
        let reminder = SearchItem(id: "follow-up", title: "Call Dan", detail: "Work",
                                  url: nil, source: .reminders, icon: "checklist", keywords: ["Work"])
        let file = item("Electric Co-op", id: "document")
        let index = SearchIndex(items: [file, contact, reminder])

        XCTAssertEqual(index.search("example.com", source: .contacts), [])
        XCTAssertEqual(index.search("work", source: .reminders), [])
        XCTAssertEqual(index.search("electriccoop"), [file])
        XCTAssertEqual(index.search("example.com", source: .contacts, fullText: true), [contact])
        XCTAssertEqual(index.search("(617) 555", source: .contacts, fullText: true), [contact])
        XCTAssertEqual(index.search("work", source: .reminders, fullText: true), [reminder])
        XCTAssertEqual(index.search("electriccoop", fullText: true), [file, contact])
        XCTAssertEqual(index.search("work", source: .contacts, fullText: true), [])
    }

    func testFullTextMergesBodyMatchesAndPreservesTitleRankingAndScope() {
        let titleMatch = item("Microgrid", id: "title")
        let indexed = item("Annual Report", id: "indexed")
        let additional = item("Design Proposal", id: "additional")
        let outOfScope = item("Invoice", id: "mail:archived", source: .mail)
        let index = SearchIndex(items: [indexed, titleMatch])
        let contentMatches = [additional, indexed, additional, outOfScope]

        XCTAssertEqual(index.search("microgrid", contentMatches: contentMatches), [titleMatch])
        XCTAssertEqual(index.search("microgrid", source: .drive, fullText: true, contentMatches: contentMatches),
                       [titleMatch, indexed, additional])
        XCTAssertEqual(index.search("microgrid", source: .mail, fullText: true, contentMatches: contentMatches),
                       [outOfScope])
        XCTAssertTrue(index.search("microgrid", fullText: true, contentMatches: contentMatches)
            .contains(additional))
        XCTAssertEqual(index.search("", fullText: true, contentMatches: contentMatches), [indexed, titleMatch])
    }

    func testFullTextLearningIsSeparateAndRemainsOnDevice() throws {
        let titleMatch = item("Draft Plan", id: "drive:plan")
        let contentMatch = item("Annual Report", id: "drive:report")
        let index = SearchIndex(items: [titleMatch])
        var usage = SearchUsage()
        usage.recordOpen(titleMatch, query: "dp")
        usage.recordOpen(contentMatch, query: "dp", fullText: true)
        XCTAssertEqual(usage.preferredID(for: "dp", fullText: true), titleMatch.id)

        usage.setPreferred(contentMatch, for: "dp", fullText: true)
        usage.recordOpen(contentMatch, query: "inverter controls", fullText: true)
        let saved = try JSONEncoder().encode(usage)
        usage = try JSONDecoder().decode(SearchUsage.self, from: saved)
        XCTAssertEqual(index.search("dp", usage: usage, fullText: true, contentMatches: [contentMatch]).first,
                       contentMatch)
        XCTAssertEqual(index.search("dp", usage: usage).first, titleMatch)
        XCTAssertTrue(index.search("inverter controls", usage: usage, contentMatches: [contentMatch]).isEmpty)
    }

    func testLargeFolderFilterOrdersAllMatchesLikeTheBoundedSearch() {
        let files = (0..<200).map { item("Project \($0)", source: .drive) }
        let index = SearchIndex(items: files)
        var usage = SearchUsage()
        usage.setPreferred(files[173], for: "proj")
        let wholeFolder = index.search("proj", usage: usage, limit: index.count)

        XCTAssertEqual(wholeFolder.count, files.count)
        XCTAssertEqual(wholeFolder.first, files[173])
        XCTAssertEqual(Array(wholeFolder.prefix(32)), index.search("proj", usage: usage))
    }

}
