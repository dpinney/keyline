import Foundation
import XCTest
@testable import KeylineCore

final class LauncherSpeedTests: XCTestCase {
    private func row(_ id: String, _ title: String, _ source: SearchSource = .drive,
                     keywords: [String]? = nil) -> SearchItem {
        SearchItem(id: id, title: title, detail: "", url: nil, source: source, icon: "doc", keywords: keywords)
    }

    func testFastRankingMatchesExhaustiveOrder() {
        let names = ["Annual Report", "A Research File", "A R", "Alpha Atlas",
                     "Project Schedule", "M Report", "Monthly Report", "Study Results",
                     "My Report Backup", "MicroGridNotes", "Café Étude", "東京 電力",
                     "FY2026 Q1", "📌", "REopt Plan", "1 Test", "99 Bottles", "A-R-B-C"]
        var rows = (0..<1_100).map { n in
            row("drive:\(n)", "\(names[n % names.count]) \(n).pdf", n.isMultiple(of: 5) ? .files : .drive)
        }
        let renamed = row("drive:saved", "Totally renamed")
        rows.append(renamed)
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: rows)
        for n in stride(from: 0, to: rows.count, by: 37) {
            ranking.usage.recordOpen(rows[n], query: "unique\(n)")
        }
        ranking.usage.setPreferred(renamed, for: "mr")
        ranking.usage.setPreferred(rows[87], for: "mr", source: .drive)
        for query in ["", "a", "a r", "ar", "ann", "ann rep", "ann r 1", "arbc", "aa", "mr", "m r", "1t",
                      "ms", "ps", "mrp", "99", "fy2", "mg", "é", "cafe", "東電", "📌", "rp", "zz", "p", "pr"] {
            for source in [nil, SearchSource.drive, .files] {
                // A full folder-sized request skips both prefix buckets and the top-K shortcut.
                let all = ranking.index.search(query, usage: ranking.usage, source: source, limit: 2_000)
                XCTAssertEqual(ranking.search(query, source: source), Array(all.prefix(32)), query)
            }
        }
    }

    func testLateMatchesCanPromotePreviouslyExcludedRowsWithoutChangingTies() {
        let rows = (0..<760).map { n in
            row("drive:\(n)", "Record \(n)", .drive, keywords: n.isMultiple(of: 2) ? ["quartz"] : nil)
        }
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: rows)
        let remote = row("drive:remote", "Remote")
        let extra = row("spotlight:new", "Quartz.pdf", .files)
        let body = [rows[741], remote, rows[740], remote]
        let titles = [rows[739], rows[740], extra, rows[739]]
        ranking.usage.setPreferred(remote, for: "opaque", fullText: true)
        for query in ["quartz", "record", "opaque", "q", "📌"] {
            for source in [nil, SearchSource.drive, .files] {
                for text in [false, true] {
                    let initial = ranking.search(query, source: source, fullText: text)
                    for (contents, indexed) in [(body, [SearchItem]()), ([SearchItem](), titles), (body, titles)] {
                        let exhaustive = ranking.index.search(query, usage: ranking.usage, source: source,
                            limit: 2_000, fullText: text, contentMatches: contents, indexedTitleMatches: indexed)
                        let merged = ranking.search(query, source: source, fullText: text,
                            contentMatches: contents, indexedTitleMatches: indexed)
                        XCTAssertEqual(merged, Array(exhaustive.prefix(32)), query)
                        XCTAssertEqual(Set(merged.map(\.id)).count, merged.count)
                    }
                    XCTAssertEqual(ranking.search(query, source: source, fullText: text), initial)
                }
            }
        }
    }

    func testRepeatedQueriesRespectLearningRevocationAndIndexReplacement() {
        let first = row("drive:one", "Design Plan")
        let second = row("drive:two", "Draft Plan")
        let third = row("drive:three", "Dispatch Plan")
        let renamed = row(second.id, "Other")
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [first, second])
        XCTAssertEqual(ranking.search("dp").first, first)
        ranking.usage.recordOpen(second, query: "unused")
        XCTAssertEqual(ranking.search("dp").first, second)
        ranking.usage.setPreferred(first, for: "dp")
        XCTAssertEqual(ranking.search("dp").first, first)
        ranking.usage.forgetPreference(for: "dp", source: nil, fullText: false)
        XCTAssertEqual(ranking.search("dp").first, second)
        ranking.index = SearchIndex(items: [third, renamed])
        XCTAssertEqual(ranking.search("dp"), [third])
        XCTAssertEqual(ranking.search("other"), [renamed])
        ranking.index = SearchIndex(items: [])
        XCTAssertTrue(ranking.search("dp").isEmpty)
        XCTAssertTrue(ranking.search("other").isEmpty)
    }
}
