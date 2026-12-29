import Foundation
import XCTest
@testable import KeylineCore

final class SharedSearchTests: XCTestCase {
    private func item(_ id: String, _ title: String, _ source: SearchSource = .drive) -> SearchItem {
        SearchItem(id: id, title: title, detail: "", url: nil, source: source, icon: "doc")
    }

    func testOnlineFallbackOnlyQueriesTheSelectedProvider() {
        let cached = item("drive:a", "Annual Büdget")
        func lookup(_ source: SearchSource?, results: [SearchItem] = [], incomplete: Bool = false,
                    fullText: Bool = false) -> OnlineLookup {
            OnlineLookup(source: source, fullText: fullText, query: "budget", incompleteDrive: incomplete,
                         results: results)
        }
        for source in SearchSource.allCases.map(Optional.some) + [nil] {
            XCTAssertEqual(lookup(source, incomplete: true).drive, source == .drive)
            XCTAssertEqual(lookup(source, incomplete: true).mail, source == .mail)
            XCTAssertEqual(lookup(source, incomplete: true).fastmail, source == .mail)
            XCTAssertEqual(lookup(source, fullText: true).drive, source == nil || source == .drive)
            XCTAssertEqual(lookup(source, fullText: true).mail, source == nil || source == .mail)
            XCTAssertEqual(lookup(source, fullText: true).fastmail, source == nil || source == .mail)
        }
        XCTAssertTrue(lookup(.drive).drive)
        XCTAssertTrue(lookup(.drive, results: [item("local", "Budget", .files)]).drive)
        XCTAssertTrue(lookup(.drive, results: [item("drive:b", "Budjet")]).drive)
        XCTAssertTrue(lookup(.drive, results: [cached], incomplete: true).drive)
        XCTAssertFalse(lookup(.drive, results: [cached]).drive)
        XCTAssertTrue(lookup(.mail, results: [item("mail:a", "Budget", .mail)]).mail)
    }

    func testAutomaticPermissionIsLocalToOneAccountAndRevocable() throws {
        let suite = "Keyline.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = OnlineSearchPermissions(defaults: defaults)
        for provider in OnlineAccount.allCases {
            XCTAssertFalse(settings.allows(provider, owner: "one"))
            settings.set(provider, owner: "one", defaults: defaults)
            let saved = OnlineSearchPermissions(defaults: defaults)
            XCTAssertTrue(saved.allows(provider, owner: "one"))
            XCTAssertFalse(saved.allows(provider, owner: "two"))
            XCTAssertFalse(saved.allows(provider, owner: nil))
            XCTAssertFalse(saved.allows(provider, owner: ""))
            for other in OnlineAccount.allCases where other != provider {
                XCTAssertFalse(saved.allows(other, owner: "one"))
            }
            settings.set(provider, owner: nil, defaults: defaults)
            XCTAssertFalse(OnlineSearchPermissions(defaults: defaults).allows(provider, owner: "one"))
        }
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
    }

    func testAutomaticSearchStaysInAllAndChecksEachAccountSeparately() {
        let all = Set(OnlineAccount.allCases)
        func lookup(_ allowed: Set<OnlineAccount>, _ hits: [SearchItem] = [], incomplete: Bool = false,
                    query: String = "Budget", source: SearchSource? = nil) -> OnlineLookup {
            OnlineLookup(source: source, fullText: false, query: query, incompleteDrive: incomplete,
                         results: hits, automatic: allowed)
        }
        let drive = item("drive:me:1", "Annual Büdget")
        let inbox = item("mail:me:1", "BUDGET", .mail)
        let fastmail = item("fastmail:me:2", "budget", .mail)
        let unrelated = [item("local", "Budget", .files), item("mail:me:3", "Re: Budget", .mail),
                         item("drive:me:4", "Budjet"), item("mail:local:23", "Budget", .mail)]
        XCTAssertTrue(lookup([.drive], unrelated).drive)
        XCTAssertFalse(lookup([.drive], unrelated).mail)
        XCTAssertFalse(lookup([.drive], unrelated).fastmail)
        XCTAssertTrue(lookup(all, unrelated).mail)
        XCTAssertTrue(lookup(all, unrelated).fastmail)
        XCTAssertTrue(lookup(all, [drive], incomplete: true).drive)
        XCTAssertFalse(lookup(all, [drive]).drive)
        XCTAssertFalse(lookup(all, [inbox]).mail)
        XCTAssertTrue(lookup(all, [inbox]).fastmail)
        XCTAssertTrue(lookup(all, [fastmail]).mail)
        XCTAssertFalse(lookup(all, [fastmail]).fastmail)
        for text in ["", "   ", " a ", "ab\ncd", "x\u{0}y", String(repeating: "é", count: 257)] {
            XCTAssertEqual(lookup(all, incomplete: true, query: text), lookup([], query: text))
        }
        for source in SearchSource.allCases {
            XCTAssertEqual(lookup(all, source: source), lookup([], source: source))
        }
    }

    func testHomeOnlyIncludesAvailableFavoritesRecentsAndGlobalTitleChoices() {
        let starred = item("drive:1", "Zulu")
        let recent = item("drive:2", "Yellow")
        let saved = item("drive:3", "Xerox")
        let scoped = item("drive:4", "Scope")
        let body = item("drive:5", "Private")
        let gone = item("drive:6", "Unavailable")
        let rows = [starred, recent, saved, scoped, body, item("app:1", "Alpha", .apps)]
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: rows)
        XCTAssertTrue(ranking.home().isEmpty)
        ranking.usage.recordOpen(starred, query: "z")
        ranking.usage.recordOpen(recent, query: "yellow")
        ranking.usage.setFavorite(true, for: gone)
        ranking.usage.setFavorite(true, for: starred)
        ranking.usage.setPreferred(saved, for: "xx")
        ranking.usage.setPreferred(saved, for: "copy")
        ranking.usage.setPreferred(scoped, for: "sc", source: .drive)
        ranking.usage.recordOpen(body, query: "hidden", fullText: true)
        XCTAssertEqual(ranking.home(), [starred, recent, saved])
        XCTAssertEqual(ranking.home { $0.filter { $0.id != starred.id } }, [recent, saved])
        XCTAssertEqual(ranking.search("copy").first, saved)
        ranking.usage.setFavorite(false, for: starred)
        XCTAssertEqual(ranking.home(), [recent, starred, saved])
        ranking.index = SearchIndex(items: [recent])
        XCTAssertEqual(ranking.home(), [recent])
    }

    func testCloudRenameReplacesTheCachedRowWithoutCollapsingNamesakes() {
        let old = item("drive:1", "August Budget")
        let fresh = item(old.id, "October Budget")
        let other = item("drive:2", fresh.title)
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [old, other])
        ranking.usage.setPreferred(old, for: "budget")
        XCTAssertEqual(ranking.search("budget").first, old)
        let late = ranking.search("budget", indexedTitleMatches: [fresh, fresh, other])
        XCTAssertEqual(late, [fresh, other])
        let body = ranking.search("invoices", fullText: true, contentMatches: [fresh, fresh])
        XCTAssertEqual(body, [fresh])
        XCTAssertEqual(ranking.search("budget").first, old)
        XCTAssertEqual(ranking.index.item(withID: old.id), old)
    }

    func testHomeRefillsHiddenRowsAndResolvesCachedChoicesAgainstCurrentTitles() {
        let rows = (0..<112).map { item("drive:\($0)", "File \($0)") }
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: rows)
        for (i, row) in rows.enumerated() {
            ranking.usage.setPreferred(row, for: "pick\(i)")
        }
        let visible = Set(rows.prefix(38).map(\.id))
        XCTAssertEqual(ranking.home { $0.filter { visible.contains($0.id) } },
                       Array(rows.prefix(38).reversed().prefix(32)))
        XCTAssertEqual(ranking.home(), Array(rows.reversed().prefix(32)))
        let renamed = item(rows[4].id, "A new filename")
        ranking.index = SearchIndex(items: [renamed, rows[1]])
        XCTAssertEqual(ranking.home(), [renamed, rows[1]])
        ranking.usage.setFavorite(true, for: rows[1])
        XCTAssertEqual(ranking.home(), [rows[1], renamed])
        ranking.usage.forgetPreference(for: "pick4", source: nil, fullText: false)
        XCTAssertEqual(ranking.home(), [rows[1]])
        ranking.usage = SearchUsage()
        XCTAssertTrue(ranking.home().isEmpty)
    }

    func testRenamedDriveWinnerCanDropBelowTheCachedWindow() {
        let original = item("drive:one", "Budget")
        let renamed = item(original.id, "Briefly updated general ideas")
        let others = (0..<70).map { item("drive:\($0)", "Budget \($0)") }
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [original] + others)
        XCTAssertEqual(ranking.search("budget").first, original)
        let full = SearchIndex(items: others + [renamed]).search("budget", indexedTitleMatches: [renamed])
        XCTAssertFalse(full.contains(renamed))
        XCTAssertEqual(ranking.search("budget", indexedTitleMatches: [renamed]), full)
        let kept = ranking.search("budget", indexedTitleMatches: [renamed], retaining: original.id)
        XCTAssertEqual(kept.last, renamed)
        XCTAssertEqual(kept.count, full.count)
    }

    @MainActor
    func testSharedLauncherCatalogAndPrivatePairingChanges() async throws {
        let common = await ApplicationSource.items(custom: [])
        XCTAssertEqual(common.map(\.title), ["Maps", "Shortcuts", "Compose Email", "Compose Message"])
        var a = SearchUsage()
        let b = a
        a.setFavorite(true, for: common[0])
        XCTAssertTrue(a.hasSameRecords(as: b))
        XCTAssertFalse(a.hasSamePairedRecords(as: b))
        XCTAssertTrue(a.forCloudSync().hasSamePairedRecords(as: b))
        XCTAssertTrue(a.pairedLearning { _ in false }.hasSamePairedRecords(as: b))
    }

    func testCorrectingTheFirstOpenDoesNotOverrideExplicitChoices() {
        let a = item("drive:a", "Project Atlas"), b = item("drive:b", "Project Beta")
        var usage = SearchUsage()
        var streak = SearchUsage.Corrections()
        func choose(_ row: SearchItem) {
            streak.observe(row, query: "pr", source: nil, fullText: false, usage: &usage)
            usage.recordOpen(row, query: "pr")
        }
        choose(a)
        var peer = usage
        choose(b)
        choose(b)
        XCTAssertEqual(usage.preferredID(for: "pr"), a.id)
        choose(a)
        choose(b)
        XCTAssertEqual(usage.preferredID(for: "pr"), a.id)
        choose(b)
        choose(b)
        peer.mergePaired(usage) { _ in true }
        XCTAssertEqual(peer.preferredID(for: "pr"), b.id)
        usage.setPreferred(a, for: "pr")
        for _ in 0..<5 { choose(b) }
        XCTAssertEqual(usage.preferredID(for: "pr"), a.id)
    }

    func testLateResultsAndIncomingText() throws {
        let a = item("a", "Alpha"), b = item("b", "Beta"), c = item("c", "Charlie")
        XCTAssertEqual(LauncherRanking.stabilize([c, a, b], keeping: "b", old: [a, b], learned: nil), [c, b, a])
        XCTAssertEqual(LauncherRanking.stabilize([c, a, b], keeping: "b", old: [a, b], learned: "c"), [c, a, b])
        XCTAssertEqual(LauncherRanking.stabilize([c], keeping: "b", old: [a, b], learned: nil), [c])
        let text = ActionInput(item("incoming:1", "Line one\nLine two", .bookmark))
        XCTAssertEqual(text.reference, "Line one\nLine two")
        XCTAssertEqual(text.title, "Line one Line two")
        XCTAssertNil(text.link)
        XCTAssertFalse(SearchUsage.portable(text.item.id))
        let url = try XCTUnwrap(text.draftURL(to: "test@example.com"))
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "body" }?.value, text.reference)
    }

    func testTimedDestinationsAndShortWordSwaps() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 14)))
        func parse(_ text: String) -> Date? { PlanTime.parse(text, now: now, calendar: cal) }
        let nine = try XCTUnwrap(parse("Tomorrow at 9"))
        XCTAssertEqual(cal.component(.hour, from: nine), 9)
        XCTAssertEqual(cal.component(.day, from: nine), 8)
        XCTAssertEqual(parse("tomorrow 09:00 AM"), nine)
        XCTAssertEqual(parse("Friday at noon"), parse("fri 12pm"))
        XCTAssertEqual(cal.component(.day, from: try XCTUnwrap(parse("sat 9"))), 14)
        for text in ["tomorrow 2:30", "today 12pm", "mon 25", "tomorrow", "Ana 3", "fri 2:75", "fri 13pm"] {
            XCTAssertNil(parse(text), text)
        }
        let plan = item("file:a", "Plan")
        let index = SearchIndex(items: [plan])
        XCTAssertEqual(index.search("paln"), [plan])
        XCTAssertTrue(index.search("plin").isEmpty)
    }

    func testShortcutsAndTitleQualityOutrankBoundedCorrections() {
        let invoice = item("drive:inv", "Invoice 2026.pdf")
        let exact = item("drive:name", "Invocie")
        let event = item("calendar:2", "Julia planning", .calendar)
        let index = SearchIndex(items: [invoice, exact, event])
        for typo in ["invoicce", "invoixe", "nvoice", "invoicx", "invoicex", "invoiec"] {
            XCTAssertEqual(index.search(typo).first, invoice, typo)
        }
        XCTAssertEqual(index.search("invocie"), [exact, invoice])
        XCTAssertTrue(index.search("invocie", source: .calendar).isEmpty)
        XCTAssertTrue(index.search("2025").isEmpty)
        XCTAssertTrue(index.search("20260").isEmpty)
        XCTAssertTrue(index.search("julaa", source: .drive).isEmpty)
        XCTAssertTrue(index.search("juls").isEmpty)
        XCTAssertTrue(index.search("vnvoixe").isEmpty)
        var usage = SearchUsage()
        usage.setPreferred(event, for: "invocie")
        XCTAssertEqual(index.search("invocie", usage: usage).first, event)
    }

    func testOnlyOneLongWordCanBeCorrectedInsideAnOrderedQuery() {
        let plan = item("drive:plan", "Project Design Schedule 2026")
        let minutes = item("calendar:meet", "Meeting minutes", .calendar)
        let index = SearchIndex(items: [plan, minutes])
        for query in ["proejct sche", "proj scheduel", "project desgin sch", "shcedule 2026", "projxct design schedule"] {
            XCTAssertEqual(index.search(query).first, plan, query)
        }
        XCTAssertEqual(index.search("meting min").first, minutes)
        for query in ["proejct scheduel", "projxct desgin", "shcedule 2027", "pxoj design", "scheduel project"] {
            XCTAssertTrue(index.search(query).isEmpty, query)
        }
    }

    func testSameFavoriteRecentAndLearnedOrderAcrossDevices() throws {
        let report = item("drive:report", "Budget Report")
        let receipt = item("drive:receipt", "Budget Receipt")
        let phoneOnly = item("pin:private", "Budget.txt", .files)
        let a = SearchIndex(items: [receipt, report, phoneOnly])
        let b = SearchIndex(items: [report, receipt])
        var phone = SearchUsage(), mac = SearchUsage()
        phone.recordOpen(receipt, query: "br")
        phone.recordOpen(phoneOnly, query: "private")
        phone.setFavorite(true, for: report)
        phone.setFavorite(true, for: phoneOnly)
        let shared = phone.pairedLearning { _ in true }
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(shared), as: UTF8.self).contains("private"))
        XCTAssertFalse(phone.forCloudSync().isFavorite(report.id))
        mac.mergePaired(shared, available: b.contains)
        mac.mergePaired(shared, available: b.contains)
        XCTAssertEqual(b.search("", usage: mac), [report, receipt])
        XCTAssertEqual(b.search("bu", usage: mac), [report, receipt])
        XCTAssertEqual(b.search("br", usage: mac).first, receipt)
        XCTAssertEqual(b.search("", usage: mac), a.search("", usage: phone, source: .drive))
        XCTAssertEqual(mac.openCount(for: receipt), 1)
        mac.setFavorite(false, for: report)
        phone.mergePaired(mac, available: a.contains)
        phone.mergePaired(shared, available: a.contains)
        XCTAssertFalse(phone.isFavorite(report.id))
        XCTAssertTrue(phone.isFavorite(phoneOnly.id))
        XCTAssertEqual(a.search("", usage: phone, source: .drive).first, receipt)
        XCTAssertFalse(SearchIndex(items: []).search("", usage: phone).contains(report))
    }

    func testEarlierUsageDecodesAndRecentWindowStaysBounded() throws {
        let old = #"{"deviceID":"test","clock":0,"countsByItem":{},"preferences":{}}"#
        var usage = try JSONDecoder().decode(SearchUsage.self, from: Data(old.utf8))
        let rows = (0..<50).map { item("drive:\($0)", "Entry \($0)") }
        for entry in rows { usage.recordOpen(entry, query: "") }
        let restored = try JSONDecoder().decode(SearchUsage.self, from: JSONEncoder().encode(usage))
        XCTAssertEqual(rows.filter { restored.isRecent($0.id) }.count, 32)
        XCTAssertEqual(SearchIndex(items: rows).search("", usage: restored), Array(rows.suffix(32).reversed()))
    }

    func testDuplicateWebDestinationsKeepTheChosenProviderAndDoNotCollapseDistinctQueries() {
        let same = URL(string: "https://example.com/doc?id=1")
        let drive = SearchItem(id: "drive:1", title: "Plan", detail: "", url: same, source: .drive, icon: "doc")
        let page = SearchItem(id: "bookmark:1", title: "Plan", detail: "", url: same, source: .bookmark, icon: "bookmark")
        let other = SearchItem(id: "safari:2", title: "Plan", detail: "", url: URL(string: "https://example.com/doc?id=2"),
                               source: .safari, icon: "safari")
        XCTAssertEqual([drive, page, other].uniqueWebDestinations(), [drive, other])
        XCTAssertEqual([drive, page, other].uniqueWebDestinations(retaining: page.id), [page, other])
        let folder = SearchItem(id: "drive:f", title: "Plan", detail: "", url: same, source: .drive, icon: "folder")
        let alias = SearchItem(id: "app:link:2", title: "Client", detail: "", url: same, source: .apps, icon: "link")
        XCTAssertEqual([drive, folder, alias, page].uniqueWebDestinations(), [drive, folder, alias])
    }

    func testTypedSearchCorpusAcrossSourcesAndIndexSizes() {
        let samples: [(String, SearchItem)] = [
            ("mp", item("drive:one", "Microgrid Plan")),
            ("cafe", item("file:one", "Café Menu.pdf", .files)),
            ("jw", item("contact:one", "Jamie Wu", .contacts)),
            ("team rev", item("calendar:one", "Team Design Review", .calendar)),
            ("ceramics", item("reminder:one", "Collect ceramics", .reminders)),
            ("itinerary", item("mail:one", "Trip itinerary", .mail)),
            ("itinerayr", item("mail:one", "Trip itinerary", .mail)),
        ]
        let data = samples.map(\.1) + (0..<1200).map { item("drive:\($0)", "Artifact \($0)") }
        var launcher = LauncherRanking()
        launcher.index = SearchIndex(items: data)
        for (text, target) in samples {
            let rows = launcher.search(text)
            XCTAssertEqual(rows.first?.id, target.id, text)
            XCTAssertEqual(rows, Array(launcher.index.search(text, limit: 2000).prefix(32)))
            XCTAssertEqual(launcher.search(text, source: target.source).first?.id, target.id)
        }
    }
}
