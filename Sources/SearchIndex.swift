import Foundation

struct SearchUsage: Codable, Equatable, Sendable {
    private static let fullTextKeyPrefix = "fullText:"

    private struct Preference: Codable, Equatable, Sendable {
        var itemID: String
        let stamp: UInt64
        let deviceID: String
        let explicit: Bool
    }

    private var deviceID = UUID().uuidString
    private var clock: UInt64 = 0
    private var countsByItem: [String: [String: Int]] = [:]
    private var preferences: [String: Preference] = [:]

    // Keep the 0.12 shape of learning.json so upgrades keep favorites and
    // abbreviations. Legacy identity and timestamp fields can still decode.
    private struct Star: Codable, Equatable, Sendable {
        var enabled: Bool
        var stamp: UInt64
        var device: String
    }
    private var stars: [String: Star]?
    private var recentOpens: [String: UInt64]?
    private static let recentLimit = 32

    init() {}

    private enum CodingKeys: CodingKey { case clock, deviceID, countsByItem, preferences, stars, recentOpens }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try data.decode(String.self, forKey: .deviceID)
        clock = try data.decode(UInt64.self, forKey: .clock)
        countsByItem = try data.decode([String: [String: Int]].self, forKey: .countsByItem)
            .filter { SearchSource.recognizes($0.key) }
        let saved = try data.decode([String: Preference].self, forKey: .preferences)
        preferences = saved.filter { key, value in
            let suffix = key.hasPrefix(Self.fullTextKeyPrefix)
                ? key.dropFirst(Self.fullTextKeyPrefix.count) : key[...]
            guard let end = suffix.firstIndex(of: ":") else { return false }
            let scope = String(suffix[..<end])
            return scope.isEmpty ? SearchSource.recognizes(value.itemID)
                : SearchSource(rawValue: scope)?.owns(value.itemID) == true
        }
        stars = try data.decodeIfPresent([String: Star].self, forKey: .stars)?
            .filter { SearchSource.recognizes($0.key) && $0.value.enabled }
        recentOpens = try data.decodeIfPresent([String: UInt64].self, forKey: .recentOpens)?
            .filter { SearchSource.recognizes($0.key) }
        trimRecents()
    }

    func isFavorite(_ id: String) -> Bool { stars?[id]?.enabled == true }
    func isRecent(_ id: String) -> Bool { recentOpens?[id] != nil }

    mutating func setFavorite(_ enabled: Bool, for item: SearchItem) {
        guard enabled != isFavorite(item.id) else { return }
        guard enabled else { stars?[item.id] = nil; return }
        let value = Star(enabled: true, stamp: nextStamp(), device: deviceID)
        if stars == nil { stars = [:] }
        stars?[item.id] = value
    }

    private mutating func trimRecents() {
        guard let recentOpens, recentOpens.count > Self.recentLimit else { return }
        self.recentOpens = Dictionary(uniqueKeysWithValues: recentOpens.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(Self.recentLimit).map { ($0.key, $0.value) })
    }

    // Empty search always exposes favorite and recent matches first. The
    // main index resolves them so an inaccessible result cannot be resurrected.
    fileprivate var quickIDs: [String] {
        let favorites = (stars ?? [:]).compactMap { $0.value.enabled ? $0.key : nil }
        let recents = (recentOpens ?? [:]).keys.filter { !isFavorite($0) }
        return (favorites + recents).sorted {
            if isFavorite($0) != isFavorite($1) { return isFavorite($0) }
            let lhs = recentOpens?[$0] ?? 0, rhs = recentOpens?[$1] ?? 0
            return lhs != rhs ? lhs > rhs : $0 < $1
        }
    }

    // All opens on the user's own choices. Don't expose terms learned in
    // Full Text or in a particular filter on the unfiltered home screen.
    fileprivate func learnedHomeIDs(excluding quick: [String]) -> [String] {
        var seen = Set(quick)
        let learned = preferences.compactMap { key, value -> Preference? in
            key.hasPrefix(":") && !seen.contains(value.itemID) ? value : nil
        }.sorted {
            if $0.explicit != $1.explicit { return $0.explicit }
            return $0.stamp == $1.stamp ? $0.itemID < $1.itemID : $0.stamp > $1.stamp
        }
        return learned.compactMap { seen.insert($0.itemID).inserted ? $0.itemID : nil }
    }

    fileprivate var openedIDs: Dictionary<String, [String: Int]>.Keys { countsByItem.keys }

    // A short query may match thousands of titles. When only a handful
    // have history, look those IDs up once instead of hashing every matching
    // string three times. A dense history is cheaper to consult directly.
    fileprivate func boostedOffsets(in offsets: [String: Int]) -> Set<Int>? {
        let count = countsByItem.count + (stars?.count ?? 0) + (recentOpens?.count ?? 0)
        guard offsets.count >= 512, count <= min(512, offsets.count / 10) else { return nil }
        var result = Set<Int>()
        result.reserveCapacity(count)
        func include(_ id: String) {
            if let offset = offsets[id] { result.insert(offset) }
        }
        countsByItem.keys.forEach(include)
        stars?.keys.forEach(include)
        recentOpens?.keys.forEach(include)
        return result
    }

    mutating func recordOpen(_ item: SearchItem, query: String, source: SearchSource? = nil, fullText: Bool = false) {
        if !fullText {
            let stamp = nextStamp()
            if recentOpens == nil { recentOpens = [:] }
            recentOpens?[item.id] = stamp
            trimRecents()
        }
        let previous = countsByItem[item.id]?[deviceID] ?? 0
        if previous < Int.max { countsByItem[item.id, default: [:]][deviceID] = previous + 1 }

        guard let key = Self.preferenceKey(query, source: source, fullText: fullText),
              preferredID(for: query, source: source, fullText: fullText) == nil else { return }
        preferences[key] = makePreference(item, explicit: false)
    }

    // A mistaken first open should be correctable without silently
    // replacing an explicit abbreviation. Keep a single streak in memory,
    // outside persisted records.
    struct Corrections {
        private var candidate: (key: String, winner: String, alternative: String, count: Int)?

        mutating func observe(_ item: SearchItem, query: String, source: SearchSource?,
                              fullText: Bool, usage: inout SearchUsage) {
            guard !fullText, query.utf8.count <= 64,
                  let key = SearchUsage.preferenceKey(query, source: source, fullText: false),
                  let saved = usage.preferences[key], !saved.explicit,
                  saved.itemID != item.id else { candidate = nil; return }
            if let last = candidate, last.key == key, last.winner == saved.itemID, last.alternative == item.id {
                if last.count == 2 {
                    usage.forgetPreference(for: query, source: source, fullText: false)
                    candidate = nil
                } else { candidate?.count += 1 }
            } else {
                candidate = (key, saved.itemID, item.id, 1)
            }
        }
    }

    mutating func setPreferred(_ item: SearchItem, for query: String, source: SearchSource? = nil, fullText: Bool = false) {
        guard let key = Self.preferenceKey(query, source: source, fullText: fullText) else { return }
        preferences[key] = makePreference(item, explicit: true)
    }

    func openCount(for item: SearchItem) -> Int {
        guard let counts = countsByItem[item.id] else { return 0 }
        return counts.values.reduce(0) { total, value in
            let (sum, overflow) = total.addingReportingOverflow(max(0, value))
            return overflow ? Int.max : sum
        }
    }

    func preferredID(for query: String, source: SearchSource? = nil, fullText: Bool = false) -> String? {
        guard let key = preferredKey(for: query, source: source, fullText: fullText) else { return nil }
        return preferences[key]?.itemID
    }

    private func preferredKey(for query: String, source: SearchSource?, fullText: Bool) -> String? {
        guard !preferences.isEmpty, let key = Self.preferenceKey(query, source: source, fullText: false) else { return nil }
        if fullText, preferences[Self.fullTextKeyPrefix + key] != nil { return Self.fullTextKeyPrefix + key }
        return preferences[key] == nil ? nil : key
    }

    func learnedID(for query: String, source: SearchSource?, fullText: Bool) -> String? {
        guard let key = learnedKey(for: query, source: source, fullText: fullText) else { return nil }
        return preferences[key]?.itemID
    }

    /// A global shortcut still applies in the matching source tab, even when
    /// that source is offline and the item is absent from the current index.
    private func learnedKey(for query: String, source: SearchSource?, fullText: Bool) -> String? {
        if let key = preferredKey(for: query, source: source, fullText: fullText) { return key }
        guard let source, let key = preferredKey(for: query, source: nil, fullText: fullText),
              let id = preferences[key]?.itemID else { return nil }
        return source.owns(id) ? key : nil
    }

    mutating func forgetPreference(for query: String, source: SearchSource?, fullText: Bool) {
        guard let key = learnedKey(for: query, source: source, fullText: fullText) else { return }
        preferences.removeValue(forKey: key)
    }

    private mutating func nextStamp() -> UInt64 {
        let wallTime = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
        if clock < UInt64.max { clock = max(clock + 1, wallTime) }
        return clock
    }

    private mutating func makePreference(_ item: SearchItem, explicit: Bool) -> Preference {
        Preference(itemID: item.id, stamp: nextStamp(), deviceID: deviceID, explicit: explicit)
    }

    private static func preferenceKey(_ query: String, source: SearchSource?, fullText: Bool) -> String? {
        let abbreviation = SearchText.words(query).joined()
        guard !abbreviation.isEmpty else { return nil }
        let scope = (source?.rawValue ?? "") + ":" + abbreviation
        return fullText ? fullTextKeyPrefix + scope : scope
    }
}

// Only user-assigned aliases and favorite IDs can leave the launcher.
// Never export learned searches, document names, open counts or recents.
extension SearchUsage {
    var sharedAssignments: [String: String] {
        preferences.compactMapValues { $0.explicit ? $0.itemID : nil }
    }

    var sharedFavorites: Set<String> {
        Set((stars ?? [:]).compactMap { $0.value.enabled ? $0.key : nil })
    }

    static func validSharedAssignment(_ key: String, id: String) -> Bool {
        let pair = key.hasPrefix(Self.fullTextKeyPrefix) ? key.dropFirst(Self.fullTextKeyPrefix.count) : key[...]
        guard key.utf8.count <= 1_024, id.utf8.count <= 4_096, SearchInput.allowsExplicitText(id),
              let colon = pair.firstIndex(of: ":") else { return false }
        let scope = String(pair[..<colon])
        let abbreviation = String(pair[pair.index(after: colon)...])
        guard !abbreviation.isEmpty, abbreviation == SearchText.words(abbreviation).joined() else { return false }
        return scope.isEmpty ? SearchSource.recognizes(id) : SearchSource(rawValue: scope)?.owns(id) == true
    }

    mutating func applyShared(assignments: [String: String], favorites: Set<String>) {
        let previous = sharedAssignments
        for key in previous.keys where assignments[key] == nil { preferences[key] = nil }
        for (key, id) in assignments.sorted(by: { $0.key < $1.key })
            where previous[key] != id && Self.validSharedAssignment(key, id: id) {
            let stamp = nextStamp()
            preferences[key] = Preference(itemID: id, stamp: stamp, deviceID: deviceID, explicit: true)
        }
        let oldFavorites = sharedFavorites
        for id in oldFavorites.subtracting(favorites) { stars?[id] = nil }
        for id in favorites.subtracting(oldFavorites).sorted() where SearchSource.recognizes(id) {
            if stars == nil { stars = [:] }
            let stamp = nextStamp()
            stars?[id] = Star(enabled: true, stamp: stamp, device: deviceID)
        }
    }
}

struct SearchIndex: Sendable {
    // Provider and combined indexes share immutable entries. Sorting or
    // refreshing a source only moves references.
    private final class Entry: Sendable {
        let item: SearchItem
        let sortTitle: String
        let wordOffsets: [Int]
        let compact: [UInt32]
        let titleMask: UInt64
        let keywords: [[UInt32]]?
        let extensionLength: UInt8
        let symbols: UInt32

        init(_ item: SearchItem) {
            self.item = item
            extensionLength = Self.fileExtensionLength(item)
            symbols = SearchText.symbols(item.title)
            let normalized = SearchText.words(item.title)
            sortTitle = normalized.joined(separator: " ")
            // Store each scalar once, with the position of its word. Avoid
            // one heap allocation per word in large Drive indexes.
            var letters: [UInt32] = []
            var offsets: [Int] = []
            letters.reserveCapacity(sortTitle.utf8.count)
            offsets.reserveCapacity(normalized.count)
            for word in normalized {
                offsets.append(letters.count)
                for scalar in word.unicodeScalars { letters.append(scalar.value) }
            }
            wordOffsets = offsets
            compact = letters
            titleMask = SearchText.mask(of: letters)
            keywords = item.keywords?.compactMap { field in
                let value = SearchText.scalars(SearchText.words(field).joined())
                return value.isEmpty ? nil : value
            }
        }

        // Count only a short, ordinary extension. Its ASCII characters
        // each contribute one normalized scalar, even in MP3 or DOCX.
        // Keep dotfiles, version numbers and dotted folder names intact.
        private static func fileExtensionLength(_ item: SearchItem) -> UInt8 {
            guard item.source == .drive, !item.isFolder else { return 0 }
            let bytes = item.title.utf8
            var length: UInt8 = 0
            var startsWithLetter = false
            var index = bytes.endIndex
            while index != bytes.startIndex {
                bytes.formIndex(before: &index)
                let byte = bytes[index]
                if byte == 46 { return index != bytes.startIndex && startsWithLetter ? length : 0 }
                startsWithLetter = (65...90).contains(byte) || (97...122).contains(byte)
                guard length < 10, startsWithLetter || (48...57).contains(byte) else { return 0 }
                length += 1
            }
            return 0
        }

        func precedes(_ other: Entry) -> Bool {
            if sortTitle != other.sortTitle { return sortTitle < other.sortTitle }
            // JMAP supplies newest first. Keep that order for identical
            // subjects on disk and offline instead of sorting opaque IDs.
            if item.id.hasPrefix("fastmail:"), other.item.id.hasPrefix("fastmail:") { return false }
            return item.id < other.item.id
        }
    }

    private enum MatchTier: Int {
        case content, keyword, correction, indexedTitle, fuzzy, strong, filename, exact, globalPreference, preference
    }

    private struct RankedEntry {
        let index: Int
        let tier: MatchTier
        let opens: Int
        let quality: Int
        var favorite = false
        var recent = false
        var archiveOrder = 0

        func precedes(_ other: Self) -> Bool {
            if tier != other.tier { return tier.rawValue > other.tier.rawValue }
            if favorite != other.favorite { return favorite }
            if opens != other.opens { return opens > other.opens }
            if recent != other.recent { return recent }
            if quality != other.quality { return quality > other.quality }
            if archiveOrder != other.archiveOrder { return archiveOrder > other.archiveOrder }
            return index < other.index
        }
    }

    // Keep a compact, contiguous rejection filter. Most keystrokes can
    // eliminate nearly all rows without touching strings, URLs or word arrays.
    private struct Filter: Sendable {
        let mask: UInt64
        let source: SearchSource
        let keywords: Bool
        let first: UInt8
        let singleExtra: UInt8
        let symbols: UInt32

        init(_ entry: Entry) {
            mask = entry.titleMask
            source = entry.item.source
            keywords = entry.keywords != nil
            symbols = entry.symbols
            first = UInt8(clamping: entry.compact.first ?? 0)
            // Zero sends short titles and one-letter filenames to the
            // exact / filename tiers in the normal matcher.
            let extra = entry.compact.count - 1
            singleExtra = extra > Int(entry.extensionLength) ? UInt8(min(100, extra)) : 0
        }
    }

    private let filters: [Filter]
    private let entries: [Entry]
    private let offsetsByID: [String: Int]
    // An entry can only be a strong match if a word starts with the first query scalar.
    // Offsets are sorted and unique even when several words start with the same letter.
    private let wordStarts: [UInt64: [Int]]

    static let defaultLimit = 32

    var count: Int { entries.count }
    func item(withID id: String) -> SearchItem? {
        offsetsByID[id].map { entries[$0].item }
    }
    func contains(id: String) -> Bool { offsetsByID[id] != nil }

    func uniqueItem(in source: SearchSource, matching: (SearchItem) -> Bool) -> SearchItem? {
        var result: SearchItem?
        for index in filters.indices where filters[index].source == source {
            if Task.isCancelled { return nil }
            let row = entries[index].item
            guard matching(row) else { continue }
            if result != nil { return nil }
            result = row
        }
        return result
    }

    /// Reused sources precede the new rows. As in a fresh index, the first copy of each ID wins.
    init(items: [SearchItem], reusing sources: [SearchIndex] = []) {
        if items.isEmpty, sources.count == 1 {
            self = sources[0]
            return
        }
        // Give each ID to the first source before changing merge order. The
        // first index already has an ID map, so don't build it a second time.
        let first = sources.first
        var batches = first.map { [$0.entries] } ?? []
        var seen = Set<String>()
        seen.reserveCapacity(sources.dropFirst().reduce(items.count) { $0 + $1.count })
        func include(_ id: String) -> Bool {
            first?.offsetsByID[id] == nil && seen.insert(id).inserted
        }
        for source in sources.dropFirst() {
            let incoming = source.entries.filter { include($0.item.id) }
            if !incoming.isEmpty { batches.append(incoming) }
        }
        let added = items.compactMap { item -> Entry? in
            guard include(item.id) else { return nil }
            return Entry(item)
        }.sorted { $0.precedes($1) }
        if !added.isEmpty { batches.append(added) }
        // Merge small sources together first. A large Drive or Files index
        // should only have to be copied once when several accounts refresh.
        while batches.count > 1 {
            batches.sort { $0.count > $1.count }
            let left = batches.removeLast()
            let right = batches.removeLast()
            batches.append(Self.merge(left, right))
        }
        let sorted = batches.first ?? []
        entries = sorted
        var offsets: [String: Int] = [:]
        offsets.reserveCapacity(sorted.count)
        var starts: [UInt64: [Int]] = [:]
        @inline(__always)
        func appendOnce(_ offset: Int, to offsets: inout [Int]) {
            if offsets.last != offset { offsets.append(offset) }
        }
        var filters: [Filter] = []
        filters.reserveCapacity(sorted.count)
        for (offset, entry) in sorted.enumerated() {
            offsets[entry.item.id] = offset
            filters.append(Filter(entry))
            if sorted.count >= 512 {
                // Include both word prefixes and leading initials. One common
                // extension (e.g. .pdf) otherwise puts every row in the P bucket.
                for (position, start) in entry.wordOffsets.enumerated() {
                    let first = UInt64(entry.compact[start])
                    appendOnce(offset, to: &starts[first, default: []])
                    let end = position + 1 < entry.wordOffsets.count ? entry.wordOffsets[position + 1] : entry.compact.count
                    if start + 1 < end {
                        let pair = first << 32 | UInt64(entry.compact[start + 1])
                        appendOnce(offset, to: &starts[pair, default: []])
                    }
                }
                if entry.wordOffsets.count >= 2 {
                    let pair = UInt64(entry.compact[0]) << 32 | UInt64(entry.compact[entry.wordOffsets[1]])
                    appendOnce(offset, to: &starts[pair, default: []])
                }
            }
        }
        self.filters = filters
        offsetsByID = offsets
        wordStarts = starts
    }

    private static func merge(_ left: [Entry], _ right: [Entry]) -> [Entry] {
        if left.isEmpty { return right }
        if right.isEmpty { return left }
        var rows: [Entry] = []
        rows.reserveCapacity(left.count + right.count)
        var i = 0, j = 0
        while i < left.count, j < right.count {
            if left[i].precedes(right[j]) {
                rows.append(left[i])
                i += 1
            } else {
                rows.append(right[j])
                j += 1
            }
        }
        rows.append(contentsOf: left[i...])
        rows.append(contentsOf: right[j...])
        return rows
    }

    func search(
        _ query: String,
        usage: SearchUsage = SearchUsage(),
        source: SearchSource? = nil,
        limit: Int = SearchIndex.defaultLimit,
        fullText: Bool = false,
        includeAliases: Bool = false,
        contentMatches: [SearchItem] = [],
        indexedTitleMatches: [SearchItem] = [],
        rescoring base: [SearchItem]? = nil
    ) -> [SearchItem] {
        guard limit > 0 else { return [] }
        let words = SearchText.words(query).map(SearchText.scalars)
        let compact = words.flatMap { $0 }
        // A literal punctuation or emoji query should find that symbol, never an unrelated favorite.
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = compact.isEmpty ? trimmed : ""
        if compact.isEmpty && literal.isEmpty { return popular(usage: usage, source: source, limit: limit) }

        // Tab uses local aliases without inheriting full-text preferences.
        let includeKeywords = fullText || includeAliases
        let contentIDs = fullText ? Set(contentMatches.map(\.id)) : []
        let indexedTitleIDs = Set(indexedTitleMatches.map(\.id))
        var seen = Set<String>()
        var replaced = Set<Int>()
        var refreshed: [Int: SearchItem] = [:]
        let provided = fullText ? indexedTitleMatches + contentMatches : indexedTitleMatches
        var archiveOrder: [String: Int] = [:]
        let additional = provided.compactMap { item -> Entry? in
            guard seen.insert(item.id).inserted else { return nil }
            if item.source == .mail && item.id.hasPrefix("fastmail:") {
                archiveOrder[item.id] = provided.count - archiveOrder.count
            }
            if let offset = offsetsByID[item.id] {
                let cached = entries[offset].item
                guard item.source == .drive, cached.source == .drive else { return nil }
                // A move or access-key change can arrive ahead of the changes
                // feed. Keep the title score but show and open the live row.
                if item.title == cached.title {
                    refreshed[offset] = item
                    return nil
                }
                replaced.insert(offset)
            }
            return Entry(item)
        }.sorted { $0.precedes($1) }
        let queryMask = SearchText.mask(of: compact)
        // Never autocorrect initials, version numbers, dates or literal symbols.
        // One typo in one word can introduce at most one missing mask bit.
        let eligible: [Bool] = words.count <= 6 && compact.count <= 64 ? words.map { word in
            (4...32).contains(word.count) && word.allSatisfy { (97...122).contains($0) }
        } : []
        let canCorrect = eligible.contains(true)
        let scopedID = usage.preferredID(for: query, source: source, fullText: fullText)
        let globalID = source == nil ? nil : usage.preferredID(for: query, fullText: fullText)
        let boosted = base == nil && limit <= 128 ? usage.boostedOffsets(in: offsetsByID) : nil
        let scopedOffset = scopedID.flatMap { offsetsByID[$0] }
        let globalOffset = globalID.flatMap { offsetsByID[$0] }
        var results: [RankedEntry] = []
        results.reserveCapacity(min(limit, entries.count + additional.count))

        @inline(__always)
        func consider(_ entry: Entry, at index: Int) {
            if !replaced.isEmpty && replaced.contains(index) { return }
            if let source, source != entry.item.source { return }
            let match: (tier: MatchTier, quality: Int)?
            if index == scopedOffset || (index >= entries.count && entry.item.id == scopedID) {
                match = (.preference, 0)
            } else if index == globalOffset || (index >= entries.count && entry.item.id == globalID) {
                match = (.globalPreference, 0)
            } else if entry.item.source == .snippets, let alias = entry.item.keywords?.first,
                      alias.caseInsensitiveCompare(trimmed) == .orderedSame {
                match = (.exact, 2)
            } else if !literal.isEmpty, entry.item.title.contains(literal) {
                match = (entry.item.title == literal ? .exact : .strong, 0)
            } else if !compact.isEmpty, entry.titleMask & queryMask == queryMask,
                      let titleMatch = Self.match(entry, words: words, compact: compact) {
                // Punctuation and case fold away in the compact title. Break
                // ties for a pasted subject without overriding learned choices.
                match = titleMatch.0 == .exact && entry.item.title == trimmed ? (.exact, 1) : titleMatch
            } else if !indexedTitleIDs.isEmpty, indexedTitleIDs.contains(entry.item.id) {
                match = (.indexedTitle, 0)
            } else if canCorrect,
                      (limit > 128 || results.count < limit || results.last!.tier.rawValue <= MatchTier.correction.rawValue),
                      (queryMask & ~entry.titleMask).nonzeroBitCount <= 1,
                      let quality = Self.correction(entry, words: words, eligible: eligible, length: compact.count) {
                match = (.correction, quality)
            } else if includeKeywords, let keywordMatch = Self.matchKeyword(entry, compact: compact) {
                match = keywordMatch
            } else if !contentIDs.isEmpty, contentIDs.contains(entry.item.id) {
                match = (.content, 0)
            } else {
                match = nil
            }
            guard let match else { return }
            if limit <= 128, results.count == limit, let last = results.last,
               last.tier.rawValue > match.tier.rawValue { return }
            // Rows arriving from another provider have no main-index offset.
            let checkUsage = index >= entries.count || (boosted?.contains(index) ?? true)
            let candidate = RankedEntry(index: index, tier: match.tier,
                                        opens: checkUsage ? usage.openCount(for: entry.item) : 0,
                                        quality: match.quality, favorite: checkUsage && usage.isFavorite(entry.item.id),
                                        recent: checkUsage && usage.isRecent(entry.item.id),
                                        archiveOrder: entry.item.source == .mail && !archiveOrder.isEmpty
                                            ? archiveOrder[entry.item.id] ?? 0 : 0)
            add(candidate)
        }

        @inline(__always)
        func add(_ candidate: RankedEntry) {
            // Full folder views can show thousands of matches. Sort those
            // in one pass rather than shifting the array for each insertion.
            if limit > 128 {
                results.append(candidate)
                return
            }
            if let last = results.last, results.count == limit, !candidate.precedes(last) { return }
            let insertion = results.firstIndex { candidate.precedes($0) } ?? results.endIndex
            if results.count == limit { results.removeLast() }
            results.insert(candidate, at: insertion)
        }
        // Late results can promote an existing row, including one that was
        // missing from the title matches. A rename can also demote a winner,
        // so let rows below the previous cutoff compete again in that case.
        if let base, replaced.isEmpty {
            var offsets = Set<Int>()
            for row in base + provided {
                if let offset = offsetsByID[row.id], offsets.insert(offset).inserted {
                    consider(entries[offset], at: offset)
                }
            }
        } else {
            let single = compact.count == 1 ? compact[0] : 0
            let symbols = SearchText.symbols(literal)
            @inline(__always)
            func excluded(_ filter: Filter, at index: Int) -> Bool {
                if filter.mask & queryMask != queryMask, !(includeKeywords && filter.keywords),
                   index != scopedOffset, index != globalOffset,
                   !canCorrect || (queryMask & ~filter.mask).nonzeroBitCount > 1 { return true }
                return filter.symbols & symbols != symbols && index != scopedOffset && index != globalOffset
            }
            @inline(__always)
            func visit(_ index: Int) {
                let filter = filters[index]
                if let source, source != filter.source { return }
                if !excluded(filter, at: index) { consider(entries[index], at: index) }
            }

            // Strong matches always start at a word boundary. Only a learned
            // target outside that bucket can beat a full window of strong hits.
            // A one-letter first word ("m r") can match any pair of
            // ordered words. Use the broader bucket in that case.
            let bucket = compact.first.map { first in
                words[0].count >= 2 ? UInt64(first) << 32 | UInt64(compact[1]) : UInt64(first)
            }
            if limit <= 128, let bucket,
               let offsets = wordStarts[bucket], offsets.count >= limit {
                // The bucket proves a word starts with this letter. Score
                // ordinary titles from the compact filters only. Keep the
                // regular path for exact names, files like A.txt and boosts.
                if single > 0, single < 128, provided.isEmpty, let boosted {
                    for index in offsets {
                        let row = filters[index]
                        if let source, source != row.source { continue }
                        if row.singleExtra == 0 || index == scopedOffset || index == globalOffset || boosted.contains(index) {
                            visit(index)
                        } else {
                            let quality = Self.wordQuality(prefix: row.first == single, extra: Int(row.singleExtra))
                            add(RankedEntry(index: index, tier: .strong, opens: 0, quality: quality))
                        }
                    }
                } else {
                    for index in offsets { visit(index) }
                }
                if results.count == limit, let last = results.last, last.tier.rawValue >= MatchTier.strong.rawValue {
                    for offset in Set([scopedOffset, globalOffset].compactMap({ $0 }))
                        where !results.contains(where: { $0.index == offset }) {
                        visit(offset)
                    }
                } else {
                    var next = 0
                    for offset in offsets {
                        for index in next..<offset { visit(index) }
                        next = offset + 1
                    }
                    for index in next..<entries.count { visit(index) }
                }
            } else {
                for index in entries.indices { visit(index) }
            }

            // A renamed file forces a rescan. Only the actual provider hits
            // need a second look if the local title filters excluded them.
            if !provided.isEmpty {
                let offsets = Set(provided.compactMap { offsetsByID[$0.id] })
                for offset in offsets where excluded(filters[offset], at: offset) {
                    consider(entries[offset], at: offset)
                }
            }
        }
        // Live results form a small second index. Keep the
        // main one in place instead of copying every row on each partial response.
        for index in additional.indices { consider(additional[index], at: entries.count + index) }
        if limit > 128 { results.sort { $0.precedes($1) } }
        return results.prefix(limit).map { result in
            if result.index < entries.count {
                return refreshed[result.index] ?? entries[result.index].item
            }
            return additional[result.index - entries.count].item
        }
    }

    private func popular(usage: SearchUsage, source: SearchSource?, limit: Int) -> [SearchItem] {
        var results: [SearchItem] = []
        for id in usage.quickIDs {
            guard let index = offsetsByID[id] else { continue }
            let row = entries[index]
            if let source, source != row.item.source { continue }
            results.append(row.item)
            if results.count == limit { return results }
        }
        let quick = Set(results.map(\.id))
        let opened = usage.openedIDs.compactMap { id -> RankedEntry? in
            guard !quick.contains(id) else { return nil }
            guard let index = offsetsByID[id] else { return nil }
            let item = entries[index].item
            if let source, source != item.source { return nil }
            return RankedEntry(index: index, tier: .strong, opens: usage.openCount(for: item), quality: 0)
        }.sorted { $0.precedes($1) }
        results += opened.prefix(limit - results.count).map { entries[$0.index].item }
        if results.count == limit { return results }

        let shown = Set(results.map(\.id))
        for entry in entries {
            if let source, source != entry.item.source { continue }
            if shown.contains(entry.item.id) { continue }
            results.append(entry.item)
            if results.count == limit { break }
        }
        return results
    }

    // The caller checks that the prefix fits in the current word or title.
    // Compare in place without constructing slices in either scoring pass.
    @inline(__always)
    private static func matchesPrefix(_ letters: [UInt32], at start: Int, _ prefix: [UInt32]) -> Bool {
        for index in prefix.indices where letters[start + index] != prefix[index] { return false }
        return true
    }

    // Track ordered word prefixes with zero or one correction. The two
    // cursors let "proejct sche" and "proj scheduel" work without trying
    // every possible split, or building an edit-distance matrix per title.
    private static func correction(_ entry: Entry, words: [[UInt32]], eligible: [Bool], length: Int) -> Int? {
        guard entry.wordOffsets.count >= words.count, entry.compact.count + 1 >= length else { return nil }
        var exact = 0
        var corrected = 0
        for (position, start) in entry.wordOffsets.enumerated() {
            let end = position + 1 < entry.wordOffsets.count ? entry.wordOffsets[position + 1] : entry.compact.count
            let count = end - start
            if corrected > 0, count >= words[corrected].count,
               matchesPrefix(entry.compact, at: start, words[corrected]) {
                corrected += 1
            }
            let word = words[exact]
            if count >= word.count, matchesPrefix(entry.compact, at: start, word) {
                exact += 1
                if exact == words.count { return nil } // Already a direct title match.
            } else if exact >= corrected, eligible[exact],
                      oneEdit(entry.compact, at: start, count: count, query: word) {
                corrected = exact + 1
            }
            if corrected == words.count {
                return 200 - min(100, position) - min(100, abs(entry.compact.count - length))
            }
        }
        return nil
    }

    @inline(__always)
    private static func oneEdit(_ title: [UInt32], at start: Int, count: Int, query: [UInt32]) -> Bool {
        guard abs(count - query.count) <= 1, (97...122).contains(title[start]) else { return false }
        var i = 0
        while i < min(count, query.count), title[start + i] == query[i] { i += 1 }
        // Four-letter words allow only an adjacent swap, never a loose
        // substitution or deletion that would swamp short abbreviations.
        if query.count == 4 {
            guard count == 4, i + 1 < 4, title[start + i] == query[i + 1],
                  title[start + i + 1] == query[i] else { return false }
        }
        var q = i, t = i
        if count == query.count {
            guard i < count else { return false }
            q += 1
            t += 1
            if q < count, title[start + i] == query[q], title[start + t] == query[i] {
                q += 1
                t += 1
            }
        } else if count > query.count {
            t += 1
        } else {
            q += 1
        }
        while q < query.count, title[start + t] == query[q] { q += 1; t += 1 }
        return q == query.count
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

    @inline(__always)
    private static func wordQuality(prefix: Bool, extra: Int) -> Int {
        (prefix ? 500 : 300) - extra
    }

    @inline(__always)
    private static func match(_ entry: Entry, words: [[UInt32]], compact: [UInt32]) -> (MatchTier, Int)? {
        guard compact.count <= entry.compact.count else { return nil }
        let extra = min(entry.compact.count - compact.count, 100)
        if matchesPrefix(entry.compact, at: 0, compact) {
            if extra == 0 { return (.exact, 0) }
            if extra == Int(entry.extensionLength) { return (.filename, 0) }
            return (.strong, wordQuality(prefix: true, extra: extra))
        }
        if compact.count == 1, let first = compact.first {
            if entry.wordOffsets.contains(where: { entry.compact[$0] == first }) { return (.strong, wordQuality(prefix: false, extra: extra)) }
            guard let offset = entry.compact.firstIndex(of: first) else { return nil }
            return (.fuzzy, 400 - min(offset, 100) - extra)
        }
        // Initials are already present at every word offset.
        if compact.count <= entry.wordOffsets.count,
           compact.indices.allSatisfy({ entry.compact[entry.wordOffsets[$0]] == compact[$0] }) {
            return (.strong, (entry.wordOffsets.count == compact.count ? 400 : 350) - extra)
        }

        var nextWord = 0
        for (position, start) in entry.wordOffsets.enumerated() {
            let queryWord = words[nextWord]
            let end = position + 1 < entry.wordOffsets.count ? entry.wordOffsets[position + 1] : entry.compact.count
            guard queryWord.count <= end - start, matchesPrefix(entry.compact, at: start, queryWord) else { continue }
            nextWord += 1
            if nextWord == words.count { return (.strong, wordQuality(prefix: false, extra: extra)) }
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

    // A punctuation query has no letters for the usual mask. Normalize
    // canonical equivalents and verify possible matches with String.contains.
    // Keep the lower 16 bits for ASCII punctuation. Use the upper 16 for
    // UTF-8 byte patterns so a single emoji needn't scan every accented title.
    static func symbols(_ text: String) -> UInt32 {
        let normalized = text.utf8.allSatisfy { $0 < 128 } ? text : text.decomposedStringWithCanonicalMapping
        var mask: UInt32 = 0
        for byte in normalized.utf8 {
            switch byte {
            case 0...32, 48...57, 65...90, 97...122: continue
            case 128...255: mask |= 1 << (16 + (byte & 15))
            default: mask |= 1 << (byte & 15)
            }
        }
        return mask
    }

    static func mask(of letters: [UInt32]) -> UInt64 {
        var mask: UInt64 = 0
        for letter in letters {
            switch letter {
            case 97...122: mask |= 1 << (letter - 97)
            case 48...57: mask |= 1 << (letter - 48 + 26)
            // Collisions only cause an extra comparison, never a missed title.
            default: mask |= 1 << (36 + (letter % 28))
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

/// Cache only the first window of local matches, never remote responses
/// or a second copy of the full catalog.
struct LauncherRanking {
    // Resolve IDs against the current index on every refresh. A full page
    // of favorites and recents never needs to sort the learning history.
    private var savedHomeIDs: [String]?

    mutating func home(visible: ([SearchItem]) -> [SearchItem] = { $0 }) -> [SearchItem] {
        guard index.count > 0 else { return [] }
        let limit = SearchIndex.defaultLimit
        let quick = usage.quickIDs
        var rows = quick.compactMap { index.item(withID: $0) }
        var displayed = visible(rows)
        guard displayed.count < limit else { return Array(displayed.prefix(limit)) }
        if savedHomeIDs == nil { savedHomeIDs = usage.learnedHomeIDs(excluding: quick) }
        guard let savedHomeIDs, !savedHomeIDs.isEmpty else { return displayed }
        // A stale or duplicated target shouldn't leave a hole in the page.
        var remaining = savedHomeIDs.makeIterator()
        var batch = limit
        while displayed.count < limit {
            let count = rows.count
            while rows.count - count < batch, let id = remaining.next() {
                if let item = index.item(withID: id) { rows.append(item) }
            }
            guard rows.count > count else { break }
            displayed = visible(rows)
            batch *= 2
        }
        return Array(displayed.prefix(limit))
    }

    /// Preserve the highlighted row under a finger when a provider finishes.
    /// A new keystroke or a resolved abbreviation always gets fresh ranking.
    static func stabilize(_ rows: [SearchItem], keeping id: String?, old: [SearchItem],
                          learned: String?) -> [SearchItem] {
        guard let id, learned == nil, let before = old.firstIndex(where: { $0.id == id }),
              let after = rows.firstIndex(where: { $0.id == id }), before != after else { return rows }
        var result = rows
        let row = result.remove(at: after)
        result.insert(row, at: min(before, result.count))
        return result
    }

    private struct Key: Hashable {
        let text: String
        let source: SearchSource?
        let fullText: Bool
    }

    var index = SearchIndex(items: []) { didSet { recent.removeAll(keepingCapacity: true) } }
    var usage = SearchUsage() {
        didSet {
            savedHomeIDs = nil
            recent.removeAll(keepingCapacity: true)
        }
    }
    private var recent: [(key: Key, rows: [SearchItem])] = []

    mutating func search(
        _ query: String, source: SearchSource? = nil, fullText: Bool = false,
        contentMatches: [SearchItem] = [], indexedTitleMatches: [SearchItem] = [],
        retaining id: String? = nil,
        visible: ([SearchItem]) -> [SearchItem] = { $0 }
    ) -> [SearchItem] {
        let key = Key(text: query.trimmingCharacters(in: .whitespacesAndNewlines), source: source, fullText: fullText)
        let base: [SearchItem]
        if let position = recent.lastIndex(where: { $0.key == key }) {
            base = recent[position].rows
            if position != recent.count - 1 {
                let hit = recent.remove(at: position)
                recent.append(hit)
            }
        } else {
            base = index.search(query, usage: usage, source: source, fullText: fullText)
            if query.utf8.count <= 256 {
                if recent.count == 24 { recent.removeFirst() }
                recent.append((key, base))
            }
        }
        var rows = base
        if !indexedTitleMatches.isEmpty || (fullText && !contentMatches.isEmpty) {
            rows = index.search(query, usage: usage, source: source, fullText: fullText,
                                contentMatches: contentMatches, indexedTitleMatches: indexedTitleMatches,
                                rescoring: base)
        }

        // Recheck just the selected ID if a late batch pushed it past the cutoff.
        // Reserve it before coalescing so a duplicate can't change the handoff.
        let limit = SearchIndex.defaultLimit
        var retained: SearchItem?
        if let id, rows.count == limit, !rows.contains(where: { $0.id == id }) {
            let current = index.item(withID: id)
            let candidate = SearchIndex(items: current.map { [$0] } ?? [])
            retained = candidate.search(query, usage: usage, source: source, fullText: fullText,
                                        contentMatches: contentMatches.filter { $0.id == id },
                                        indexedTitleMatches: indexedTitleMatches.filter { $0.id == id }).first
        }

        // Only grow the window when hidden providers or duplicate links used
        // up slots. The common case remains one bounded, cached search.
        var window = limit
        while true {
            let exhausted = rows.count < window
            if let retained, !rows.contains(where: { $0.id == retained.id }) { rows.append(retained) }
            let displayed = visible(rows)
            if exhausted || displayed.count >= limit {
                guard displayed.count > limit else { return displayed }
                var result = Array(displayed.prefix(limit))
                if let id, let match = displayed.dropFirst(limit).first(where: { $0.id == id }) {
                    result[limit - 1] = match
                }
                return result
            }
            window *= 2
            rows = index.search(query, usage: usage, source: source, limit: window, fullText: fullText,
                                contentMatches: contentMatches, indexedTitleMatches: indexedTitleMatches)
        }
    }
}
