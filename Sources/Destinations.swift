import Foundation
#if canImport(EventKit)
import EventKit
#endif

/// The subject is fixed at the first Tab. Never interpret a contact, event,
/// message body or app link as a command. Use only the visible title and an
/// explicitly supported reference. A file reference is not an attachment.
struct ActionInput: Sendable, Equatable {
    let item: SearchItem
    let title: String
    let link: URL?
    // A calendar invitation can contain a private meeting URL. Offer a
    // separate, explicit copy action. Never forward it as the record itself.
    let originalLink: URL?

    init(_ item: SearchItem, file: URL? = nil, recordURL: URL? = nil) {
        self.item = item
        title = item.title.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if [.calendar, .reminders].contains(item.source), let recordURL,
           recordURL.user == nil, recordURL.password == nil,
           recordURL.isWebLink || MailMessageLink.isValid(recordURL) {
            originalLink = recordURL
        } else {
            originalLink = nil
        }
        if item.source == .files, let file, file.isFileURL {
            link = file
        } else if let url = item.url, url.user == nil, url.password == nil,
                  [.drive, .bookmark, .safari, .mail, .apps].contains(item.source),
                  url.isWebLink || (item.source == .mail && MailMessageLink.isValid(url)) {
            link = url
        } else {
            link = nil
        }
    }

    var isFile: Bool { link?.isFileURL == true }
    var canAttach: Bool { isFile && !item.isFolder }
    var canEmail: Bool { !item.isFolder || link?.isWebLink == true }
    static let attachmentLimit = 20 * 1024 * 1024
    var text: String { link.map { title + "\n" + $0.absoluteString } ?? (isIncomingText ? item.title : title) }
    var isIncomingText: Bool { item.id.hasPrefix("incoming:") && link == nil }
    var inputLabel: String { isFile ? "title and file URL" : link == nil ? "title" : "title and link" }
    var reference: String {
        guard let link else { return isIncomingText ? item.title : title }
        return isFile ? link.path : link.absoluteString
    }

    enum Format: Sendable { case automatic, title, reference }

    func runURL(_ name: String, format: Format = .automatic) -> URL? {
        let value: String
        switch format {
        case .automatic: value = text
        case .title: value = isIncomingText ? item.title : title
        case .reference:
            guard let link else { return nil }
            value = link.absoluteString
        }
        guard !title.isEmpty, value.utf8.count <= 8192,
              let url = ApplicationSource.shortcutURL(named: name, input: value),
              url.absoluteString.utf8.count <= 16_384 else { return nil }
        return url
    }

    // Calendars and reminder lists may be shared. Never include a local
    // file path, even when the system automatically syncs a new entry.
    var planLink: URL? { isFile ? nil : link }

    var defaultEventTitle: String {
        item.source == .contacts ? "Meeting with \(title)" : title
    }

    // Restrict recipients to a single mailbox. An imported contact must
    // never add a second recipient or mailto header to a draft.
    static func validAddress(_ raw: String) -> Bool {
        guard raw.utf8.count <= 254, raw.split(separator: "@", omittingEmptySubsequences: false).count == 2,
              !raw.hasPrefix("@"), !raw.hasSuffix("@") else { return false }
        return !raw.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
                || CharacterSet(charactersIn: ",;<>?&%#:/\\\"").contains($0)
        }
    }

    func draftURL(to recipient: String?, blank: Bool = false) -> URL? {
        if let recipient, !Self.validAddress(recipient) { return nil }
        guard canEmail, !isFile else { return nil }
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = recipient ?? ""
        if !blank {
            parts.queryItems = [URLQueryItem(name: "subject", value: title),
                                URLQueryItem(name: "body", value: text)]
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url, url.absoluteString.utf8.count <= 16_384 else { return nil }
        return url
    }
}

enum PlanningKind: String, Identifiable, Sendable {
    case reminder, event

    #if canImport(EventKit)
    // Ask for access only after a choice. A completed source scan can rule out
    // read-only accounts without querying EventKit on the Tab keystroke.
    static func canOffer(_ access: EKAuthorizationStatus, writable: Bool?) -> Bool {
        access == .notDetermined || (access == .fullAccess && writable != false)
    }
    #endif

    var id: String { rawValue }
    var title: String { self == .reminder ? "New reminder" : "New event" }
    var symbol: String { self == .reminder ? "checklist" : "calendar.badge.plus" }
}

struct DestinationPerson: Sendable, Equatable {
    let id: String
    let name: String
    let addresses: [String]

    init?(_ id: String, name: String, addresses: [String]) {
        var seen = Set<String>()
        let valid = addresses.filter { ActionInput.validAddress($0) && seen.insert($0.lowercased()).inserted }
        guard !valid.isEmpty else { return nil }
        self.id = id
        self.name = name
        self.addresses = valid
    }
}

enum DestinationGroup: String, Sendable {
    case contacts, shortcuts
    var title: String { self == .contacts ? "Contacts" : "Shortcuts" }
    var icon: String { self == .contacts ? "person.2" : "square.stack.3d.up" }
}

struct SendChoice: Sendable {
    enum SubjectAction: Sendable { case open, quickLook }

    enum Action: Sendable {
        case subject(SubjectAction)
        case reference, originalLink, share, copy(to: String)
        case compose, person(DestinationPerson), address(DestinationPerson, String)
        case shortcut(String), run(String, String, ActionInput.Format), plan(PlanningKind), group(DestinationGroup), handoff
        #if !SWIFT_PACKAGE
        case application(HandoffApplication)
        #endif
    }

    let row: SearchItem
    let action: Action

    static let moveHere = makeRow("move-here", "Move here", "Review before moving the original", "folder.badge.arrow.forward")
    static let copyHere = makeRow("copy-here", "Copy here", "Copy into the current folder", "doc.on.doc")

    static func command(_ id: String, _ title: String, _ detail: String, _ icon: String, _ action: Action) -> Self {
        var row = makeRow(id, title, detail, icon)
        switch action {
        case .subject(.open): row.keywords = ["open", "launch"]
        case .subject(.quickLook): row.keywords = ["preview", "quicklook"]
        case .reference: row.keywords = title == "Copy link" ? ["clipboard", "copy URL"] : ["clipboard"]
        case .originalLink: row.keywords = ["copy link", "copy URL", "clipboard", "source"]
        case .share: row.keywords = ["share sheet", "AirDrop"]
        case .compose: row.keywords = ["compose", "mail", "send email"]
        case .person(let person): row.keywords = person.addresses
        case .plan(.event): row.keywords = ["calendar", "schedule", "meeting", "appointment"]
        case .plan(.reminder): row.keywords = ["task", "to do", "follow up", "reminders"]
        case .group(.contacts): row.keywords = ["people", "recipient"]
        case .group(.shortcuts): row.keywords = ["workflow", "automation"]
        case .handoff: row.keywords = ["handoff", "other device"]
        default: break
        }
        return Self(row: row, action: action)
    }

    // These act on the item captured by Tab, never on a destination or the
    // current search selection. A Drive web link is not a document preview.
    static func forSubject(_ input: ActionInput) -> [Self] {
        let item = input.item
        let detail: String
        switch item.source {
        case .files:
            guard input.isFile else { return [] }
            detail = item.isFolder ? "Browse this folder" : "Open in an app"
        case .bookmark, .safari, .drive:
            guard input.link?.isWebLink == true else { return [] }
            detail = input.link?.host ?? "Open link"
        case .contacts: detail = "View contact"
        case .calendar: detail = "View event"
        case .reminders: detail = "View reminder"
        case .mail: detail = item.id.hasPrefix("fastmail:") ? "View in Fastmail" : "View in Mail"
        case .apps, .shortcuts:
            guard item.url != nil else { return [] }
            if item.shortcutName != nil {
                return [.command("open", "Run Shortcut", "Run in Apple Shortcuts", "play", .subject(.open))]
            }
            guard item.source == .apps else { return [] }
            detail = "Open app or link"
        case .sample: return []
        }
        var rows: [Self] = [.command("open", "Open", detail, "arrow.up.right.square", .subject(.open))]
        if input.isFile && !item.isFolder {
            rows.append(.command("quick-look", "Quick Look", "Preview this file", "eye", .subject(.quickLook)))
        } else if item.source == .mail && item.id.hasPrefix("fastmail:") {
            rows.append(.command("quick-look", "Quick Look", "Preview message text", "eye", .subject(.quickLook)))
        }
        return rows
    }

    private static func makeRow(_ id: String, _ title: String, _ detail: String, _ icon: String) -> SearchItem {
        SearchItem(id: "send:" + id, title: title, detail: detail, url: nil, source: .files, icon: icon)
    }

    static func formats(_ input: ActionInput, for shortcut: String, id: String) -> [Self] {
        let link = input.isFile ? "File URL" : "Link"
        return [
            command("both", input.isFile ? "Title and file URL" : "Title and link", "Two lines of text", "text.alignleft",
                    .run(id, shortcut, .automatic)),
            command("title", "Title only", input.title, "textformat", .run(id, shortcut, .title)),
            command("link", link + " only", "One line of text", "link", .run(id, shortcut, .reference))
        ].filter { row in
            guard case .run(_, _, let format) = row.action else { return false }
            return (input.link != nil || format == .title) && input.runURL(shortcut, format: format) != nil
        }
    }

    static func addresses(_ person: DestinationPerson) -> [Self] {
        person.addresses.enumerated().map { index, address in
            command("address:\(index)", address, "Draft email to \(person.name)", "envelope", .address(person, address))
        }
    }

    #if !SWIFT_PACKAGE
    static func application(_ app: HandoffApplication) -> Self {
        command("app:" + app.id.absoluteString, app.name, "Open with this app", "app", .application(app))
    }
    #endif
}

/// One compatibility table for both front ends. Extensions enter through
/// plain, named Shortcuts. Group rows drill down into the very same targets
/// that are searchable directly from Tab.
struct DestinationCatalog: Sendable {
    let primary: [SendChoice]
    let contacts: [SendChoice]
    let shortcuts: [SendChoice]

    init(input: ActionInput, people: [DestinationPerson], shortcuts items: [SearchItem],
         inputs: [String: ShortcutInput] = [:], canCompose: Bool, canPlan: Set<PlanningKind>, peer: String?,
         isBatch: Bool = false) {
        let item = input.item
        let reference = input.isIncomingText ? "Copy text" : input.isFile ? "Copy path" : input.link == nil ? "Copy title" : "Copy link"
        var main: [SendChoice] = [
            .command("clipboard", reference, "Clipboard", "clipboard", .reference),
            .command("share", "Share", input.isIncomingText ? "Share text" : input.link == nil ? "Share title" : "System share options",
                     "square.and.arrow.up", .share)
        ]
        if let link = input.originalLink {
            let detail = link.isWebLink ? link.host ?? "Web page" : "Email message"
            main.append(.command("original", "Copy original link", detail, "link", .originalLink))
        }
        var recipients: [SendChoice] = []
        if canCompose && input.canEmail {
            if item.source == .contacts, let person = people.first(where: { $0.id == item.id }) {
                main.append(.command("write", "Email \(person.name)", "Start a new message", "envelope", .person(person)))
            }
            main.append(.command("compose", "Draft email", input.canAttach ? "Attach this file" : "Use \(input.inputLabel)",
                                 "envelope", .compose))
            for person in people where person.id != item.id {
                let detail = person.addresses.count > 1 ? "Choose an email address" : "Email · " + person.addresses[0]
                let row = SearchItem(id: person.id, title: person.name, detail: detail, url: nil,
                                     source: .contacts, icon: "person.crop.circle", keywords: person.addresses)
                recipients.append(SendChoice(row: row, action: .person(person)))
            }
            if !recipients.isEmpty {
                main.append(.command("people", "Contacts", "Choose an email recipient", "person.2", .group(.contacts)))
            }
        }
        contacts = recipients

        for kind in [PlanningKind.reminder, .event] where canPlan.contains(kind) {
            let detail = kind == .event ? "Choose a date and calendar" : "Choose a list and due date"
            main.append(.command(kind.rawValue, kind.title, detail, kind.symbol, .plan(kind)))
        }
        if let peer {
            main.append(.command("peer", "Continue on \(peer)", "Offer this item to your paired device",
                                 "arrow.right.square", .handoff))
        }
        var names = Set<String>()
        var runs: [SendChoice] = []
        for entry in items where entry.id != input.item.id {
            guard let name = entry.shortcutName, name.utf8.count <= 1024,
                  let policy = inputs[name], policy != .off,
                  names.insert(name.lowercased()).inserted else { continue }
            let detail: String
            let action: SendChoice.Action
            if policy == .text {
                if name.lowercased() == "1tht" {
                    guard input.link != nil, input.runURL(name) != nil else { continue }
                    main.insert(.command("1tht", name, "Send \(input.inputLabel) to 1THT",
                                         "tray.and.arrow.down", .run(entry.id, name, .automatic)), at: 2)
                    continue
                }
                guard input.runURL(name, format: .title) != nil else { continue }
                detail = input.link == nil ? "Run with title" : "Choose text for this Shortcut"
                action = .shortcut(name)
            } else {
                guard policy.accepts(input, format: .reference), input.runURL(name, format: .reference) != nil else {
                    continue
                }
                detail = policy.label
                action = .run(entry.id, name, .reference)
            }
            let row = SearchItem(id: entry.id, title: entry.title, detail: detail, url: nil,
                                 source: .shortcuts, icon: "square.stack.3d.up",
                                 keywords: entry.title == name ? nil : [name])
            runs.append(SendChoice(row: row, action: action))
        }
        shortcuts = runs
        if !runs.isEmpty {
            main.append(.command("shortcuts", "Shortcuts", "Choose a Shortcut for this item", "square.stack.3d.up",
                                 .group(.shortcuts)))
        }
        if isBatch {
            primary = main.filter {
                if case .reference = $0.action { return false }
                return true
            }
        } else {
            primary = SendChoice.forSubject(input) + main
        }
    }
}

/// Parse only a complete, explicit day and time. No detector work on ordinary
/// destination queries. Never infer a time from a number in someone's name.
enum PlanTime {
    static func parse(_ text: String, now: Date = .now, calendar: Calendar = .current) -> Date? {
        guard text.utf8.count <= 64 else { return nil }
        var parts = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count >= 2 else { return nil }
        let day = parts.removeFirst()
        let delta: Int
        switch day {
        case "today": delta = 0
        case "tomorrow": delta = 1
        default:
            let names = ["sunday","monday","tuesday","wednesday","thursday","friday","saturday"]
            guard let index = names.firstIndex(where: { $0 == day || $0.prefix(3) == day }) else { return nil }
            delta = (index + 8 - calendar.component(.weekday, from: now)) % 7
        }
        if parts.first == "at" { parts.removeFirst() }
        guard parts.count == 1 || (parts.count == 2 && ["am","pm"].contains(parts[1])) else { return nil }
        var clock = parts.joined()
        if clock == "noon" { clock = "12:00" }
        let am = clock.hasSuffix("am"), pm = clock.hasSuffix("pm")
        if am || pm { clock.removeLast(2) }
        let fields = clock.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), fields.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              fields[0].count <= 2, var hour = Int(fields[0]), hour < 24 else { return nil }
        var minute = 0
        if fields.count == 2 {
            guard fields[1].count == 2, let value = Int(fields[1]), value < 60 else { return nil }
            minute = value
        }
        if am || pm {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (pm ? 12 : 0)
        }
        func date(_ offset: Int) -> Date? {
            guard let base = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)),
                  let result = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base,
                                             matchingPolicy: .strict),
                  calendar.isDate(result, inSameDayAs: base) else { return nil }
            return result
        }
        guard let result = date(delta) else { return nil }
        if result > now { return result }
        return day == "today" ? nil : date(delta + 7)
    }
}
