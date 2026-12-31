import Foundation
#if canImport(EventKit)
import EventKit
#endif

/// Capture only the selected title and a shareable cloud link. A meeting
/// URL belongs to the event and must never become an implicit share target.
struct ActionInput: Sendable, Equatable {
    let item: SearchItem
    let title: String
    let link: URL?
    // A calendar invitation can contain a private meeting URL. Offer a
    // separate, explicit copy action. Never forward it as the record itself.
    let originalLink: URL?

    init(_ item: SearchItem, recordURL: URL? = nil) {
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
        if item.source == .drive || item.source == .mail,
           let url = item.url, url.scheme?.lowercased() == "https",
           url.isWebLink, url.user == nil, url.password == nil {
            link = url
        } else {
            link = nil
        }
    }

    var text: String { link.map { title + "\n" + $0.absoluteString } ?? title }
    var reference: String { link?.absoluteString ?? title }
    var inputLabel: String { link == nil ? "title" : "title and link" }
    var planLink: URL? { link }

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

struct SendChoice: Sendable {
    enum SubjectAction: Sendable { case open, quickLook }

    enum Action: Sendable {
        case subject(SubjectAction)
        case reference, originalLink, share
        case compose, contacts, person(DestinationPerson), address(DestinationPerson, String)
        case plan(PlanningKind)
    }

    let row: SearchItem
    let action: Action

    static func command(_ id: String, _ title: String, _ detail: String, _ icon: String, _ action: Action,
                        source: SearchSource) -> Self {
        var row = SearchItem(id: "send:" + id, title: title, detail: detail, url: nil, source: source, icon: icon)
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
        case .contacts: row.keywords = ["people", "recipient"]
        case .address: break
        }
        return Self(row: row, action: action)
    }

    static func forSubject(_ input: ActionInput) -> [Self] {
        let item = input.item
        let detail: String
        let preview: String
        switch item.source {
        case .drive:
            guard input.link != nil else { return [] }
            detail = "Open in Google Drive"
            preview = "Preview file information"
        case .mail:
            guard input.link != nil else { return [] }
            detail = "Open in Fastmail"
            preview = "Preview message text"
        case .contacts:
            detail = "View contact"
            preview = "Preview contact details"
        case .calendar:
            detail = "View event"
            preview = "Preview event details"
        case .clipboard, .snippets:
            detail = "Copy item"
            preview = "Preview item"
        case .reminders:
            detail = "View reminder"
            preview = "Preview reminder details"
        }
        return [
            .command("open", "Open", detail, "arrow.up.right.square", .subject(.open), source: item.source),
            .command("quick-look", "Quick Look", preview, "eye", .subject(.quickLook), source: item.source)
        ]
    }

    static func addresses(_ person: DestinationPerson) -> [Self] {
        person.addresses.enumerated().map { index, address in
            command("address:\(index)", address, "Draft email to \(person.name)", "envelope", .address(person, address), source: .contacts)
        }
    }
}

/// The same actions and address picker on Mac and iPhone. A command always
/// describes the original item, even if search results change while typing.
struct DestinationCatalog: Sendable {
    let primary: [SendChoice]
    let contacts: [SendChoice]

    init(input: ActionInput, people: [DestinationPerson], canCompose: Bool, canPlan: Set<PlanningKind>) {
        let item = input.item
        func command(_ id: String, _ title: String, _ detail: String, _ icon: String, _ action: SendChoice.Action) -> SendChoice {
            .command(id, title, detail, icon, action, source: item.source)
        }
        var main = SendChoice.forSubject(input)
        main.append(command("clipboard", input.link == nil ? "Copy title" : "Copy link",
                            "Clipboard", "clipboard", .reference))
        main.append(command("share", "Share", input.link == nil ? "Share title" : "Share link",
                            "square.and.arrow.up", .share))
        if let link = input.originalLink {
            let detail = link.isWebLink ? link.host ?? "Web page" : "Email message"
            main.append(command("original", "Copy original link", detail, "link", .originalLink))
        }
        var recipients: [SendChoice] = []
        if canCompose {
            if item.source == .contacts, let person = people.first(where: { $0.id == item.id }) {
                main.append(command("write", "Email \(person.name)", "Start a new message", "envelope", .person(person)))
            }
            main.append(command("compose", "Draft email", "Use \(input.inputLabel)",
                                 "envelope", .compose))
            for person in people where person.id != item.id {
                let detail = person.addresses.count > 1 ? "Choose an email address" : "Email · " + person.addresses[0]
                let row = SearchItem(id: person.id, title: person.name, detail: detail, url: nil,
                                     source: .contacts, icon: "person.crop.circle", keywords: person.addresses)
                recipients.append(SendChoice(row: row, action: .person(person)))
            }
            if !recipients.isEmpty {
                main.append(command("people", "Contacts", "Choose an email recipient", "person.2", .contacts))
            }
        }
        contacts = recipients

        for kind in [PlanningKind.reminder, .event] where canPlan.contains(kind) {
            let detail = kind == .event ? "Choose a date and calendar" : "Choose a list and due date"
            main.append(command(kind.rawValue, kind.title, detail, kind.symbol, .plan(kind)))
        }
        primary = main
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

        // A clock change can put the same wall time ahead of us again today.
        // Use the actual offset change, including half-hour transitions.
        if delta == 0, let end = calendar.dateInterval(of: .day, for: now)?.end {
            let zone = calendar.timeZone
            let laterOffset = zone.secondsFromGMT(for: end)
            let shift = zone.secondsFromGMT(for: result) - laterOffset
            let repeated = result.addingTimeInterval(TimeInterval(shift))
            if repeated > now, repeated < end, zone.secondsFromGMT(for: repeated) == laterOffset {
                return repeated
            }
        }
        return day == "today" ? nil : date(delta + 7)
    }
}
