import Foundation
#if canImport(EventKit)
import EventKit
#endif
import XCTest
@testable import KeylineCore

final class DestinationTests: XCTestCase {
    private let file = SearchItem(id: "drive:a:one", title: "Budget.pdf", detail: "Documents",
                                  url: URL(string: "https://drive.google.com/open?id=one"), source: .drive, icon: "doc")
    private let person = DestinationPerson("contact:ada", name: "Ada Lovelace",
                                           addresses: ["ada+notes@example.org", "team@example.org"])!

    private func actions(_ input: ActionInput, mail: Bool = true, plans: Set<PlanningKind> = [.event, .reminder]) -> DestinationCatalog {
        DestinationCatalog(input: input, people: [person], canCompose: mail, canPlan: plans)
    }

    func testPlanningUsesTheNextOccurrenceOfARepeatedTime() throws {
        let formatter = ISO8601DateFormatter()
        for (zone, time, firstUTC, secondUTC) in [
            ("America/New_York", "1:30", "2026-11-01T05:30:00Z", "2026-11-01T06:30:00Z"),
            ("Australia/Lord_Howe", "1:45", "2026-04-04T14:45:00Z", "2026-04-04T15:15:00Z")
        ] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let first = try XCTUnwrap(formatter.date(from: firstUTC))
            let second = try XCTUnwrap(formatter.date(from: secondUTC))
            let today = "today at \(time) am"
            let sunday = "Sun \(time)"
            XCTAssertEqual(PlanTime.parse(today, now: first.addingTimeInterval(-60), calendar: calendar), first, zone)
            for now in [first, second.addingTimeInterval(-60)] {
                XCTAssertEqual(PlanTime.parse(today, now: now, calendar: calendar), second, zone)
                XCTAssertEqual(PlanTime.parse(sunday, now: now, calendar: calendar), second, zone)
            }
            // Times before the repeated interval still expire normally.
            XCTAssertNil(PlanTime.parse("today 00:45", now: first, calendar: calendar), zone)
            XCTAssertNil(PlanTime.parse(today, now: second, calendar: calendar), zone)
            XCTAssertEqual(PlanTime.parse(sunday, now: second, calendar: calendar),
                           calendar.date(byAdding: .day, value: 7, to: second), zone)
        }
    }

    func testEverySourceOffersOpenAndQuickLookWithSearchAliases() {
        for source in SearchSource.allCases {
            let url = source == .mail ? URL(string: "https://app.fastmail.com/mail/Inbox/abc") : file.url
            let row = SearchItem(id: "record", title: "Budget", detail: "", url: url, source: source, icon: "doc")
            let main = actions(ActionInput(row)).primary.map(\.row)
            XCTAssertEqual(main.prefix(2).map(\.title), ["Open", "Quick Look"])
            XCTAssertEqual(SearchIndex(items: main).search("preview", includeAliases: true).first?.id, "send:quick-look")
            XCTAssertEqual(SearchIndex(items: main).search("open", includeAliases: true).first?.id, "send:open")
            XCTAssertEqual(Set(main.map(\.id)).count, main.count)
        }
    }

    func testContactsCanBeFilteredThenRefinedToOneAddress() throws {
        let catalog = actions(ActionInput(file))
        XCTAssertTrue(catalog.primary.contains { $0.row.id == "send:people" })
        let index = SearchIndex(items: catalog.contacts.map(\.row))
        XCTAssertEqual(index.search("AL").first?.id, person.id)
        XCTAssertEqual(index.search("team", includeAliases: true).first?.id, person.id)
        let addresses = SendChoice.addresses(person)
        XCTAssertEqual(addresses.map(\.row.title), person.addresses)
        let draft = try XCTUnwrap(ActionInput(file).draftURL(to: person.addresses[0]))
        let parts = try XCTUnwrap(URLComponents(url: draft, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.path, person.addresses[0])
        XCTAssertEqual(parts.queryItems?.first { $0.name == "body" }?.value, "Budget.pdf\nhttps://drive.google.com/open?id=one")
        XCTAssertNil(ActionInput(file).draftURL(to: "a@example.org?bcc=someone@example.org"))
        XCTAssertNil(ActionInput(file).draftURL(to: "a@example.org,b@example.org"))
        XCTAssertNil(ActionInput(file).draftURL(to: "a@example.org\nBcc:x"))
        XCTAssertNil(DestinationPerson("contact:bad", name: "Bad", addresses: ["invalid"]))
        let filtered = DestinationPerson("contact:ada", name: "Ada", addresses: ["", "ada@test.org", "ADA@test.org", "name"])
        XCTAssertEqual(filtered?.addresses, ["ada@test.org"])
    }

    func testContactSubjectCanStartABlankDraftAndCannotBeItsOwnRecipient() throws {
        let row = SearchItem(id: person.id, title: person.name, detail: "", url: nil, source: .contacts, icon: "person")
        let input = ActionInput(row)
        let catalog = actions(input)
        XCTAssertTrue(catalog.contacts.isEmpty)
        XCTAssertFalse(catalog.primary.contains { $0.row.id == "send:people" })
        XCTAssertTrue(catalog.primary.contains { $0.row.id == "send:write" })
        XCTAssertEqual(input.defaultEventTitle, "Meeting with Ada Lovelace")
        XCTAssertNil(try XCTUnwrap(input.draftURL(to: person.addresses[1], blank: true)).query)
        XCTAssertNil(input.link)
    }

    func testUnsupportedDestinationsDisappear() {
        let catalog = actions(ActionInput(file), mail: false, plans: [])
        XCTAssertEqual(catalog.primary.map(\.row.title), ["Open", "Quick Look", "Copy link", "Share"])
        XCTAssertTrue(catalog.contacts.isEmpty)
        let reminderOnly = actions(ActionInput(file), plans: [.reminder])
        XCTAssertTrue(reminderOnly.primary.contains { $0.row.id == "send:reminder" })
        XCTAssertFalse(reminderOnly.primary.contains { $0.row.id == "send:event" })
    }

    #if canImport(EventKit)
    func testReadOnlyPlanningSourcesStayOutOfTab() {
        XCTAssertTrue(PlanningKind.canOffer(.notDetermined, writable: nil))
        XCTAssertTrue(PlanningKind.canOffer(.fullAccess, writable: true))
        XCTAssertFalse(PlanningKind.canOffer(.fullAccess, writable: false))
        for revoked in [EKAuthorizationStatus.denied, .restricted, .writeOnly] {
            XCTAssertFalse(PlanningKind.canOffer(revoked, writable: true))
        }
    }
    #endif

    func testOriginalLinkRequiresExplicitCopyAndStaysOutOfOtherActions() throws {
        let web = try XCTUnwrap(URL(string: "https://example.org/private?meeting=42"))
        let email = try XCTUnwrap(MailMessageLink.url(for: "<proofs@example.org>"))
        for source in [SearchSource.calendar, .reminders] {
            let row = SearchItem(id: "record", title: "Review", detail: "", url: web, source: source, icon: "calendar")
            for url in [web, email] {
                let input = ActionInput(row, recordURL: url)
                XCTAssertEqual(input.originalLink, url)
                XCTAssertEqual(input.text, "Review")
                XCTAssertNil(input.link)
                XCTAssertNil(input.planLink)
                let draft = try XCTUnwrap(input.draftURL(to: nil))
                XCTAssertFalse(draft.absoluteString.contains("example.org"))
                let rows = actions(input).primary.map(\.row)
                XCTAssertEqual(SearchIndex(items: rows).search("copy link", includeAliases: true).first?.id, "send:original")
            }
            for raw in ["file:///Local/Secret", "shortcuts://run-shortcut?name=Run", "message://invalid",
                        "https://user:pass@example.org", "mailto:someone@example.org"] {
                let input = ActionInput(row, recordURL: URL(string: raw))
                XCTAssertNil(input.originalLink)
                XCTAssertFalse(actions(input).primary.contains { $0.row.id == "send:original" })
            }
        }
        XCTAssertNil(ActionInput(file, recordURL: web).originalLink)
    }

    func testMetadataNeverForwardsActionURLsOrImplicitCredentials() throws {
        for value in ["file:///Local/Secret", "shortcuts://run-shortcut?name=Run", "https://name:pass@example.org"] {
            let row = SearchItem(id: "drive:test", title: "Title", detail: "", url: URL(string: value),
                                 source: .drive, icon: "doc")
            XCTAssertEqual(ActionInput(row).text, "Title")
        }
        let url = try XCTUnwrap(MailMessageLink.url(for: "<hello@example.org>"))
        let message = SearchItem(id: "mail:one", title: "Meeting", detail: "Sender",
                                 url: url, source: .mail, icon: "envelope")
        XCTAssertEqual(ActionInput(message).link, nil)
        XCTAssertEqual(ActionInput(message).planLink, nil)
    }
}
