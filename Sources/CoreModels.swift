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
        case .apps: "Apps & Links"
        case .shortcuts: "Apple Shortcuts"
        case .mail: "Mail"
        case .safari: "Safari History"
        case .bookmark: "Safari Bookmarks"
        case .sample: "Demo"
        }
    }
}

/// A title search in All or Files stays on the device. Selecting a provider
/// narrows the query before Keyline sends it to that provider.
struct OnlineLookup: Equatable {
    let drive: Bool
    let mail: Bool

    init(source: SearchSource?, fullText: Bool, query: String, incompleteDrive: Bool, results: [SearchItem]) {
        if fullText {
            drive = source == nil || source == .drive
            mail = source == nil || source == .mail
        } else {
            // A fuzzy result or a Drive for desktop hit can mask a missing
            // online file. Only a matching Drive title can skip this check.
            drive = source == .drive && (incompleteDrive || !results.contains {
                $0.source == .drive && $0.title.localizedStandardContains(query)
            })
            // Only recent mail headers are cached, even after a full refresh.
            mail = source == .mail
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

    // Only coalesce equivalent actions in All. A Drive folder can be browsed,
    // and a named launcher is meaningful even if it opens a shared page.
    func uniqueWebDestinations(retaining id: String? = nil) -> [SearchItem] {
        guard contains(where: { $0.url != nil }) else { return self }
        return removingDuplicates(retaining: id) { row -> WebDestinationKey? in
            guard !row.isFolder, row.source == .drive || row.source == .bookmark ||
                    row.source == .safari || row.source == .apps,
                  let url = row.url, url.isWebLink, url.user == nil, url.password == nil else { return nil }
            return WebDestinationKey(url: url, title: row.title.lowercased())
        }
    }

    func uniqueMessages(retaining id: String? = nil) -> [SearchItem] {
        guard contains(where: { $0.source == .mail }) else { return self }
        return removingDuplicates(retaining: id) { row in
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
