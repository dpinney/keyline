import Foundation

/// The app publishes a short-lived copy. The keyboard only reads it, even
/// during insertion. Progress lives in the keyboard process, never in a host.
struct KeyboardPasteQueue: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let id: UUID
        let token: UUID
        let text: String
        let expires: Date
    }

    static let capacity = 100
    static let byteLimit = 512_000
    static let lifetime: TimeInterval = 600
    let entries: [Entry]

    init(_ rows: [(UUID, String, Date)] = [], previous: Self? = nil, now: Date = Date()) {
        let old = Dictionary((previous?.entries ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UUID>()
        var result: [Entry] = []
        for (id, text, expiry) in rows {
            guard expiry > now, Engine.validText(text), seen.insert(id).inserted else { continue }
            let prior = old[id].flatMap { $0.text.utf8.elementsEqual(text.utf8) ? $0 : nil }
            let deadline = min(prior?.expires ?? now.addingTimeInterval(Self.lifetime), expiry)
            // Expired rows serve as tombstones in app memory so a later edit to
            // another queue item cannot make them available on the keyboard again.
            result.append(Entry(id: id, token: prior?.token ?? UUID(), text: text, expires: deadline))
            if result.count == Self.capacity { break }
        }
        entries = result
    }

    private static func location(_ index: URL) -> URL {
        index.deletingLastPathComponent().appendingPathComponent("keyboard-paste-queue.plist")
    }

    func publish(by index: URL, now: Date = Date()) throws {
        let url = Self.location(index)
        let active = entries.filter { $0.expires > now }
        if active.isEmpty {
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { }
            return
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(active)
        guard bytes.count <= Self.byteLimit else { throw Engine.Problem.invalidCatalog }
        try Catalog.writeProtected(bytes, to: url)
    }

    static func snapshot(by index: URL) throws -> Data? {
        do { return try Catalog.readLimited(location(index), limit: byteLimit) }
        catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile { return nil }
    }

    static func decode(_ data: Data?) throws -> [Entry] {
        guard let data else { return [] }
        guard data.count <= byteLimit else { throw Engine.Problem.invalidCatalog }
        let rows = try PropertyListDecoder().decode([Entry].self, from: data)
        guard rows.count <= capacity, Set(rows.map(\.id)).count == rows.count,
              Set(rows.map(\.token)).count == rows.count,
              rows.allSatisfy({ Engine.validText($0.text) && $0.expires.timeIntervalSinceReferenceDate.isFinite })
        else { throw Engine.Problem.invalidCatalog }
        return rows
    }
}

/// Do not carry any clip text across launches. A replacement or requeued clip
/// gets a fresh token so an old tap cannot insert the replacement.
struct KeyboardQueueCursor {
    private var consumed = Set<UUID>()

    mutating func next(in rows: [KeyboardPasteQueue.Entry], now: Date = Date()) -> KeyboardPasteQueue.Entry? {
        consumed.formIntersection(rows.map(\.token))
        return rows.first { $0.expires > now && !consumed.contains($0.token) }
    }

    mutating func take(_ token: UUID, in rows: [KeyboardPasteQueue.Entry], now: Date = Date()) -> String? {
        guard let next = next(in: rows, now: now), next.token == token else { return nil }
        consumed.insert(token)
        return next.text
    }
}
