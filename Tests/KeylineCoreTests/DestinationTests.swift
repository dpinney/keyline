import Foundation
import XCTest
@testable import KeylineCore

final class DestinationTests: XCTestCase {
    private let file = SearchItem(id: "pin:A", title: "Budget.pdf", detail: "Documents",
                                  url: nil, source: .files, icon: "doc")
    private let person = DestinationPerson("contact:ada", name: "Ada Lovelace",
                                           addresses: ["ada+notes@example.org", "team@example.org"])!

    private func actions(_ input: ActionInput, mail: Bool = true, plans: Set<PlanningKind> = [.event, .reminder],
                         peer: String? = nil, shortcuts: [SearchItem] = []) -> DestinationCatalog {
        DestinationCatalog(input: input, people: [person], shortcuts: shortcuts, canCompose: mail,
                           canPlan: plans, peer: peer)
    }

    func testFileRecipientsCanBeFoundByInitialsAndRefinedWithoutPickingAnAddress() throws {
        let input = ActionInput(file, file: URL(fileURLWithPath: "/tmp/Budget.pdf"))
        let choices = actions(input)
        let rows = (choices.primary + choices.contacts).map(\.row)
        let index = SearchIndex(items: rows)
        XCTAssertTrue(input.canAttach)
        XCTAssertEqual(index.search("al").first?.id, person.id)
        XCTAssertEqual(index.search("1tht").first?.id, "send:1tht")
        XCTAssertEqual(index.search("copy path").first?.id, "send:clipboard")
        XCTAssertEqual(index.search("nr").first?.title, "New reminder")
        XCTAssertNil(input.draftURL(to: person.addresses[0]))
        let addresses = SendChoice.addresses(person)
        XCTAssertEqual(addresses.count, 2)
        let team = try XCTUnwrap(SearchIndex(items: addresses.map(\.row)).search("team").first)
        XCTAssertEqual(team.title, "team@example.org")
        XCTAssertFalse(actions(input, mail: false).primary.contains { $0.row.id == "send:compose" })
        XCTAssertTrue(actions(input, mail: false).contacts.isEmpty)
    }

    func testCompatibilityOmitsEmptyGroupsDeniedPlansUnpairedTargetsAndFoldersAsAttachments() {
        let folder = SearchItem(id: "file:A:", title: "Archive", detail: "", url: nil,
                                source: .files, icon: "folder")
        let menu = actions(ActionInput(folder, file: URL(fileURLWithPath: "/tmp/Archive")), plans: [])
        XCTAssertEqual(menu.primary.map(\.row.id), ["send:clipboard", "send:share", "send:1tht"])
        XCTAssertTrue(menu.contacts.isEmpty)
        XCTAssertTrue(menu.shortcuts.isEmpty)
        let mail = SearchItem(id: "mail:A", title: "Agenda", detail: "Private sender",
                              url: nil, source: .mail, icon: "envelope", keywords: ["private notes"])
        let text = ActionInput(mail)
        XCTAssertEqual(text.text, "Agenda")
        XCTAssertEqual(actions(text).primary[0].row.title, "Copy title")
        XCTAssertTrue(actions(text, peer: "Mac").primary.contains { $0.row.title == "Continue on Mac" })
        XCTAssertFalse(actions(text, plans: [.reminder]).primary.contains { $0.row.title == "New event" })
    }

    func testContactIsTheSubjectOrAnObjectButNeverAnImplicitRecipient() throws {
        let record = SearchItem(id: person.id, title: person.name, detail: person.addresses[0], url: nil,
                                source: .contacts, icon: "person", keywords: person.addresses)
        let input = ActionInput(record)
        XCTAssertEqual(input.defaultEventTitle, "Meeting with Ada Lovelace")
        XCTAssertEqual(input.text, "Ada Lovelace")
        XCTAssertTrue(actions(input).contacts.isEmpty)
        XCTAssertTrue(actions(input).primary.contains { $0.row.title == "Email Ada Lovelace" })
        let draft = try XCTUnwrap(input.draftURL(to: nil))
        XCTAssertFalse(draft.absoluteString.contains("example.org"))
        let addressed = try XCTUnwrap(input.draftURL(to: person.addresses[0], blank: true))
        XCTAssertEqual(addressed.absoluteString, "mailto:ada+notes@example.org")
        XCTAssertNil(input.draftURL(to: "a@example.org?bcc=bad@example.org"))
        XCTAssertNil(input.draftURL(to: "a@example.org\r\nbcc:"))
        XCTAssertNil(DestinationPerson("id", name: "Bad", addresses: ["a@example.org,b@example.org"]))
        XCTAssertEqual(DestinationPerson("id", name: "Good", addresses: ["a@x", "A@x"])?.addresses, ["a@x"])
    }

    func testShortcutDestinationsAllowOnlyNamedRunsAndText() throws {
        let address = try XCTUnwrap(URL(string: "https://example.org/q?a=1&b=2"))
        let document = SearchItem(id: "drive:d", title: "Q+A\nScope", detail: "", url: address,
                                  source: .drive, icon: "doc")
        let input = ActionInput(document)
        let shortcut = SearchItem(id: "shortcut:one", title: "Save + Share", detail: "",
                                  url: ApplicationSource.shortcutURL(named: "Save + Share"), source: .shortcuts, icon: "square")
        let other = SearchItem(id: "shortcut:two", title: "Pre-filled", detail: "",
                               url: ApplicationSource.shortcutURL(named: "Save", input: "other"), source: .shortcuts, icon: "square")
        let menu = actions(input, shortcuts: [shortcut, shortcut, other])
        XCTAssertEqual(menu.shortcuts.map(\.row.id), [shortcut.id])
        XCTAssertNil(menu.shortcuts.first?.row.url)
        XCTAssertTrue(actions(ActionInput(shortcut), shortcuts: [shortcut]).shortcuts.isEmpty)
        let url = try XCTUnwrap(input.runURL(shortcut.title))
        let fields = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(fields.map(\.name), ["name", "input", "text"])
        XCTAssertEqual(fields.compactMap(\.value), ["Save + Share", "text", "Q+A Scope\nhttps://example.org/q?a=1&b=2"])
        XCTAssertNil(input.runURL("Line\nBreak"))
        XCTAssertNil(ActionInput(shortcut).link)
    }

    func testShortcutCanReceiveOnlyTheExplicitlyChosenField() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/?a=b+c&z=%20"))
        let link = SearchItem(id: "drive:f", title: "Report", detail: "Private",
                              url: url, source: .drive, icon: "doc")
        let input = ActionInput(link)
        let formats = SendChoice.formats(input, for: "Review", id: "shortcut:x")
        XCTAssertEqual(formats.map(\.row.id), ["send:both", "send:title", "send:link"])
        for (format, value) in [(ActionInput.Format.automatic, input.text), (.title, "Report"),
                                (.reference, url.absoluteString)] {
            let run = try XCTUnwrap(input.runURL("Review", format: format))
            let fields = try XCTUnwrap(URLComponents(url: run, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(fields.last?.value, value)
        }
        let plain = ActionInput(file)
        XCTAssertNil(plain.runURL("Review", format: .reference))
        XCTAssertEqual(SendChoice.formats(plain, for: "Review", id: "shortcut:x").map(\.row.id), ["send:title"])
        XCTAssertFalse(actions(plain).primary.contains { $0.row.id == "send:1tht" })
    }

    func testMetadataNeverForwardsActionURLsOrImplicitCredentials() throws {
        for value in ["file:///Local/Secret", "shortcuts://run-shortcut?name=Run", "https://name:pass@example.org"] {
            let row = SearchItem(id: "bookmark:test", title: "Title", detail: "", url: URL(string: value),
                                 source: .bookmark, icon: "bookmark")
            XCTAssertEqual(ActionInput(row).text, "Title")
        }
        let url = try XCTUnwrap(MailMessageLink.url(for: "<hello@example.org>"))
        let message = SearchItem(id: "mail:one", title: "Meeting", detail: "Sender",
                                 url: url, source: .mail, icon: "envelope")
        XCTAssertEqual(ActionInput(message).link, url)
    }
}
