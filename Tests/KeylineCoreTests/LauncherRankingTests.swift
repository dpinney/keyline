import Foundation
import XCTest
@testable import KeylineCore

final class LauncherRankingTests: XCTestCase {
    private func row(_ id: String, _ title: String, _ source: SearchSource = .drive) -> SearchItem {
        SearchItem(id: id, title: title, detail: "", url: nil, source: source, icon: "doc")
    }

    func testMergingPreparedSourcesMatchesFreshIndexAndPreservesFirstCopy() {
        let drive = [row("a", "Zulu"), row("b", "Shared"), row("c", "Alpha")]
        let files = [row("b", "Conflicting title", .calendar), row("d", "Álpha", .calendar), row("e", "Moon", .calendar)]
        let local = [row("a", "Another conflict"), row("f", "Next", .mail), row("f", "Duplicate")]
        let prepared = [SearchIndex(items: drive), SearchIndex(items: []), SearchIndex(items: files)]
        let merged = SearchIndex(items: local, reusing: prepared)
        let fresh = SearchIndex(items: drive + files + local)
        XCTAssertEqual(merged.count, 6)
        for key in ["", "alpha", "shared", "zx", "a", "moon", "next", "conflict"] {
            XCTAssertEqual(merged.search(key), fresh.search(key), key)
            XCTAssertEqual(merged.search(key, source: .calendar), fresh.search(key, source: .calendar), key)
        }
        XCTAssertEqual(SearchIndex(items: [], reusing: [merged]).search(""), fresh.search(""))
    }

    func testUnevenIndexesRespectSourcePriorityIndependentOfMergeOrder() {
        let batches = [1_100, 4, 90, 32, 0, 5, 600, 22].enumerated().map { source, count in
            (0..<count).map { n in
                row(n < 12 ? "shared:\(n)" : "unique:\(source):\(n)",
                    n < 12 ? "Source \(source) Report \(n)" : "Plan \(n % 11).pdf",
                    source.isMultiple(of: 2) ? .calendar : .drive)
            }
        }
        let reusable = batches.dropLast().map { SearchIndex(items: $0) }
        let merged = SearchIndex(items: batches.last!, reusing: reusable)
        let fresh = SearchIndex(items: batches.flatMap { $0 })
        XCTAssertEqual(merged.item(withID: "shared:1")?.title, "Source 0 Report 1")
        XCTAssertEqual(merged.count, fresh.count)
        for query in ["", "pr", "source", "sr", "plan 3", "p", "p1", "pdf", "report"] {
            XCTAssertEqual(merged.search(query), fresh.search(query), query)
            XCTAssertEqual(merged.search(query, limit: merged.count), fresh.search(query, limit: fresh.count), query)
        }
    }

    func testShortcutsMatchUnboundedRankingWithRenamesAndLateArrivals() {
        let reports = (0..<700).map { row("report-\($0)", "Monthly Report March \($0)") }
        let renamed = row("favorite", "Quarterly totals")
        let scoped = row("drive", "Vacation budget")
        let indexed = row("calendar:added", "MR", .calendar)
        let body = row("mail:late", "Electricity", .mail)
        let index = SearchIndex(items: [renamed, scoped], reusing: [SearchIndex(items: reports)])
        var usage = SearchUsage()
        usage.recordOpen(renamed, query: "mr")
        usage.setPreferred(scoped, for: "mr", source: .drive)
        usage.recordOpen(reports[670], query: "march")
        for query in ["m", "mr", "M R", "m2", "mz", "rr", "march", "ec"] {
            let sources: [SearchSource?] = [nil, .drive, .calendar, .mail]
            for source in sources {
                let expected = index.search(query, usage: usage, source: source, limit: 2_000, fullText: true,
                                            contentMatches: [body], indexedTitleMatches: [indexed, indexed])
                let bounded = index.search(query, usage: usage, source: source, limit: 32, fullText: true,
                                           contentMatches: [body], indexedTitleMatches: [indexed, indexed])
                XCTAssertEqual(bounded, Array(expected.prefix(32)), query)
            }
        }
        XCTAssertEqual(index.search("mr", usage: usage, limit: 1), [renamed])
        XCTAssertEqual(index.search("mr", usage: usage, source: .drive, limit: 1), [scoped])
        XCTAssertEqual(index.search("mr", indexedTitleMatches: [indexed]).first, indexed)
        XCTAssertEqual(index.search("mr", usage: usage, limit: 2), [renamed, reports[670]])
    }

    func testRenameKeepsCachedProviderHitsOutsideTheTitleFilters() {
        let old = row("drive:1", "Juniper + Ledger")
        let renamed = row(old.id, "Juniper + Ledger Final")
        let online = row("drive:2", "Minutes")
        let body = row("fastmail:3", "Receipt", .mail)
        let extras = (0..<600).map { row("drive:other:\($0)", "Schedule \($0)") }
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: extras + [old, online, body])

        for query in ["juniper", "+"] {
            XCTAssertEqual(ranking.search(query, fullText: true), [old])
            let live = ranking.search(query, fullText: true, contentMatches: [body],
                                      indexedTitleMatches: [renamed, online, online])
            XCTAssertEqual(live, [renamed, online, body])
            XCTAssertEqual(ranking.search(query, fullText: true), [old])
        }
    }

    func testLateTitlesKeepTheMovedSelectionInsideTheResultLimit() throws {
        let budget = row("drive:budget", "Microgrid Deployment Budget")
        let roadmap = row("drive:roadmap", "Microgrid Deployment Roadmap")
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [budget, roadmap])
        let selected = try XCTUnwrap(ranking.search("microgrid").dropFirst().first)
        XCTAssertEqual(selected, roadmap)

        let late = (0..<31).map { row("calendar:\($0)", "Microgrid.txt", .calendar) }
        let normal = ranking.search("microgrid", indexedTitleMatches: late)
        XCTAssertEqual(normal.count, 32)
        XCTAssertFalse(normal.contains(selected))
        let moved = ranking.search("microgrid", indexedTitleMatches: late, retaining: selected.id)
        XCTAssertEqual(moved, Array(normal.dropLast()) + [selected])
        XCTAssertEqual(ranking.search("microgrid", indexedTitleMatches: late), normal)
        XCTAssertEqual(ranking.search("microgrid"), [budget, roadmap])
    }

    func testRetainedMatchUsesCurrentIndexAndProviderRows() {
        let selected = row("drive:chosen", "Zinc Report")
        let others = (0..<40).map { row("drive:\($0)", "Report \($0)") }
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: others + [selected])
        XCTAssertEqual(ranking.search("report", retaining: selected.id).last, selected)
        ranking.index = SearchIndex(items: others + [row(selected.id, "New plan")])
        XCTAssertEqual(ranking.search("report", retaining: selected.id), ranking.search("report"))
        ranking.index = SearchIndex(items: others)
        XCTAssertEqual(ranking.search("report", retaining: selected.id), ranking.search("report"))

        let external = row("calendar:chosen", "Zinc Report", .calendar)
        let files = [external]
        XCTAssertEqual(ranking.search("report", indexedTitleMatches: files, retaining: external.id).last, external)
        XCTAssertEqual(ranking.search("report", retaining: external.id), ranking.search("report"))
        XCTAssertEqual(ranking.search("report", source: .drive, indexedTitleMatches: files, retaining: external.id),
                       ranking.search("report", source: .drive))
    }

    func testLateMailCopyKeepsTheSelectedProviderAndHandoff() throws {
        let link = try XCTUnwrap(MailMessageLink.url(for: "<report@example.org>"))
        let inbox = SearchItem(id: "mail:inbox", title: "Report", detail: "", url: link, source: .mail, icon: "envelope")
        let sent = SearchItem(id: "fastmail:sent", title: "Re: Report", detail: "",
                              url: URL(string: "https://app.fastmail.com/mail/Inbox/abc"), source: .mail,
                              icon: "envelope", mailMessageURL: link)
        let other = row("mail:other", "Report A", .mail)
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [sent, other])
        let selected = try XCTUnwrap(ranking.search("report").dropFirst().first)
        XCTAssertEqual(selected, sent)
        let late = ranking.search("report", indexedTitleMatches: [inbox], retaining: selected.id)
        XCTAssertEqual(late.uniqueMessages(), [inbox, other])
        let displayed = late.uniqueMessages(retaining: selected.id)
        XCTAssertEqual(displayed.count, 2)
        XCTAssertTrue(displayed.contains(other))
        XCTAssertTrue(displayed.contains(sent))
        XCTAssertEqual([inbox, other].uniqueMessages(retaining: selected.id), [inbox, other])
    }

    func testMoreMailKeepsChosenCopyWhenRecentHeadersRefresh() throws {
        let link = try XCTUnwrap(MailMessageLink.url(for: "<report@example.org>"))
        func copy(_ id: String) -> SearchItem {
            SearchItem(id: "fastmail:account:" + id, title: "Report", detail: "",
                       url: URL(string: "https://app.fastmail.com/mail/show/" + id),
                       source: .mail, icon: "envelope", mailMessageURL: link)
        }
        let first = row("fastmail:account:first", "Report A", .mail)
        let chosen = copy("older"), recent = copy("newer")
        let pages = [first, chosen]
        XCTAssertEqual([recent, first].appendingMessages(pages, retaining: chosen.id), [first, chosen])
        XCTAssertEqual([recent, first].appendingMessages(pages, retaining: nil), [recent, first])
        XCTAssertEqual([chosen, first].appendingMessages(pages, retaining: chosen.id), [chosen, first])
        XCTAssertEqual([recent, first].appendingMessages([first], retaining: chosen.id), [recent, first])
    }

    func testShortKeyFallsBackToFuzzyAndBodyHitsWithoutDuplicateRows() {
        let projects = (0..<600).map { row("project-\($0)", "Project \($0)") }
        let fuzzy = row("fuzzy", "Input Zone")
        let metadata = row("metadata", "Estimate", .calendar)
        let index = SearchIndex(items: projects + [fuzzy])
        XCTAssertEqual(index.search("pz", contentMatches: [metadata]), [fuzzy])
        XCTAssertEqual(index.search("pz", fullText: true, contentMatches: [metadata, fuzzy, metadata]),
                       [fuzzy, metadata])
    }

    func testDuplicateMessagesDoNotHideDistinctResultsBeyondTheCutoff() throws {
        let link = try XCTUnwrap(MailMessageLink.url(for: "<copies@example.org>"))
        let copies = (0..<45).map { index in
            SearchItem(id: "mail:copy:\(index)", title: "Report", detail: "", url: link,
                       source: .mail, icon: "envelope")
        }
        let others = (0..<40).map { row("drive:\($0)", "Report \($0)") }
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: copies + others)
        let selected = copies[39]
        let rows = ranking.search("report", retaining: selected.id) { $0.uniqueMessages(retaining: selected.id) }
        XCTAssertEqual(rows.count, 32)
        XCTAssertEqual(rows.first, selected)
        XCTAssertEqual(rows.filter { $0.source == .drive }.count, 31)

        let last = try XCTUnwrap(others.last)
        let late = ranking.search("report", indexedTitleMatches: copies, retaining: last.id) {
            $0.uniqueMessages(retaining: last.id)
        }
        XCTAssertEqual(late.count, 32)
        XCTAssertEqual(late.last, last)
    }

    func testHiddenProvidersAndDuplicatePagesLeaveRoomForAnotherTitle() throws {
        let unavailable = (0..<16).map { row("fastmail:\($0)", "Plan", .mail) }
        let pages = (0..<20).map { index in
            SearchItem(id: "drive:shared:\(index)", title: "Plan", detail: "",
                       url: URL(string: "https://example.org/plan"), source: .drive, icon: "doc")
        }
        let file = row("drive:plan", "Project Plan")
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: unavailable + pages + [file])
        for text in ["", "plan"] {
            let visible = ranking.search(text) { rows in
                rows.filter { $0.source != .mail }.uniqueWebDestinations()
            }
            XCTAssertEqual(visible, [pages[0], file])
        }
        // A provider becoming available again must not need a rebuilt index.
        XCTAssertTrue(ranking.search("plan").contains(unavailable[0]))
    }

    func testSymbolOnlyQueriesDoNotReturnUnrelatedFavorites() {
        let frequent = row("frequent", "Budget")
        let tagged = row("tagged", "Roadmap #maybee")
        let emoji = row("emoji", "Work 📌")
        let index = SearchIndex(items: [frequent, tagged, emoji])
        var usage = SearchUsage()
        usage.recordOpen(frequent, query: "bud")
        XCTAssertEqual(index.search("   ", usage: usage).first, frequent)
        XCTAssertEqual(index.search("#", usage: usage), [tagged])
        XCTAssertEqual(index.search("📌", usage: usage), [emoji])
        XCTAssertEqual(index.search("!?", usage: usage), [])
    }

    func testGlobalShortcutsStayOutOfUnrelatedSources() {
        let identifiers: [(SearchSource, String)] = [
            (.drive, "drive:a:b"), (.contacts, "contact:person"), (.calendar, "calendar:series"),
            (.reminders, "reminder:server:task"), (.mail, "fastmail:account:message")
        ]
        for (scope, id) in identifiers {
            var usage = SearchUsage()
            usage.setPreferred(row(id, "Quarterly Plan", scope), for: "QP")
            XCTAssertNil(usage.preferredID(for: "qp", source: scope))
            XCTAssertEqual(usage.learnedID(for: "q p", source: scope, fullText: false), id)
            let other: SearchSource = scope == .drive ? .calendar : .drive
            XCTAssertNil(usage.learnedID(for: "qp", source: other, fullText: false))
            usage.forgetPreference(for: "qp", source: other, fullText: false)
            XCTAssertEqual(usage.preferredID(for: "qp"), id)
            usage.forgetPreference(for: "qp", source: scope, fullText: false)
            XCTAssertNil(usage.preferredID(for: "qp"))
        }
    }

    func testForgetRemovesOnlyTheDisplayedPreferenceIncludingFallbacks() {
        var usage = SearchUsage()
        usage.setPreferred(row("drive:global", "One"), for: "qp")
        usage.setPreferred(row("drive:scoped", "Two"), for: "qp", source: .drive)
        usage.setPreferred(row("drive:text", "Three"), for: "qp", source: .drive, fullText: true)
        for target in ["drive:text", "drive:scoped", "drive:global"] {
            XCTAssertEqual(usage.learnedID(for: "qp", source: .drive, fullText: true), target)
            usage.forgetPreference(for: "qp", source: .drive, fullText: true)
        }
        XCTAssertNil(usage.learnedID(for: "qp", source: .drive, fullText: true))
    }

}
