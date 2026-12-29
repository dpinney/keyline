import Foundation
#if canImport(EventKit)
import EventKit
#endif
import XCTest
@testable import KeylineCore

final class DestinationTests: XCTestCase {
    private let file = SearchItem(id: "pin:A", title: "Budget.pdf", detail: "Documents",
                                  url: nil, source: .files, icon: "doc")
    private let person = DestinationPerson("contact:ada", name: "Ada Lovelace",
                                           addresses: ["ada+notes@example.org", "team@example.org"])!

    private func actions(_ input: ActionInput, mail: Bool = true, plans: Set<PlanningKind> = [.event, .reminder],
                         peer: String? = nil, shortcuts: [SearchItem] = []) -> DestinationCatalog {
        let capture = SearchItem(id: "shortcut:inbox", title: "1THT", detail: "",
                                 url: ApplicationSource.shortcutURL(named: "1THT"), source: .shortcuts, icon: "square")
        return DestinationCatalog(input: input, people: [person], shortcuts: shortcuts + [capture],
                                  inputs: ["1THT": .text, "Save + Share": .text], canCompose: mail,
                                  canPlan: plans, peer: peer)
    }

    func testFastmailOffersOpenAndExplicitQuickLook() {
        let row = SearchItem(id: "fastmail:account:M1", title: "Note", detail: "",
                             url: URL(string: "https://app.fastmail.com/mail/show/M1"), source: .mail, icon: "envelope")
        XCTAssertEqual(actions(ActionInput(row)).primary.prefix(2).map(\.row.id), ["send:open", "send:quick-look"])
    }

    func testOpenAndQuickLookTargetOneResolvedDocumentOnly() throws {
        let input = ActionInput(file, file: URL(fileURLWithPath: "/tmp/Budget.pdf"))
        let primary = actions(input).primary
        XCTAssertEqual(primary.prefix(2).map(\.row.title), ["Open", "Quick Look"])
        let index = SearchIndex(items: primary.map(\.row))
        for query in ["quick look", "ql", "preview", "quicklook"] {
            XCTAssertEqual(index.search(query, includeAliases: true).first?.id, "send:quick-look", query)
        }
        XCTAssertEqual(index.search("open").first?.id, "send:open")
        for choice in primary.prefix(2) {
            XCTAssertNil(choice.action.suggestedID(rowID: choice.row.id, originID: file.id))
        }
        let batch = DestinationCatalog(input: input, people: [], shortcuts: [], canCompose: true,
                                       canPlan: [], peer: nil, isBatch: true)
        XCTAssertEqual(batch.primary.map(\.row.id), ["send:share", "send:compose"])
        XCTAssertTrue(SendChoice.forSubject(ActionInput(file)).isEmpty)
    }

    func testLinksOpenWithoutPretendingToBeFilesAndTextCannotLaunch() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/report"))
        for source in [SearchSource.bookmark, .drive, .safari] {
            let link = SearchItem(id: "url", title: "Report", detail: "", url: url, source: source, icon: "link")
            XCTAssertEqual(SendChoice.forSubject(ActionInput(link)).map(\.row.title), ["Open"])
        }
        for url in [nil, URL(string: "shortcuts://run-shortcut?name=Test"), URL(string: "file:///test")] {
            let incoming = SearchItem(id: "incoming:a", title: "Shared text", detail: "", url: url,
                                      source: .bookmark, icon: "text.quote")
            XCTAssertTrue(SendChoice.forSubject(ActionInput(incoming)).isEmpty)
        }
    }

    func testFileRecipientsCanBeFoundByInitialsAndRefinedWithoutPickingAnAddress() throws {
        let input = ActionInput(file, file: URL(fileURLWithPath: "/tmp/Budget.pdf"))
        let choices = actions(input)
        let rows = (choices.primary + choices.contacts).map(\.row)
        let index = SearchIndex(items: rows)
        XCTAssertTrue(input.canAttach)
        XCTAssertNil(input.planLink)
        XCTAssertEqual(index.search("al").first?.id, person.id)
        XCTAssertEqual(index.search("1tht").first?.id, "send:1tht")
        XCTAssertEqual(index.search("copy path").first?.id, "send:clipboard")
        XCTAssertEqual(index.search("nr").first?.title, "New reminder")
        for (query, id) in [("meeting", "send:event"), ("calendar", "send:event"), ("to-do", "send:reminder"),
                            ("task", "send:reminder"), ("compose", "send:compose"), ("people", "send:people"),
                            ("team@example.org", person.id)] {
            XCTAssertEqual(index.search(query, includeAliases: true).first?.id, id, query)
        }
        XCTAssertTrue(index.search("team@example.org").isEmpty)
        XCTAssertNil(input.draftURL(to: person.addresses[0]))
        let addresses = SendChoice.addresses(person)
        XCTAssertEqual(addresses.count, 2)
        let team = try XCTUnwrap(SearchIndex(items: addresses.map(\.row)).search("team").first)
        XCTAssertEqual(team.title, "team@example.org")
        XCTAssertFalse(actions(input, mail: false).primary.contains { $0.row.id == "send:compose" })
        XCTAssertTrue(actions(input, mail: false).contacts.isEmpty)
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

    func testCompatibilityOmitsEmptyGroupsDeniedPlansUnpairedTargetsAndFoldersAsAttachments() {
        let folder = SearchItem(id: "file:A:", title: "Archive", detail: "", url: nil,
                                source: .files, icon: "folder")
        let menu = actions(ActionInput(folder, file: URL(fileURLWithPath: "/tmp/Archive")), plans: [])
        XCTAssertEqual(menu.primary.map(\.row.id), ["send:open", "send:clipboard", "send:share", "send:1tht"])
        XCTAssertTrue(menu.contacts.isEmpty)
        XCTAssertTrue(menu.shortcuts.isEmpty)
        let mail = SearchItem(id: "mail:A", title: "Agenda", detail: "Private sender",
                              url: nil, source: .mail, icon: "envelope", keywords: ["private notes"])
        let text = ActionInput(mail)
        XCTAssertEqual(text.text, "Agenda")
        XCTAssertEqual(actions(text).primary.prefix(2).map(\.row.title), ["Open", "Copy title"])
        XCTAssertTrue(actions(text, peer: "Mac").primary.contains { $0.row.title == "Continue on Mac" })
        XCTAssertFalse(actions(text, plans: [.reminder]).primary.contains { $0.row.title == "New event" })
    }

    func testDriveFolderCanBeEmailedAsALinkButLocalFoldersCannotBeAttached() throws {
        let folder = SearchItem(id: "drive:folder", title: "Invoices", detail: "",
                                url: URL(string: "https://drive.google.com/drive/folders/example"),
                                source: .drive, icon: "folder")
        let input = ActionInput(folder)
        XCTAssertTrue(input.canEmail)
        XCTAssertFalse(input.canAttach)
        XCTAssertNotNil(input.draftURL(to: "finance@example.org"))
        XCTAssertEqual(actions(input).contacts.map(\.row.id), [person.id])
        let root = SearchItem(id: "file:A:", title: "Invoices", detail: "", url: nil, source: .files, icon: "folder")
        let local = ActionInput(root, file: URL(fileURLWithPath: "/tmp/Invoices"))
        XCTAssertFalse(local.canEmail)
        XCTAssertFalse(local.canAttach)
        XCTAssertNil(local.draftURL(to: nil))
        XCTAssertTrue(actions(local).contacts.isEmpty)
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

    func testOnlyCompatibleShortcutsFromTheCurrentLibraryAppear() throws {
        let names = ["Email Review", "Read Site", "Convert File", "Launch Only", "1THT"]
        var catalog = ShortcutCatalog()
        let entries = names.map { ShortcutCatalog.Entry(id: UUID(), name: $0) }
        catalog.replaceLibrary(with: entries)
        let items = catalog.items
        XCTAssertEqual(catalog.input(for: names[3]), .off)
        try catalog.setInput(.text, for: names[0])
        try catalog.setInput(.web, for: names[1])
        try catalog.setInput(.file, for: names[2])
        let suite = "KeylineTest-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try catalog.saveSettings(to: defaults)
        var restored = ShortcutCatalog.liveSettings(from: defaults)
        XCTAssertTrue(restored.items.isEmpty)
        restored.replaceLibrary(with: entries)
        XCTAssertEqual(restored.input(for: "Convert File"), .file)
        let rules = Dictionary(uniqueKeysWithValues: names.map { ($0, restored.input(for: $0)) })
        let web = SearchItem(id: "drive:folder", title: "Board", detail: "", url: URL(string: "https://example.org"),
                             source: .drive, icon: "doc")
        func choices(_ input: ActionInput) -> [String] {
            DestinationCatalog(input: input, people: [], shortcuts: items, inputs: rules,
                               canCompose: false, canPlan: [], peer: nil).shortcuts.map(\.row.title)
        }
        let local = ActionInput(file, file: URL(fileURLWithPath: "/tmp/A.pdf"))
        XCTAssertEqual(choices(local), ["Convert File", "Email Review"])
        XCTAssertEqual(choices(ActionInput(web)), ["Email Review", "Read Site"])
        XCTAssertEqual(choices(ActionInput(file)), ["Email Review"])
        XCTAssertFalse(ShortcutInput.web.accepts(local, format: .reference))
        XCTAssertFalse(ShortcutInput.file.accepts(local, format: .automatic))
        let unknown = DestinationCatalog(input: local, people: [], shortcuts: items,
                                         canCompose: false, canPlan: [], peer: nil)
        XCTAssertTrue(unknown.shortcuts.isEmpty)
        XCTAssertFalse(unknown.primary.contains { $0.row.id == "send:1tht" })
        restored.replaceLibrary(with: entries.filter { $0.name != "Convert File" })
        XCTAssertFalse(restored.items.contains { $0.title == "Convert File" })
        XCTAssertThrowsError(try restored.setInput(.text, for: "Convert File"))
    }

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
                XCTAssertFalse(ShortcutInput.web.accepts(input, format: .reference))
                let draft = try XCTUnwrap(input.draftURL(to: nil))
                XCTAssertFalse(draft.absoluteString.contains("example.org"))
                let rows = actions(input).primary.map(\.row)
                XCTAssertEqual(SearchIndex(items: rows).search("copy link", includeAliases: true).first?.id, "send:original")
                XCTAssertFalse(rows.contains { $0.id == "send:1tht" })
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
            let row = SearchItem(id: "bookmark:test", title: "Title", detail: "", url: URL(string: value),
                                 source: .bookmark, icon: "bookmark")
            XCTAssertEqual(ActionInput(row).text, "Title")
        }
        let url = try XCTUnwrap(MailMessageLink.url(for: "<hello@example.org>"))
        let message = SearchItem(id: "mail:one", title: "Meeting", detail: "Sender",
                                 url: url, source: .mail, icon: "envelope")
        XCTAssertEqual(ActionInput(message).link, url)
        XCTAssertEqual(ActionInput(message).planLink, url)
    }
}
