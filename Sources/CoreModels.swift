import Foundation

extension URL {
    var isWebLink: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        return host?.isEmpty == false
    }
}

enum SearchSource: String, Codable, CaseIterable, Hashable, Sendable {
    case drive, files, calendar, contacts, reminders, apps, shortcuts, mail, safari, bookmark, sample

    // Cross-listed results retain their original IDs, actions and learned abbreviations.
    func includes(_ candidate: SearchSource, desktopDrive: Bool, shortcutLauncher: Bool) -> Bool {
        self == candidate || (self == .files && candidate == .drive) ||
            (self == .drive && candidate == .files && desktopDrive) ||
            (self == .shortcuts && candidate == .apps && shortcutLauncher)
    }

    var title: String {
        switch self {
        case .drive: "Google Drive"
        case .files: "Files"
        case .calendar: "Calendar"
        case .contacts: "Contacts"
        case .reminders: "Reminders"
        case .apps: "Apps"
        case .shortcuts: "Shortcuts"
        case .mail: "Mail"
        case .safari: "Safari History"
        case .bookmark: "Bookmarks"
        case .sample: "Demo"
        }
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
    var desktopDrive: Bool? = nil
    var mailRowID: Int64? = nil
    var mailMessageURL: URL? = nil

    var isFolder: Bool { icon == "folder" }

    static func folderOrder(_ left: Self, _ right: Self) -> Bool {
        if left.isFolder != right.isFolder { return left.isFolder }
        let order = left.title.localizedStandardCompare(right.title)
        return order == .orderedSame ? left.id < right.id : order == .orderedAscending
    }

    // A custom app launcher can have a display name unrelated to its target.
    // Only plain named runs belong in Shortcuts. Links with input, callbacks,
    // or another action remain ordinary launch links under Apps.
    var shortcutName: String? {
        guard source == .shortcuts || (source == .apps && id.hasPrefix("app:link:")),
              let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "shortcuts", parts.host?.lowercased() == "run-shortcut",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty, parts.fragment == nil,
              let fields = parts.queryItems, fields.count == 1, fields[0].name == "name",
              let name = fields[0].value, !name.isEmpty,
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        return name
    }
}

private struct WebDestinationKey: Hashable {
    let url: URL
    let title: String
}

extension Array where Element == SearchItem {
    // A late duplicate can outrank an arrow-selected row. Reserve its link
    // only while the selection is still present in the current, eligible rows.
    func uniqueLinks(retaining id: String?, by link: (SearchItem) -> URL?) -> [SearchItem] {
        var seen = Set<URL>()
        if let id, let selected = first(where: { $0.id == id }), let url = link(selected) {
            seen.insert(url)
        }
        return filter { row in
            guard row.id != id, let url = link(row) else { return true }
            return seen.insert(url).inserted
        }
    }

    // Only coalesce equivalent actions in All. A Drive folder can be browsed,
    // and a named launcher is meaningful even if it opens a shared page.
    func uniqueWebDestinations(retaining id: String? = nil) -> [SearchItem] {
        func key(_ row: SearchItem) -> WebDestinationKey? {
            guard !row.isFolder, row.source == .drive || row.source == .bookmark ||
                    row.source == .safari || row.source == .apps,
                  let url = row.url, url.isWebLink, url.user == nil, url.password == nil else { return nil }
            return WebDestinationKey(url: url, title: row.title.lowercased())
        }
        var seen = Set<WebDestinationKey>()
        if let id, let target = first(where: { $0.id == id }), let value = key(target) { seen.insert(value) }
        return filter { row in
            guard row.id != id, let value = key(row) else { return true }
            return seen.insert(value).inserted
        }
    }

    func uniqueMessages(retaining id: String? = nil) -> [SearchItem] {
        uniqueLinks(retaining: id) { row in
            row.source == .mail ? (row.mailMessageURL ?? row.url) : nil
        }
    }
}

/// Spotlight supplies candidates. A file is eligible only when its actual
/// last path component matches, even for a query made in Full Text mode.
struct SpotlightFilenameQuery: Sendable {
    let terms: [String]
    private let folded: [String]
    private let initials: String?

    init(_ terms: [String]) {
        self.terms = terms
        folded = terms.map(Self.fold)
        initials = Self.initials(in: terms).map(Self.fold)
    }

    static func initials(in terms: [String]) -> String? {
        guard terms.count == 1, let key = terms.first, (2...4).contains(key.count),
              key.allSatisfy(\.isLetter) else { return nil }
        return key
    }

    func matches(_ url: URL) -> Bool {
        guard url.isFileURL, !terms.isEmpty else { return false }
        let name = Self.fold(url.lastPathComponent)
        if folded.allSatisfy({ !$0.isEmpty && name.contains($0) }) { return true }
        guard let initials else { return false }
        let words = name.split { $0 == " " || $0 == "-" || $0 == "_" }
        return words.lazy.compactMap(\.first).starts(with: initials)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }
}
