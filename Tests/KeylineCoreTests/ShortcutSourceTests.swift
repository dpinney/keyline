import Foundation
import XCTest
@testable import KeylineCore

final class ShortcutSourceTests: XCTestCase {
    private func item(_ title: String, _ url: URL?, source: SearchSource = .shortcuts) -> SearchItem {
        let prefix = source == .apps ? "app:link:" : "shortcut:"
        return SearchItem(id: prefix + UUID().uuidString, title: title, detail: "",
                          url: url, source: source, icon: "play")
    }

    func testNamedRunsPreserveLiteralNamesAndCannotInjectQueryItems() throws {
        for title in ["1THT", "My:Name", "A+B & #? 👩‍💻", "https://example.org/?a=1&input=clipboard"] {
            let url = try XCTUnwrap(ApplicationSource.shortcutURL(named: title))
            let shortcut = item(title, url)
            XCTAssertEqual(shortcut.shortcutName, title)
            let run = try XCTUnwrap(ApplicationSource.shortcutRunURL(for: shortcut))
            XCTAssertEqual(run.scheme, "shortcuts")
            XCTAssertEqual(run.host, "run-shortcut")
            XCTAssertFalse(run.absoluteString.contains("+"))
            let parts = try XCTUnwrap(URLComponents(url: run, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "name", value: title)])
        }
        XCTAssertNil(ApplicationSource.shortcutURL(named: "  "))
        XCTAssertNil(ApplicationSource.shortcutURL(named: "A\nB"))
        let other = item("Shown", ApplicationSource.shortcutURL(named: "Different"))
        XCTAssertNil(ApplicationSource.shortcutRunURL(for: other))
    }

    func testCaptureSendsOneTextInputWithTitleAndLink() throws {
        let title = "A+B & #? 📎\nPlan&name=Other"
        for link in [try XCTUnwrap(URL(string: "https://example.org/a%20b?q=a+b&input=clipboard#part")),
                     URL(fileURLWithPath: "/tmp/A+B & Plan.pdf")] {
            let url = try XCTUnwrap(ApplicationSource.captureURL(title: title, link: link))
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "shortcuts")
            XCTAssertEqual(parts.host, "run-shortcut")
            XCTAssertEqual(parts.queryItems, [
                URLQueryItem(name: "name", value: "1THT"),
                URLQueryItem(name: "input", value: "text"),
                URLQueryItem(name: "text", value: "A+B & #? 📎 Plan&name=Other\n" + link.absoluteString)
            ])
            XCTAssertFalse(url.absoluteString.contains("+"))
            XCTAssertNil(item("1THT", url).shortcutName)
        }
    }

    func testCaptureRejectsUnusableOrCredentialedLinks() throws {
        for raw in ["javascript:alert(1)", "shortcuts://run-shortcut?name=X",
                    "https://user:pass@example.org/", "https:missing-host", "keyline://search"] {
            let link = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(ApplicationSource.captureURL(title: "Report", link: link))
        }
        XCTAssertNil(ApplicationSource.captureURL(title: "  ", link: URL(fileURLWithPath: "/tmp/x")))
    }

    func testOnlyPlainRunLinksAreAppleShortcuts() throws {
        let links = [
            "shortcuts://", "shortcuts://open-shortcut?name=Run",
            "shortcuts://run-shortcut?name=Run&input=clipboard",
            "shortcuts://run-shortcut?name=Run&name=Other",
            "shortcuts://run-shortcut?name=%20", "shortcuts://run-shortcut?name=A%00B",
            "shortcuts://run-shortcut?name=Run#fragment",
            "shortcuts://user@run-shortcut?name=Run", "shortcuts://run-shortcut:80?name=Run",
            "shortcuts://run-shortcut/path?name=Run",
            "https://run-shortcut?name=Run", "file:///Applications/Shortcuts.app"
        ]
        let apps = try links.map { raw -> SearchItem in
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(ApplicationSource.shortcutRunURL(for: item("Run", url)), raw)
            let app = item("Run", url, source: .apps)
            XCTAssertNil(app.shortcutName, raw)
            return app
        }
        let catalog = SearchIndex(items: apps)
        XCTAssertEqual(catalog.search("", source: .apps).count, apps.count)
        XCTAssertTrue(catalog.search("", source: .shortcuts).isEmpty)
        XCTAssertTrue(catalog.search("run", source: .shortcuts).isEmpty)
    }

    func testCustomLaunchersCrossListAndKeepTheirLearnedTargets() throws {
        let title = "Morning Report"
        let run = item(title, ApplicationSource.shortcutURL(named: title))
        let legacy = item("Monthly Report", ApplicationSource.shortcutURL(named: "Personal Report"), source: .apps)
        XCTAssertEqual(legacy.shortcutName, "Personal Report")
        let generic = item("Media Reader", URL(string: "https://example.org"), source: .apps)
        let filler = (0..<600).map { item("Media Record \($0)", nil, source: .apps) }
        let index = SearchIndex(items: [run, legacy, generic] + filler)
        for text in ["", "mr", "report"] {
            XCTAssertEqual(Set(index.search(text, source: .shortcuts)), [legacy, run])
        }
        XCTAssertEqual(index.search("report", source: .apps), [legacy])
        XCTAssertEqual(Set(index.search("report")), [legacy, run])
        var usage = SearchUsage()
        usage.recordOpen(legacy, query: "mine")
        usage.recordOpen(run, query: "work")
        usage.recordOpen(generic, query: "read")
        let copy = try JSONDecoder().decode(SearchUsage.self, from: JSONEncoder().encode(usage))
        XCTAssertEqual(copy.learnedID(for: "mine", source: .shortcuts, fullText: false), legacy.id)
        XCTAssertEqual(copy.learnedID(for: "mine", source: .apps, fullText: false), legacy.id)
        XCTAssertEqual(copy.learnedID(for: "work", source: .shortcuts, fullText: false), run.id)
        XCTAssertNil(copy.learnedID(for: "work", source: .apps, fullText: false))
        XCTAssertNil(copy.learnedID(for: "read", source: .shortcuts, fullText: false))
        XCTAssertEqual(index.search("mine", usage: copy, source: .shortcuts).first, legacy)
        XCTAssertEqual(Set(index.search("", usage: copy, source: .shortcuts)), [legacy, run])
    }

    func testShortcutNamesCountsAndForgetMarkersStayLocal() throws {
        var usage = SearchUsage()
        let shortcut = item("Private", ApplicationSource.shortcutURL(named: "Private"))
        let link = item("Personal", ApplicationSource.shortcutURL(named: "Personal"), source: .apps)
        for row in [shortcut, link] {
            usage.recordOpen(row, query: row.title)
            usage.setPreferred(row, for: "remember", source: .shortcuts)
            usage.forgetPreference(for: "remember", source: .shortcuts, fullText: false)
            XCTAssertEqual(usage.openCount(for: row), 1)
            XCTAssertEqual(usage.forCloudSync().openCount(for: row), 0)
            XCTAssertNil(usage.forCloudSync().preferredID(for: row.title))
        }
        let json = String(decoding: try JSONEncoder().encode(usage.forCloudSync()), as: UTF8.self)
        XCTAssertFalse(json.contains("remember"))
    }

    func testCatalogAddsLiteralTitlesOnceAndPreservesLaunchers() throws {
        var catalog = ShortcutCatalog()
        XCTAssertEqual(try catalog.add(["1THT", "1THT ", "  ", "Plan:Today", "Make Report", "A+B & #? 📎"]), 4)
        XCTAssertEqual(try catalog.add(["1THT"]), 0)
        let custom = item("1THT", ApplicationSource.shortcutURL(named: "1THT"), source: .apps)
        let alias = item("Report", ApplicationSource.shortcutURL(named: "Make Report"), source: .apps)
        let rows = catalog.items(alongside: [custom, alias])
        XCTAssertEqual(Set(rows.map(\.title)), ["Make Report", "Plan:Today", "A+B & #? 📎"])
        XCTAssertTrue(rows.allSatisfy { $0.shortcutName == $0.title && $0.url?.host == "run-shortcut" })
        let editor = try XCTUnwrap(ShortcutCatalog.editorURL(for: "A+B & #? 📎"))
        XCTAssertEqual(editor.host, "open-shortcut")
        XCTAssertEqual(URLComponents(url: editor, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "A+B & #? 📎")
        let suite = "ShortcutCatalog-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try catalog.save(to: defaults)
        XCTAssertEqual(ShortcutCatalog.load(from: defaults), catalog)
        XCTAssertThrowsError(try catalog.add(["Extra", "Bad\u{0}Name"]))
        XCTAssertEqual(ShortcutCatalog.load(from: defaults), catalog)
        catalog.remove(try XCTUnwrap(catalog.saved.first?.id))
        XCTAssertEqual(catalog.saved.count, 3)
    }

    #if os(macOS)
    func testLibraryRenameUpdatesTheNameAndPreservesLearning() throws {
        let id = UUID()
        var catalog = ShortcutCatalog()
        let initial = try ShortcutCatalog.parseList("Make (report) (\(id))\r\nMake (report) (\(id))\n")
        XCTAssertEqual(initial.count, 1)
        catalog.replaceLibrary(with: initial)
        let first = try XCTUnwrap(catalog.items(alongside: []).first)
        XCTAssertEqual(first.title, "Make (report)")
        var usage = SearchUsage()
        usage.recordOpen(first, query: "daily", source: .shortcuts)
        let changed = try ShortcutCatalog.parseList("Update Notes (\(id))\n")
        catalog.replaceLibrary(with: changed)
        let updated = catalog.items(alongside: [])
        let index = SearchIndex(items: updated)
        XCTAssertEqual(index.search("daily", usage: usage, source: .shortcuts).first?.id, first.id)
        XCTAssertEqual(index.search("un").first?.shortcutName, "Update Notes")
        XCTAssertTrue(index.search("make").isEmpty)
        XCTAssertThrowsError(try ShortcutCatalog.parseList("Unrecognized response"))
        XCTAssertTrue(try ShortcutCatalog.parseList("").isEmpty)
        _ = try catalog.add(["My Manual Shortcut"])
        catalog.setAutomatic(false)
        catalog.replaceLibrary(with: changed)
        XCTAssertEqual(catalog.items(alongside: []).map(\.title), ["My Manual Shortcut"])
    }
    #endif
}
