import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Store action fingerprints, never names, addresses or the selected item's text.
struct DestinationHistory: Codable, Sendable {
    private enum Family: String, Codable, Sendable {
        case command, person

        init(id: String) {
            self = id.hasPrefix("contact:") ? .person : .command
        }
    }

    private struct Target: Codable, Hashable, Sendable {
        let family: Family
        let digest: Data
    }

    private static let window = 12
    private static let maximumSuggestions = 3
    private var recent: [String: [Target]] = [:]

    var isEmpty: Bool { recent.isEmpty }

    // A folder, a document and a web link have different useful actions.
    // Never make a subject key from a filename, message or recipient.
    static func subject(_ item: SearchItem) -> String {
        switch item.source {
        case .drive: item.source.rawValue + (item.isFolder ? ".folder" : ".document")
        default: item.source.rawValue
        }
    }

    #if canImport(CryptoKit)
    static func fingerprint(_ id: String) -> Data {
        Data(SHA256.hash(data: Data(id.utf8)))
    }
    #endif

    mutating func record(_ id: String, for subject: String, fingerprint: (String) -> Data) {
        let target = Target(family: Family(id: id), digest: fingerprint(id))
        var history = recent[subject] ?? []
        history.insert(target, at: 0)
        recent[subject] = Array(history.prefix(Self.window))
    }

    /// Resolve all suggestions from the current compatibility list. A learned
    /// address always leads back to the parent, never to its value.
    func suggestions(for subject: String, candidates: [SearchItem],
                     fingerprint: (String) -> Data) -> [SearchItem] {
        guard let history = recent[subject], history.count >= 2 else { return [] }
        var scores: [Target: Int] = [:]
        for (age, target) in history.prefix(Self.window).enumerated() {
            // A repeat is worth more than recency. Break ties by most recent use.
            if let prior = scores[target] { scores[target] = prior + Self.window }
            else { scores[target] = Self.window - age }
        }
        let frequent = scores.filter { $0.value > Self.window }
        guard !frequent.isEmpty else { return [] }
        let families = Set(frequent.keys.map(\.family))
        var found: [Target: SearchItem] = [:]
        for row in candidates {
            let family = Family(id: row.id)
            guard families.contains(family) else { continue }
            let key = Target(family: family, digest: fingerprint(row.id))
            if frequent[key] != nil { found[key] = row }
            if found.count == frequent.count { break }
        }
        let ranked = frequent.sorted { $0.value > $1.value }.compactMap { found[$0.key] }
        return Array(ranked.prefix(Self.maximumSuggestions))
    }

    static func presenting(_ suggestions: [SearchItem], before defaults: [SearchItem]) -> [SearchItem] {
        guard !suggestions.isEmpty else { return defaults }
        let ids = Set(suggestions.map(\.id))
        return suggestions + defaults.filter { !ids.contains($0.id) }
    }

    private static let key = "tabHistory.v2"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key), data.count < 32_768,
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if isEmpty {
            defaults.removeObject(forKey: Self.key)
            // Clear history also covers suggestions saved before the v2 format.
            defaults.removeObject(forKey: "tabHistory.v1")
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

extension SendChoice.Action {
    func suggestedID(rowID: String, originID: String) -> String? {
        switch self {
        case .contacts, .subject: nil
        case .address(let person, _), .person(let person):
            person.id == originID ? "send:write" : person.id
        case .plan(let kind): "send:" + kind.rawValue
        default: rowID
        }
    }
}
