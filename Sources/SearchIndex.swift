import Foundation

struct SearchUsage: Codable, Equatable, Sendable {
    private static let fullTextKeyPrefix = "fullText:"

    private struct Preference: Codable, Equatable, Sendable {
        let itemID: String
        let stamp: UInt64
        let deviceID: String
        let explicit: Bool

        func wins(over other: Self) -> Bool {
            if explicit != other.explicit { return explicit }
            // Keep the first learned winner. The latest explicit assignment wins.
            if stamp != other.stamp { return explicit ? stamp > other.stamp : stamp < other.stamp }
            if deviceID != other.deviceID { return deviceID < other.deviceID }
            return itemID < other.itemID
        }
    }

    private var deviceID = UUID().uuidString
    private var clock: UInt64 = 0
    private var countsByItem: [String: [String: Int]] = [:]
    private var preferences: [String: Preference] = [:]
    private var spotlightURLs: [String: URL]?

    fileprivate var openedIDs: Dictionary<String, [String: Int]>.Keys { countsByItem.keys }

    mutating func recordOpen(_ item: SearchItem, query: String, source: SearchSource? = nil, fullText: Bool = false) {
        rememberSpotlightURL(item)
        let previous = countsByItem[item.id]?[deviceID] ?? 0
        if previous < Int.max { countsByItem[item.id, default: [:]][deviceID] = previous + 1 }

        guard let key = Self.preferenceKey(query, source: source, fullText: fullText),
              preferredID(for: query, source: source, fullText: fullText) == nil else { return }
        preferences[key] = makePreference(item, explicit: false)
    }

    mutating func setPreferred(_ item: SearchItem, for query: String, source: SearchSource? = nil, fullText: Bool = false) {
        guard let key = Self.preferenceKey(query, source: source, fullText: fullText) else { return }
        rememberSpotlightURL(item)
        preferences[key] = makePreference(item, explicit: true)
    }

    func spotlightURL(for id: String) -> URL? { spotlightURLs?[id] }

    private mutating func rememberSpotlightURL(_ item: SearchItem) {
        guard item.source == .files, item.id.hasPrefix("spotlight:"), let url = item.url, url.isFileURL else { return }
        spotlightURLs = (spotlightURLs ?? [:]).merging([item.id: url]) { _, latest in latest }
    }

    func openCount(for item: SearchItem) -> Int {
        guard let counts = countsByItem[item.id] else { return 0 }
        return counts.values.reduce(0) { total, value in
            let (sum, overflow) = total.addingReportingOverflow(max(0, value))
            return overflow ? Int.max : sum
        }
    }

    func preferredID(for query: String, source: SearchSource? = nil, fullText: Bool = false) -> String? {
        guard let key = Self.preferenceKey(query, source: source, fullText: false) else { return nil }
        if fullText, let preference = preferences[Self.fullTextKeyPrefix + key] { return preference.itemID }
        return preferences[key]?.itemID
    }

    mutating func merge(_ other: Self) {
        clock = max(clock, other.clock)
        // Each device owns its counter. Max makes repeated imports idempotent.
        for (itemID, otherCounts) in other.countsByItem {
            countsByItem[itemID, default: [:]].merge(otherCounts, uniquingKeysWith: max)
        }
        preferences.merge(other.preferences) { local, remote in
            remote.wins(over: local) ? remote : local
        }
        if let otherURLs = other.spotlightURLs {
            spotlightURLs = (spotlightURLs ?? [:]).merging(otherURLs) { current, _ in current }
        }
    }

    func hasSameRecords(as other: Self) -> Bool {
        countsByItem == other.countsByItem && preferences == other.preferences && spotlightURLs == other.spotlightURLs
    }

    func forCloudSync() -> Self {
        // Learned queries may contain private identifiers even under All.
        func staysOnDevice(_ id: String) -> Bool {
            ["contact:", "mail:", "safari:", "spotlight:"].contains(where: id.hasPrefix)
        }
        var copy = self
        copy.spotlightURLs = nil
        copy.countsByItem = countsByItem.filter { !staysOnDevice($0.key) }
        copy.preferences = preferences.filter { key, preference in
            !key.hasPrefix(Self.fullTextKeyPrefix) && !staysOnDevice(preference.itemID)
        }
        return copy
    }

    private mutating func makePreference(_ item: SearchItem, explicit: Bool) -> Preference {
        // Use wall time across devices and ensure later local assignments still advance.
        let wallTime = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
        if clock < UInt64.max { clock = max(clock + 1, wallTime) }
        return Preference(itemID: item.id, stamp: clock, deviceID: deviceID, explicit: explicit)
    }

    private static func preferenceKey(_ query: String, source: SearchSource?, fullText: Bool) -> String? {
        let abbreviation = SearchText.words(query).joined()
        guard !abbreviation.isEmpty else { return nil }
        let scope = (source?.rawValue ?? "") + ":" + abbreviation
        return fullText ? fullTextKeyPrefix + scope : scope
    }
}

struct SearchIndex: Sendable {
    private struct Entry: Sendable {
        let item: SearchItem
        let sortTitle: String
        let words: [[UInt32]]
        let compact: [UInt32]
        let initials: [UInt32]
        let asciiMask: UInt64
        let keywords: [[UInt32]]?

        init(_ item: SearchItem) {
            self.item = item
            let normalized = SearchText.words(item.title)
            sortTitle = normalized.joined(separator: " ")
            words = normalized.map(SearchText.scalars)
            let letters = words.flatMap { $0 }
            compact = letters
            initials = words.compactMap(\.first)
            asciiMask = SearchText.asciiMask(of: letters)
            keywords = item.keywords?.compactMap { field in
                let value = SearchText.scalars(SearchText.words(field).joined())
                return value.isEmpty ? nil : value
            }
        }

        func precedes(_ other: Self) -> Bool {
            if sortTitle != other.sortTitle { return sortTitle < other.sortTitle }
            return item.id < other.item.id
        }
    }

    private enum MatchTier: Int {
        case content, keyword, indexedTitle, fuzzy, strong, exact, globalPreference, preference
    }

    private struct RankedEntry {
        let index: Int
        let tier: MatchTier
        let opens: Int
        let quality: Int

        func precedes(_ other: Self) -> Bool {
            if tier != other.tier { return tier.rawValue > other.tier.rawValue }
            if opens != other.opens { return opens > other.opens }
            if quality != other.quality { return quality > other.quality }
            return index < other.index
        }
    }

    private let entries: [Entry]
    private let offsetsByID: [String: Int]

    var count: Int { entries.count }

    init(items: [SearchItem]) {
        var seen = Set<String>()
        let sorted = items.compactMap { item in
            seen.insert(item.id).inserted ? Entry(item) : nil
        }.sorted { $0.precedes($1) }
        entries = sorted
        offsetsByID = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($0.element.item.id, $0.offset) })
    }

    func search(
        _ query: String,
        usage: SearchUsage = SearchUsage(),
        source: SearchSource? = nil,
        limit: Int = 32,
        fullText: Bool = false,
        contentMatches: [SearchItem] = [],
        indexedTitleMatches: [SearchItem] = []
    ) -> [SearchItem] {
        guard limit > 0 else { return [] }
        let words = SearchText.words(query).map(SearchText.scalars)
        let compact = words.flatMap { $0 }
        if compact.isEmpty { return popular(usage: usage, source: source, limit: limit) }

        let contentIDs = fullText ? Set(contentMatches.map(\.id)) : []
        let indexedTitleIDs = Set(indexedTitleMatches.map(\.id))
        var seen = Set<String>()
        let provided = fullText ? indexedTitleMatches + contentMatches : indexedTitleMatches
        let additional = provided.compactMap { item in
            offsetsByID[item.id] == nil && seen.insert(item.id).inserted ? Entry(item) : nil
        }.sorted { $0.precedes($1) }
        let candidates = additional.isEmpty ? entries : entries + additional
        let queryMask = SearchText.asciiMask(of: compact)
        let scopedID = usage.preferredID(for: query, source: source, fullText: fullText)
        let globalID = source == nil ? nil : usage.preferredID(for: query, fullText: fullText)
        var results: [RankedEntry] = []
        results.reserveCapacity(min(limit, candidates.count))

        for (index, entry) in candidates.enumerated() {
            if let source, entry.item.source != source { continue }
            let match: (tier: MatchTier, quality: Int)?
            if entry.item.id == scopedID {
                match = (.preference, 0)
            } else if entry.item.id == globalID {
                match = (.globalPreference, 0)
            } else if entry.asciiMask & queryMask == queryMask,
                      let titleMatch = Self.match(entry, words: words, compact: compact) {
                match = titleMatch
            } else if indexedTitleIDs.contains(entry.item.id) {
                match = (.indexedTitle, 0)
            } else if fullText, let keywordMatch = Self.matchKeyword(entry, compact: compact) {
                match = keywordMatch
            } else if fullText, contentIDs.contains(entry.item.id) {
                match = (.content, 0)
            } else {
                match = nil
            }
            guard let match else { continue }
            let candidate = RankedEntry(index: index, tier: match.tier, opens: usage.openCount(for: entry.item), quality: match.quality)
            // Full folder views can show thousands of matches. Sort those
            // in one pass rather than shifting the array for each insertion.
            if limit > 128 {
                results.append(candidate)
                continue
            }
            if let last = results.last, results.count == limit, !candidate.precedes(last) { continue }
            let insertion = results.firstIndex { candidate.precedes($0) } ?? results.endIndex
            if results.count == limit { results.removeLast() }
            results.insert(candidate, at: insertion)
        }
        if limit > 128 { results.sort { $0.precedes($1) } }
        return results.prefix(limit).map { candidates[$0.index].item }
    }

    private func popular(usage: SearchUsage, source: SearchSource?, limit: Int) -> [SearchItem] {
        let opened = usage.openedIDs.compactMap { id -> RankedEntry? in
            guard let index = offsetsByID[id] else { return nil }
            let item = entries[index].item
            if let source, item.source != source { return nil }
            return RankedEntry(index: index, tier: .strong, opens: usage.openCount(for: item), quality: 0)
        }.sorted { $0.precedes($1) }
        var results = opened.prefix(limit).map { entries[$0.index].item }
        if results.count == limit { return results }

        let shown = Set(results.map(\.id))
        for entry in entries {
            if let source, entry.item.source != source { continue }
            if shown.contains(entry.item.id) { continue }
            results.append(entry.item)
            if results.count == limit { break }
        }
        return results
    }

    private static func matchKeyword(_ entry: Entry, compact: [UInt32]) -> (MatchTier, Int)? {
        guard compact.count >= 2, let keywords = entry.keywords else { return nil }
        var substringMatch = false
        for field in keywords where field.count >= compact.count {
            if field.starts(with: compact) { return (.keyword, 2) }
            if !substringMatch, let first = compact.first {
                substringMatch = field.indices.dropFirst().contains {
                    field[$0] == first && field[$0...].starts(with: compact)
                }
            }
        }
        return substringMatch ? (.keyword, 1) : nil
    }

    private static func match(_ entry: Entry, words: [[UInt32]], compact: [UInt32]) -> (MatchTier, Int)? {
        guard compact.count <= entry.compact.count else { return nil }
        let extra = min(entry.compact.count - compact.count, 100)
        if entry.compact == compact { return (.exact, 0) }
        if entry.compact.starts(with: compact) { return (.strong, 500 - extra) }
        if compact.count >= 2, entry.initials.starts(with: compact) {
            return (.strong, (entry.initials == compact ? 400 : 350) - extra)
        }

        var nextWord = 0
        for word in entry.words where word.starts(with: words[nextWord]) {
            nextWord += 1
            if nextWord == words.count { return (.strong, 300 - extra) }
        }

        var matched = 0
        var first = 0
        for (index, scalar) in entry.compact.enumerated() where scalar == compact[matched] {
            if matched == 0 { first = index }
            matched += 1
            if matched == compact.count {
                let gaps = index - first + 1 - compact.count
                return (.fuzzy, 400 - min(gaps, 100) * 3 - min(first, 100) - extra)
            }
        }
        return nil
    }
}

private enum SearchText {
    private static let locale = Locale(identifier: "en_US_POSIX")

    static func words(_ text: String) -> [String] {
        let bytes = Array(text.utf8)
        if bytes.allSatisfy({ $0 < 128 }) { return asciiWords(bytes) }

        // Split camelCase, acronyms followed by a word, and letter/number transitions.
        let characters = Array(text)
        var words: [String] = []
        var start: Int?

        for index in characters.indices {
            let current = characters[index]
            guard current.isLetter || current.isNumber else {
                if let start { words.append(fold(String(characters[start..<index]))) }
                start = nil
                continue
            }
            guard let wordStart = start else {
                start = index
                continue
            }
            let previous = characters[index - 1]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            let camelCase = current.isUppercase && (previous.isLowercase || next?.isLowercase == true)
            if current.isNumber != previous.isNumber || camelCase {
                words.append(fold(String(characters[wordStart..<index])))
                start = index
            }
        }
        if let start { words.append(fold(String(characters[start...]))) }
        return words.filter { !$0.isEmpty }
    }

    static func scalars(_ text: String) -> [UInt32] {
        text.unicodeScalars.map(\.value)
    }

    static func asciiMask(of letters: [UInt32]) -> UInt64 {
        var mask: UInt64 = 0
        for letter in letters {
            switch letter {
            case 97...122: mask |= 1 << (letter - 97)
            case 48...57: mask |= 1 << (letter - 48 + 26)
            default: continue
            }
        }
        return mask
    }

    private static func asciiWords(_ bytes: [UInt8]) -> [String] {
        var words: [String] = []
        var start: Int?
        for index in bytes.indices {
            let current = bytes[index]
            let isNumber = (48...57).contains(current)
            let isUppercase = (65...90).contains(current)
            guard isNumber || isUppercase || (97...122).contains(current) else {
                if let start { words.append(String(decoding: bytes[start..<index], as: UTF8.self).lowercased()) }
                start = nil
                continue
            }
            guard let wordStart = start else {
                start = index
                continue
            }
            let previous = bytes[index - 1]
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            let camelCase = isUppercase && ((97...122).contains(previous) || (97...122).contains(next))
            if isNumber != (48...57).contains(previous) || camelCase {
                words.append(String(decoding: bytes[wordStart..<index], as: UTF8.self).lowercased())
                start = index
            }
        }
        if let start { words.append(String(decoding: bytes[start...], as: UTF8.self).lowercased()) }
        return words
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
    }
}
