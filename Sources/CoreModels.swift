import Foundation

extension URL {
    var isWebLink: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        return host?.isEmpty == false
    }
}

enum SearchSource: String, Codable, CaseIterable, Hashable, Sendable {
    // Preserve the stored Drive and Fastmail scopes across upgrades.
    case drive, mail, calendar, contacts, reminders, clipboard, snippets

    static let accounts: [Self] = [.drive, .mail, .calendar, .contacts, .reminders]
    var isLibrary: Bool { self == .clipboard || self == .snippets }

    var title: String {
        switch self {
        case .drive: "Google Drive"
        case .mail: "Fastmail"
        case .calendar: "Calendar"
        case .contacts: "Contacts"
        case .reminders: "Reminders"
        case .clipboard: "Clipboard"
        case .snippets: "Snippets"
        }
    }

    var icon: String {
        switch self {
        case .drive: "externaldrive"
        case .mail: "envelope"
        case .calendar: "calendar"
        case .contacts: "person.crop.circle"
        case .reminders: "checklist"
        case .clipboard: "list.clipboard"
        case .snippets: "text.book.closed"
        }
    }

    private var recordPrefix: String {
        switch self {
        case .drive: "drive:"
        case .mail: "fastmail:"
        case .calendar: "calendar:"
        case .contacts: "contact:"
        case .reminders: "reminder:"
        case .clipboard: "clipboard:"
        case .snippets: "snippet:"
        }
    }

    func owns(_ id: String) -> Bool { id.hasPrefix(recordPrefix) }
    static func recognizes(_ id: String) -> Bool { allCases.contains { $0.owns(id) } }
}

enum OnlineAccount: String, CaseIterable, Sendable {
    case drive, fastmail
}

/// One local opt-in per provider, bound to its opaque account identifier.
struct OnlineSearchPermissions: Equatable {
    // The old switch only covered missing titles. Never broaden a saved
    // permission to send additional searches without an explicit opt-in.
    private static let key = "searchAll.onlineAccounts.v2"
    private var owners: [String: String]

    init(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: "searchAll.onlineAccounts")
        let saved = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        owners = saved.filter { OnlineAccount(rawValue: $0.key) != nil && !$0.value.isEmpty }
        if saved.count != owners.count {
            if owners.isEmpty { defaults.removeObject(forKey: Self.key) }
            else { defaults.set(owners, forKey: Self.key) }
        }
    }

    func allows(_ provider: OnlineAccount, owner: String?) -> Bool {
        guard let owner, !owner.isEmpty else { return false }
        return owners[provider.rawValue] == owner
    }

    mutating func set(_ provider: OnlineAccount, owner: String?, defaults: UserDefaults = .standard) {
        let value = owner.flatMap { $0.isEmpty ? nil : $0 }
        guard owners[provider.rawValue] != value else { return }
        owners[provider.rawValue] = value
        if owners.isEmpty { defaults.removeObject(forKey: Self.key) }
        else { defaults.set(owners, forKey: Self.key) }
    }
}

/// Local searches and explicit provider requests can include joiners inside a
/// word or emoji. Saved permissions still exclude all controls and joiners.
enum SearchInput {
    private static func isJoiner(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\u{200C}" || scalar == "\u{200D}"
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        // Check Foundation's original set directly, including non-BMP scalars.
        CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) || isJoiner(scalar)
    }

    private static func isBoundary(_ scalar: Unicode.Scalar) -> Bool {
        isControl(scalar) || scalar.properties.isWhitespace
    }

    static func allowsExplicitText(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        for index in scalars.indices where isControl(scalars[index]) {
            let next = scalars.index(after: index)
            guard isJoiner(scalars[index]), index != scalars.startIndex, next != scalars.endIndex,
                  !isBoundary(scalars[scalars.index(before: index)]),
                  !isBoundary(scalars[next]) else { return false }
        }
        return true
    }
}

/// Search the selected account or those explicitly enabled in All. A local
/// match says nothing about newer files or other messages with that subject.
struct OnlineLookup: Equatable {
    let drive: Bool
    let fastmail: Bool

    init(source: SearchSource?, fullText: Bool, query: String, automatic: Set<OnlineAccount> = []) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = text.count >= 2 && text.utf8.count <= 512 &&
            !query.unicodeScalars.contains(where: SearchInput.isControl)
        let all = source == nil
        let enabled = all && valid ? automatic : []
        drive = source == .drive || (all && fullText) || enabled.contains(.drive)
        fastmail = source == .mail || (all && fullText) || enabled.contains(.fastmail)
    }
}

struct SearchItem: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let url: URL?
    let source: SearchSource
    let icon: String
    var keywords: [String]? = nil
    var mailMessageURL: URL? = nil

    var isFolder: Bool { icon == "folder" }

    static func folderOrder(_ left: Self, _ right: Self) -> Bool {
        if left.isFolder != right.isFolder { return left.isFolder }
        let order = left.title.localizedStandardCompare(right.title)
        return order == .orderedSame ? left.id < right.id : order == .orderedAscending
    }
}

private struct WebDestinationKey: Hashable {
    let url: URL
    let title: String
}

extension Array where Element == SearchItem {
    // Reserve the selected destination before a late duplicate can outrank it.
    func removingDuplicates<Key: Hashable>(retaining id: String?, by key: (SearchItem) -> Key?) -> [SearchItem] {
        guard count > 1 else { return self }
        var seen = Set<Key>()
        if let id, let selected = first(where: { $0.id == id }), let value = key(selected) {
            seen.insert(value)
        }
        return filter { row in
            guard row.id != id, let value = key(row) else { return true }
            return seen.insert(value).inserted
        }
    }

    // Drive shortcuts can resolve to the same web page. Folders still have their own children.
    func uniqueWebDestinations(retaining id: String? = nil) -> [SearchItem] {
        guard contains(where: { $0.url != nil }) else { return self }
        return removingDuplicates(retaining: id) { row -> WebDestinationKey? in
            guard !row.isFolder, row.source == .drive,
                  let url = row.url, url.isWebLink, url.user == nil, url.password == nil else { return nil }
            return WebDestinationKey(url: url, title: row.title.lowercased())
        }
    }

    // A refresh can bring in another copy of an older message. Preserve
    // the selected provider ID when combining the ranked and paged rows.
    func appendingMessages(_ page: [SearchItem], retaining id: String?) -> [SearchItem] {
        let visible = Set(map(\.id))
        return (self + page.filter { !visible.contains($0.id) }).uniqueMessages(retaining: id)
    }

    func uniqueMessages(retaining id: String? = nil) -> [SearchItem] {
        guard contains(where: { $0.source == .mail }) else { return self }
        return removingDuplicates(retaining: id) { row in
            row.source == .mail ? (row.mailMessageURL ?? row.url) : nil
        }
    }
}

/// Trusted message identifiers are only used to collapse duplicates and to
/// copy a link explicitly attached to an Apple calendar record or reminder.
enum MailMessageLink {
    private static let prefix = "message://"
    private static let identifierPattern = #"\A<[A-Za-z0-9_+=-]+(?:\.[A-Za-z0-9_+=-]+)*@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*>\z"#
    private static let urlCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._")

    static func url(for messageID: String) -> URL? {
        guard isIdentifier(messageID), let encoded = messageID.addingPercentEncoding(withAllowedCharacters: urlCharacters)
        else { return nil }
        return URL(string: prefix + encoded)
    }

    static func isValid(_ url: URL) -> Bool {
        let raw = url.absoluteString
        guard raw.prefix(prefix.count).lowercased() == prefix else { return false }
        let encoded = raw.dropFirst(prefix.count)
        guard !encoded.contains(where: { "/?#".contains($0) }),
              let decoded = String(encoded).removingPercentEncoding
        else { return false }
        return isIdentifier(decoded)
    }

    private static func isIdentifier(_ identifier: String) -> Bool {
        identifier.utf8.count <= 512 && identifier.range(of: identifierPattern, options: .regularExpression) != nil
    }
}
