import Foundation
import XCTest
@testable import KeylineCore

final class ActionEngineTests: XCTestCase {
    private let web = URL(string: "https://example.org/index?a=1&b=a+b#fragment")!

    func testAccountSubjectOnlyUsesShareableFields() {
        for source in [SearchSource.contacts, .calendar, .reminders] {
            let row = SearchItem(id: "item", title: "Team meeting", detail: "Private notes",
                                 url: web, source: source, icon: "calendar", keywords: ["Private"])
            let subject = ActionSubject(item: row)
            XCTAssertEqual(subject.text, "Team meeting")
            XCTAssertNil(subject.url)
            XCTAssertEqual(subject.planNotes, "")
        }
        let item = SearchItem(id: "item", title: "Report", detail: "Classified", url: web,
                              source: .drive, icon: "doc")
        let subject = ActionSubject(item: item)
        XCTAssertEqual(subject.text, "Report\n" + web.absoluteString)
        XCTAssertEqual(subject.url, web)
        XCTAssertEqual(subject.planNotes, "")
        XCTAssertEqual(ActionSubject(item: item, text: "Body\nline two").planNotes, "Body\nline two")
    }

    func testLinkPlaceholdersFailClosedAndNeverUseFilePathsOrCredentials() throws {
        let template = ActionRecipe(name: "Link", pattern: "{url}")
        for raw in ["file:///etc/hosts", "javascript:void(0)", "https://user:secret@example.org",
                    "https://example.org and more", "https://", "https://x@y.com"] {
            XCTAssertThrowsError(try template.render(ActionSubject(text: raw))) {
                XCTAssertEqual($0 as? ActionFailure, .missingLink)
            }
        }
        XCTAssertEqual(try template.render(ActionSubject(text: web.absoluteString)), web.absoluteString)
        for source in [SearchSource.clipboard, .snippets] {
            let row = SearchItem(id: "local", title: web.absoluteString, detail: "", url: web,
                                 source: source, icon: source.icon)
            XCTAssertNil(ActionSubject(item: row).url)
            XCTAssertEqual(ActionSubject(item: row, text: web.absoluteString).url, web)
        }
    }

    func testShortcutsAndEmailFieldsRoundTripWithoutParameterInjection() throws {
        let sample = "A+b &bcc=other@example.org\r\n?name=Test#😄 %23 + / {title} ‐ 안녕"
        let input = ActionSubject(text: sample, title: "Re: A+B\nBcc: fake")
        let named = "My #1 &input=clipboard + Hello"
        let shortcut = try XCTUnwrap(URLComponents(url: input.shortcutURL(named: named), resolvingAgainstBaseURL: false))
        XCTAssertEqual(shortcut.scheme, "shortcuts")
        XCTAssertEqual(shortcut.host, "run-shortcut")
        XCTAssertNil(shortcut.fragment)
        XCTAssertEqual(shortcut.queryItems?.map(\.name), ["name", "input", "text"])
        XCTAssertEqual(shortcut.queryItems?.map(\.value), [named, "text", sample])
        let draft = try XCTUnwrap(URLComponents(url: input.mailURL(), resolvingAgainstBaseURL: false))
        XCTAssertEqual(draft.scheme, "mailto")
        XCTAssertTrue(draft.path.isEmpty)
        XCTAssertEqual(draft.queryItems?.map(\.name), ["subject", "body"])
        XCTAssertEqual(draft.queryItems?.map(\.value), ["Re: A+B", sample])
        XCTAssertFalse(draft.percentEncodedQuery?.contains("+") ?? true)
    }

    func testNoTruncatedHandoffsOrMalformedShortcutNames() {
        let tooLong = ActionSubject(text: String(repeating: "+", count: 6_000))
        XCTAssertThrowsError(try tooLong.mailURL())
        XCTAssertThrowsError(try tooLong.shortcutURL(named: "Save"))
        let short = ActionSubject(text: "Text")
        for name in ["  ", "bad\nname", "hidden\u{00}name", String(repeating: "ñ", count: 140)] {
            XCTAssertThrowsError(try short.shortcutURL(named: name))
        }
    }

    func testTemplateSubstitutionsAreNonrecursiveAndBounded() throws {
        let input = ActionSubject(text: "Keep {title} verbatim", title: "Heading", url: web)
        let template = ActionRecipe(name: "Make note", pattern: "{title}\n{text} · {url} {other}")
        XCTAssertEqual(try template.render(input), "Heading\nKeep {title} verbatim · " + web.absoluteString + " {other}")
        let explosive = ActionRecipe(name: "Double", pattern: "{text}{text}")
        XCTAssertThrowsError(try explosive.render(ActionSubject(text: String(repeating: "x", count: 500_001)))) {
            XCTAssertEqual($0 as? ActionFailure, .templateTooLarge)
        }
    }

    func testSavedActionsAndVerbRanking() throws {
        let custom = ActionRecipe(name: "Meeting notes", kind: .shortcut, pattern: "Log into Notes")
        XCTAssertEqual(ActionRecipe.decode(try JSONEncoder().encode([custom])), [custom])
        XCTAssertTrue(ActionRecipe.decode(try JSONEncoder().encode([custom, custom])).isEmpty)
        XCTAssertTrue(ActionRecipe.decode(Data("malformed".utf8)).isEmpty)
        XCTAssertFalse(ActionRecipe(name: "Missing", kind: .shortcut, pattern: "").valid)
        XCTAssertFalse(ActionRecipe(name: "Newline\nin name").valid)
        XCTAssertEqual(ActionChoice.results("meeting notes", recipes: [custom]), [.recipe(custom)])
        XCTAssertEqual(ActionChoice.results("UPP", recipes: []), [.builtIn(.upper)])
        XCTAssertEqual(ActionChoice.results("shortcut", recipes: [custom]).first, .builtIn(.shortcut))
        XCTAssertEqual(ActionChoice.results("event sched", recipes: []).first, .builtIn(.event))
        XCTAssertEqual(ActionChoice.results("translate", recipes: []).first, .builtIn(.translate))
        XCTAssertEqual(ActionChoice.results("summary", recipes: []), [.builtIn(.summarize)])
        XCTAssertTrue(ActionChoice.results(String(repeating: "x", count: 1024), recipes: []).isEmpty)
    }

    func testSchedulingRequiresExplicitDayAndTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 14)))
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 12)))
        func matches(_ command: String) -> [ActionChoice] {
            ActionChoice.results(command, recipes: [], now: now, calendar: calendar)
        }
        XCTAssertEqual(matches("schedule event tomorrow at noon"), [.timed(.event, noon)])
        XCTAssertEqual(matches("Remind me tomorrow 12 pm"), [.timed(.reminder, noon)])
        XCTAssertEqual(matches("task tomorrow 12:00"), [.timed(.reminder, noon)])
        XCTAssertTrue(matches("schedule 3").isEmpty)
        XCTAssertTrue(matches("remind today at noon").isEmpty)
        XCTAssertTrue(matches("schedule tomorrow at 25:00").isEmpty)
    }

    func testTransformsPreserveTextAndLineConventions() throws {
        XCTAssertEqual(try ActionVerb.upper.transform("Café + 東京"), "CAFÉ + 東京")
        XCTAssertEqual(try ActionVerb.lower.transform("ONE two"), "one two")
        XCTAssertEqual(try ActionVerb.compact.transform(" \t Hello   world \n   Next  "), "Hello world Next")
        XCTAssertEqual(try ActionVerb.sort.transform("c\r\na\r\nb\r\n"), "a\r\nb\r\nc\r\n")
        XCTAssertEqual(try ActionVerb.sort.transform("b\ra\r"), "a\rb\r")
        XCTAssertEqual(try ActionVerb.unique.transform("A\nA\nB\nA\n"), "A\nB\n")
        XCTAssertEqual(try ActionVerb.unique.transform("a\n\nb\na"), "a\n\nb")
    }

    func testSummaryIsExtractiveOrderedAndKeepsNumbers() throws {
        let original = "Revenue increased 5.5%. A minor aside. Revenue grew despite higher costs. Costs remain elevated."
        let expected = "Revenue increased 5.5%. Revenue grew despite higher costs."
        XCTAssertEqual(try ActionVerb.summarize.transform(original), expected)
        XCTAssertEqual(try ActionVerb.summarize.transform("  One sentence.  "), "One sentence.")
        XCTAssertEqual(try ActionVerb.summarize.transform("Hello.\nHello.\nHello."), "Hello.")
        XCTAssertEqual(try ActionVerb.summarize.transform("첫째。둘째。셋째。"), "첫째。 둘째。")
        XCTAssertThrowsError(try ActionVerb.summarize.transform(String(repeating: "a", count: 256_000)))
    }

    func testAppendPreservesOriginalBytesAndRejectsMalformedDocuments() throws {
        let base = Data("\u{FEFF}First\r\nSecond".utf8)
        let result = try ActionTextFile.appending("Third", to: base)
        XCTAssertEqual(result, Data("\u{FEFF}First\r\nSecond\r\nThird\r\n".utf8))
        XCTAssertTrue(result.starts(with: base))
        XCTAssertEqual(try ActionTextFile.appending("Two\n", to: Data("One\n".utf8)), Data("One\nTwo\n".utf8))
        XCTAssertEqual(try ActionTextFile.appending("First", to: Data()), Data("First\n".utf8))
        XCTAssertThrowsError(try ActionTextFile.appending("no", to: Data([0xff, 0xfe])))
        XCTAssertThrowsError(try ActionTextFile.appending("no", to: Data([65, 0])))
        XCTAssertThrowsError(try ActionTextFile.appending("", to: Data()))
        XCTAssertThrowsError(try ActionTextFile.appending("x", to: Data(repeating: 65, count: ActionTextFile.limit)))
    }

    #if os(macOS)
    func testFileAppendRejectsSymlinksMissingAndInvalidFiles() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("example.txt")
        let link = folder.appendingPathComponent("alias.txt")
        XCTAssertThrowsError(try ActionTextFile.appendCoordinated("orphan", to: file))
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        try Data("one".utf8).write(to: file)
        try ActionTextFile.appendCoordinated("two", to: file)
        try ActionTextFile.appendCoordinated("three", to: file)
        XCTAssertEqual(try Data(contentsOf: file), Data("one\ntwo\nthree\n".utf8))
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try ActionTextFile.appendCoordinated("via link", to: link))
        XCTAssertEqual(try Data(contentsOf: file), Data("one\ntwo\nthree\n".utf8))
        let invalid = Data([0xff, 0xfe, 0])
        try invalid.write(to: file)
        XCTAssertThrowsError(try ActionTextFile.appendCoordinated("bad", to: file))
        XCTAssertEqual(try Data(contentsOf: file), invalid)
    }

    func testFileCoordinatorMustGrantAccessBeforeWriting() throws {
        let fm = FileManager.default
        let file = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        defer { try? fm.removeItem(at: file) }
        try Data("before".utf8).write(to: file)
        // Some test hosts block XPC to the system file coordination service.
        // Probe independently and verify the app fails closed on those hosts.
        var error: NSError?
        var granted = false
        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &error) { _ in granted = true }
        if granted && error == nil {
            try ActionTextFile.append("after", to: file)
            XCTAssertEqual(try Data(contentsOf: file), Data("before\nafter\n".utf8))
        } else {
            XCTAssertThrowsError(try ActionTextFile.append("after", to: file)) {
                XCTAssertEqual($0 as? ActionFailure, .fileAccess)
            }
            XCTAssertEqual(try Data(contentsOf: file), Data("before".utf8))
        }
        XCTAssertThrowsError(try ActionTextFile.append("unsafe", to: file.appendingPathExtension("json"))) {
            XCTAssertEqual($0 as? ActionFailure, .fileType)
        }
    }
    #endif
}
