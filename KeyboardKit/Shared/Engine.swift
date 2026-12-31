import Foundation

struct Item: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        case file, link, snippet, clip, history
        var symbol: String {
            switch self {
            case .file: return "doc"
            case .link: return "link"
            case .snippet: return "text.alignleft"
            case .clip: return "paperclip"
            case .history: return "clock.arrow.circlepath"
            }
        }
    }
    let id: String
    let kind: Kind
    let title: String
    let alias: String
    let value: String
    // Omitted in the original on-disk format.
    var pinned: Bool?
    var isPinned: Bool { pinned == true }
    var isSession: Bool { kind == .clip && !id.hasPrefix("saved-") }

    var preview: String {
        value.prefix(180).split(whereSeparator: \.isNewline).joined(separator: " ↵ ")
    }

    // Index only the visible host and path of a link, never tokens in its query or fragment.
    func validatedBody() throws -> String {
        guard !id.isEmpty, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !title.utf8.contains(0), !alias.utf8.contains(0),
              title.utf8.count <= 256, alias.utf8.count <= 64,
              Engine.validText(value) else { throw Engine.Problem.invalidCatalog }
        guard kind == .link || kind == .file else { return value }
        guard let url = URLComponents(string: value), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              !value.contains(where: { $0.isWhitespace }), !value.contains("\\") else {
            throw Engine.Problem.invalidCatalog
        }
        return host + url.path
    }
}

private func folded(_ s: String) -> String {
    s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
              locale: Locale(identifier: "en_US_POSIX"))
}

private struct Indexed {
    let item: Item
    let title: String
    let alias: String
    let initials: String
    let searchable: String
    let expiry: Date?

    init(_ item: Item, body: String, expiry: Date? = nil) {
        self.item = item
        title = folded(item.title)
        alias = folded(item.alias)
        initials = String(title.split { !$0.isLetter && !$0.isNumber }.compactMap(\.first))
        searchable = [title, alias, item.kind.rawValue, folded(body)].joined(separator: " ")
        self.expiry = expiry
    }
}

struct Engine {
    enum Problem: Error { case invalidCatalog, invalidClip }
    static let lifetime: TimeInterval = 600
    static let capacity = 20
    private var pins = [Indexed]()
    private var fixed = [Indexed]()
    private var recent = [Indexed]()
    private var clips = [Indexed]()
    private(set) var query = ""
    var nextExpiry: Date? { (clips + recent).compactMap(\.expiry).filter { $0 < .distantFuture }.min() }
    var hasSession: Bool { clips.contains { $0.item.isSession } }
    var total: Int { pins.count + fixed.count + clips.count + recent.count }

    init(data: Data, now: Date = Date()) throws {
        guard data.count <= Catalog.byteLimit else { throw Problem.invalidCatalog }
        try self.init(items: JSONDecoder().decode([Item].self, from: data), now: now)
    }

    init(items: [Item], now: Date = Date()) throws {
        guard items.count <= Catalog.entryLimit else { throw Problem.invalidCatalog }
        var ids = Set<String>()
        for item in items {
            guard item.kind != .history, ids.insert(item.id).inserted else { throw Problem.invalidCatalog }
            let body = try item.validatedBody()
            if item.kind == .clip {
                guard clips.count < Self.capacity else { throw Problem.invalidCatalog }
                clips.append(Indexed(item, body: body, expiry: now.addingTimeInterval(Self.lifetime)))
            } else if item.isPinned {
                pins.append(Indexed(item, body: body))
            } else {
                fixed.append(Indexed(item, body: body))
            }
        }
    }

    static func validText(_ value: String) -> Bool {
        value.utf8.count <= 2048 && !value.utf8.contains(0) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(catalog: Catalog, defaults: Data, now: Date = Date(), history: [KeyboardHistory.Record] = []) throws {
        if catalog.entries.isEmpty {
            try self.init(data: defaults, now: now)
            clips = [] // Never show the demo's synthetic clipboard record on device.
        } else {
            try self.init(items: catalog.entries, now: now)
        }
        clips = catalog.clips.filter { $0.expires > now }.map {
            Indexed($0.item, body: $0.value, expiry: $0.expires)
        }
        // Keep pinned snippets near the top even with a busy clipboard.
        for record in history.prefix(KeyboardHistory.capacity) where record.expires > now {
            let item = record.item
            guard let body = try? item.validatedBody() else { continue }
            recent.append(Indexed(item, body: body, expiry: record.expires))
        }
    }

    // A background index replacement must preserve selections made during loading.
    mutating func replace(with next: Engine, now: Date = Date()) {
        fixed = next.fixed
        pins = next.pins
        recent = next.recent
        clips = clips.filter { $0.item.isSession } + next.clips
        purge(now)
    }

    mutating func refresh(_ catalog: Catalog, defaults: Data, now: Date = Date()) throws {
        replace(with: try Engine(catalog: catalog, defaults: defaults, now: now), now: now)
        reset()
    }

    mutating func type(_ keys: String) { query += keys.prefix(64 - query.count) }
    mutating func erase() { if !query.isEmpty { query.removeLast() } }
    mutating func reset() { query = "" }

    mutating func save(_ text: String, now: Date = Date()) throws {
        guard Self.validText(text) else { throw Problem.invalidClip }
        purge(now)
        clips.removeAll { $0.item.value == text && $0.item.isSession }
        let item = Item(id: UUID().uuidString, kind: .clip, title: "Session clip", alias: "", value: text)
        clips.insert(Indexed(item, body: text, expiry: now.addingTimeInterval(Self.lifetime)), at: 0)
        if clips.filter({ $0.item.isSession }).count > Self.capacity,
           let index = clips.lastIndex(where: { $0.item.isSession }) { clips.remove(at: index) }
        reset()
    }

    mutating func delete(_ id: String) { clips.removeAll { $0.item.id == id && $0.item.isSession } }
    mutating func clearClips() { clips.removeAll { $0.item.isSession } }
    mutating func purge(_ now: Date) {
        clips.removeAll { ($0.expiry ?? .distantPast) <= now }
        recent.removeAll { ($0.expiry ?? .distantPast) <= now }
    }

    mutating func results(now: Date = Date(), kind: Item.Kind? = nil, limit: Int = 20) -> [Item] {
        purge(now)
        guard limit > 0 else { return [] }
        let q = folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        if q.isEmpty {
            var rows = [Item]()
            for group in [clips, pins, recent, fixed] {
                for row in group where kind == nil || kind == row.item.kind {
                    rows.append(row.item)
                    if rows.count == limit { return rows }
                }
            }
            return rows
        }
        guard !q.utf8.contains(0) else { return [] }
        let terms = q.split(whereSeparator: \.isWhitespace).map(String.init)
        var buckets = Array(repeating: [Item](), count: 6)
        func consider(_ row: Indexed) {
            guard kind == nil || kind == row.item.kind else { return }
            let rank: Int
            if row.alias == q { rank = 0 }
            else if row.title == q { rank = 1 }
            else if row.alias.hasPrefix(q) { rank = 2 }
            else if row.title.hasPrefix(q) { rank = 3 }
            else if row.initials.hasPrefix(q) { rank = 4 }
            else if terms.allSatisfy({ strstr(row.searchable, $0) != nil }) { rank = 5 }
            else { return }
            if buckets[rank].count < limit { buckets[rank].append(row.item) }
        }
        clips.forEach(consider)
        pins.forEach(consider)
        recent.forEach(consider)
        fixed.forEach(consider)
        return Array(buckets.joined().prefix(limit))
    }

    // Validate the actual row on screen, including when a filter changes its position.
    mutating func take(_ id: String, now: Date = Date(), kind: Item.Kind? = nil, limit: Int = 20) -> String? {
        guard let result = results(now: now, kind: kind, limit: limit).first(where: { $0.id == id }) else { return nil }
        reset()
        return result.value
    }

    static func day(_ date: Date = Date(), zone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
}
