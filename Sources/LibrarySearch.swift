import Foundation

/// Separate, bounded indexes keep a clipboard copy from rebuilding any account index.
/// Only labels and aliases enter the title ranker. Bodies never enter a provider request.
struct LibrarySearch: Sendable {
    struct Entry: Sendable {
        let row: SearchItem
        let body: String
        let value: String
        let clip: HistoryClip?
        let pinned: Bool

        init(clip: HistoryClip) {
            let label = "Clipboard · " + (clip.board ?? clip.source ?? (clip.kind == .image ? "Image" : "History"))
            row = SearchItem(id: "clipboard:" + clip.id.uuidString, title: clip.title, detail: label,
                             url: nil, source: .clipboard, icon: clip.kind == .image ? "photo" : "list.clipboard")
            body = ""
            value = ""
            self.clip = clip
            pinned = clip.protected
        }

        init(id: String, title: String, alias: String, icon: String, body: String, value: String, pinned: Bool) {
            row = SearchItem(id: "snippet:" + id, title: title,
                             detail: alias.isEmpty ? "Snippet" : "Snippet · " + alias,
                             url: nil, source: .snippets, icon: icon, keywords: alias.isEmpty ? nil : [alias])
            self.body = body
            self.value = value
            self.pinned = pinned
            clip = nil
        }

        var text: String {
            guard let clip else { return value }
            return clip.kind == .file ? clip.title : clip.actionableText
        }

        func matches(_ terms: [String]) -> Bool {
            if let clip { return clip.matches(terms) }
            return terms.allSatisfy { term in
                [row.title, row.detail, body].contains { $0.localizedStandardContains(term) }
            }
        }
    }

    private let entries: [Entry]
    private let byID: [String: Int]
    private let index: SearchIndex
    var isEmpty: Bool { entries.isEmpty }
    init(_ items: [Entry] = []) {
        let ordered = items.filter(\.pinned) + items.filter { !$0.pinned }
        entries = ordered
        byID = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element.row.id, $0.offset) })
        index = SearchIndex(items: ordered.map(\.row))
    }

    func entry(for row: SearchItem) -> Entry? {
        guard let offset = byID[row.id], entries[offset].row == row else { return nil }
        return entries[offset]
    }

    func titles(_ query: String) -> [SearchItem] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return entries.prefix(SearchIndex.defaultLimit).map(\.row)
        }
        return index.search(query, includeAliases: true)
    }

    func contents(_ query: String) -> [SearchItem] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }
        var matches = [SearchItem]()
        for entry in entries {
            if Task.isCancelled || matches.count >= SearchIndex.defaultLimit { break }
            if entry.matches(terms) { matches.append(entry.row) }
        }
        return matches
    }
}
