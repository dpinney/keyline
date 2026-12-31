import Foundation
import XCTest
@testable import KeylineCore

final class SharedSearchTests: XCTestCase {
    private func item(_ id: String, _ title: String, _ source: SearchSource = .drive) -> SearchItem {
        SearchItem(id: id, title: title, detail: "", url: nil, source: source, icon: "doc")
    }

    func testJoinedSearchTextStillRequiresAnExplicitProviderChoice() {
        for text in ["کوه\u{200C}نورد", "Team 👩🏽‍💻", "a\u{2028}b", "a\u{2029}b"] {
            let lookup = OnlineLookup(source: nil, fullText: false, query: text,
                                      automatic: Set(OnlineAccount.allCases))
            XCTAssertFalse(lookup.drive)
            XCTAssertFalse(lookup.fastmail)
        }
    }

    func testSavedPermissionsKeepPlatformControlExclusions() {
        for scalar in "\u{0}\u{200B}\u{2060}\u{1D173}\u{E0001}\u{E0101}".unicodeScalars
            where CharacterSet.controlCharacters.contains(scalar) {
            let lookup = OnlineLookup(source: nil, fullText: false, query: "a\(scalar)b",
                                      automatic: Set(OnlineAccount.allCases))
            XCTAssertFalse(lookup.drive)
            XCTAssertFalse(lookup.fastmail)
        }
    }

    func testSelectedProviderAlwaysChecksForNewerMatches() {
        for source in SearchSource.allCases.map(Optional.some) + [nil] {
            for fullText in [true, false] {
                let lookup = OnlineLookup(source: source, fullText: fullText, query: "budget")
                XCTAssertEqual(lookup.drive, source == .drive || (source == nil && fullText))
                XCTAssertEqual(lookup.fastmail, source == .mail || (source == nil && fullText))
            }
        }
    }

    func testAutomaticPermissionIsLocalToOneAccountAndRevocable() throws {
        let suite = "Keyline.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["drive": "one"], forKey: "searchAll.onlineAccounts")
        var settings = OnlineSearchPermissions(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "searchAll.onlineAccounts"))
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
        func lookup(_ allowed: Set<OnlineAccount>, query: String = "Budget", source: SearchSource? = nil) -> OnlineLookup {
            OnlineLookup(source: source, fullText: false, query: query, automatic: allowed)
        }
        for allowed: Set<OnlineAccount> in [[], [.drive], [.fastmail], all] {
            XCTAssertEqual(lookup(allowed).drive, allowed.contains(.drive))
            XCTAssertEqual(lookup(allowed).fastmail, allowed.contains(.fastmail))
        }
        for text in ["", "   ", " a ", "ab\ncd", "x\u{0}y", String(repeating: "é", count: 257)] {
            XCTAssertEqual(lookup(all, query: text), lookup([], query: text))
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
        let rows = [starred, recent, saved, scoped, body, item("contact:1", "Alpha", .contacts)]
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
    func testCorrectingTheFirstOpenDoesNotOverrideExplicitChoices() {
        let a = item("drive:a", "Project Atlas"), b = item("drive:b", "Project Beta")
        var usage = SearchUsage()
        var streak = SearchUsage.Corrections()
        func choose(_ row: SearchItem) {
            streak.observe(row, query: "pr", source: nil, fullText: false, usage: &usage)
            usage.recordOpen(row, query: "pr")
        }
        choose(a)
        choose(b)
        choose(b)
        XCTAssertEqual(usage.preferredID(for: "pr"), a.id)
        choose(a)
        choose(b)
        XCTAssertEqual(usage.preferredID(for: "pr"), a.id)
        choose(b)
        choose(b)
        XCTAssertEqual(usage.preferredID(for: "pr"), b.id)
        usage.setPreferred(a, for: "pr")
        for _ in 0..<5 { choose(b) }
        XCTAssertEqual(usage.preferredID(for: "pr"), a.id)
    }

    func testLateResultsAndMultilineTitles() throws {
        let a = item("a", "Alpha"), b = item("b", "Beta"), c = item("c", "Charlie")
        XCTAssertEqual(LauncherRanking.stabilize([c, a, b], keeping: "b", old: [a, b], learned: nil), [c, b, a])
        XCTAssertEqual(LauncherRanking.stabilize([c, a, b], keeping: "b", old: [a, b], learned: "c"), [c, a, b])
        XCTAssertEqual(LauncherRanking.stabilize([c], keeping: "b", old: [a, b], learned: nil), [c])
        let text = ActionInput(item("calendar:1", "Line one\nLine two", .calendar))
        XCTAssertEqual(text.reference, "Line one Line two")
        XCTAssertEqual(text.title, "Line one Line two")
        XCTAssertNil(text.link)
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
        let plan = item("drive:a", "Plan")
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
        let page = SearchItem(id: "drive:shortcut", title: "Plan", detail: "", url: same, source: .drive, icon: "bookmark")
        let other = SearchItem(id: "drive:2", title: "Plan", detail: "", url: URL(string: "https://example.com/doc?id=2"),
                               source: .drive, icon: "safari")
        XCTAssertEqual([drive, page, other].uniqueWebDestinations(), [drive, other])
        XCTAssertEqual([drive, page, other].uniqueWebDestinations(retaining: page.id), [page, other])
        let folder = SearchItem(id: "drive:f", title: "Plan", detail: "", url: same, source: .drive, icon: "folder")
        let alias = SearchItem(id: "drive:3", title: "Client", detail: "", url: same, source: .drive, icon: "link")
        XCTAssertEqual([drive, folder, alias, page].uniqueWebDestinations(), [drive, folder, alias])
    }

    func testTypedSearchCorpusAcrossSourcesAndIndexSizes() {
        let samples: [(String, SearchItem)] = [
            ("mp", item("drive:one", "Microgrid Plan")),
            ("cafe", item("drive:a:one", "Café Menu.pdf", .drive)),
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

    func testUpgradeKeepsOnlyCompatiblePreferencesAndFavorites() throws {
        // 0.12 could record a title for a local Drive mirror in the Drive
        // scope, as well as messages from several unrelated mail accounts.
        let old = #"""
        {
          "deviceID":"one", "clock":30,
          "countsByItem":{"drive:a:x":{"one":2},"file:temp":{"one":8}},
          "stars":{"drive:a:x":{"enabled":true,"stamp":23,"device":"one"},
                   "safari:old":{"enabled":true,"stamp":30,"device":"one"}},
          "recentOpens":{"contact:ada":2,"fastmail:a:msg":4,"file:temp":18,"mail:local:7":27},
          "preferences":{
            ":x":{"itemID":"drive:a:x","stamp":11,"deviceID":"one","explicit":true},
            "mail:email":{"itemID":"fastmail:a:msg","stamp":16,"deviceID":"one","explicit":true},
            "calendar:review":{"itemID":"calendar:review","stamp":20,"deviceID":"one","explicit":false},
            "fullText::due":{"itemID":"reminder:local:r","stamp":21,"deviceID":"one","explicit":false},
            "fullText:mail:legacy":{"itemID":"mail:local:7","stamp":10,"deviceID":"one","explicit":true},
            "drive:mirror":{"itemID":"file:temp","stamp":29,"deviceID":"one","explicit":false,"desktopDrive":true},
            "files:doc":{"itemID":"drive:a:x","stamp":21,"deviceID":"one","explicit":true},
            ":local":{"itemID":"app:com.example","stamp":22,"deviceID":"one","explicit":true},
            ":gone":{"itemID":"spotlight:41","stamp":29,"deviceID":"one","explicit":true}
          },
          "spotlightPaths":{"spotlight:41":"/private/path"}
        }
        """#
        let saved = try JSONDecoder().decode(SearchUsage.self, from: Data(old.utf8))
        XCTAssertEqual(saved.preferredID(for: "x"), "drive:a:x")
        XCTAssertEqual(saved.preferredID(for: "email", source: .mail), "fastmail:a:msg")
        XCTAssertEqual(saved.preferredID(for: "review", source: .calendar), "calendar:review")
        XCTAssertEqual(saved.preferredID(for: "due", fullText: true), "reminder:local:r")
        XCTAssertEqual(saved.openCount(for: item("drive:a:x", "Report")), 2)
        XCTAssertEqual(saved.openCount(for: item("file:temp", "Report")), 0)
        XCTAssertTrue(saved.isFavorite("drive:a:x"))
        XCTAssertTrue(saved.isRecent("contact:ada"))
        XCTAssertTrue(saved.isRecent("fastmail:a:msg"))
        XCTAssertNil(saved.preferredID(for: "mirror", source: .drive))
        XCTAssertNil(saved.preferredID(for: "legacy", source: .mail, fullText: true))
        let updated = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        for value in ["spotlight:", "safari:", "file:", "app:", "files:", "mail:local:", "private"] {
            XCTAssertFalse(updated.contains(value), value)
        }
    }

    func testRemovedAccountCannotTransferOnlineConsent() throws {
        let suite = "Keyline.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "searchAll.onlineAccounts.v2"
        defaults.set(["drive": "one", "iCloudMail": "two"], forKey: key)
        let current = OnlineSearchPermissions(defaults: defaults)
        XCTAssertFalse(current.allows(.fastmail, owner: "two"))
        XCTAssertTrue(current.allows(.drive, owner: "one"))
        XCTAssertEqual(defaults.dictionary(forKey: key) as? [String: String], ["drive": "one"])
    }
}
