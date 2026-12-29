import Foundation

/// Merge current Safari databases in memory, retaining the latest visit per URL.
struct SafariHistorySource: Sendable {
    static let maxRows = 20_000

    struct Visit {
        let url: String
        let title: String?
        let lastVisitMicroseconds: Int64
    }

    func merge(_ rows: [Visit], into byURL: inout [String: Record]) throws {
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            let visited = row.lastVisitMicroseconds
            guard visited >= 0, let url = SafariPage.url(row.url) else { continue }
            let key = url.absoluteString
            let title = row.title.map { value in
                value.prefix(512).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            } ?? ""
            if let existing = byURL[key],
               (existing.lastVisitMicroseconds > visited ||
                (existing.lastVisitMicroseconds == visited && existing.title >= title)) {
                continue
            }
            byURL[key] = Record(url: url, title: title, lastVisitMicroseconds: visited)
            if byURL.count >= Self.maxRows * 2 {
                byURL = Dictionary(uniqueKeysWithValues: mostRecent(byURL).map { ($0.url.absoluteString, $0) })
            }
        }
    }

    func mostRecent(_ records: [String: Record]) -> [Record] {
        Array(records.values.sorted { lhs, rhs in
            if lhs.lastVisitMicroseconds != rhs.lastVisitMicroseconds {
                return lhs.lastVisitMicroseconds > rhs.lastVisitMicroseconds
            }
            return lhs.url.absoluteString < rhs.url.absoluteString
        }.prefix(Self.maxRows))
    }

    func searchItems(from records: [Record]) -> [SearchItem] {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return records.map { record in
            let url = record.url
            let host = url.host ?? url.absoluteString
            let path = url.path == "/" ? "" : url.path
            let date = Date(timeIntervalSince1970: Double(record.lastVisitMicroseconds) / 1_000_000)
            return SearchItem(
                id: "safari:" + SafariPage.stableID(for: url.absoluteString),
                title: record.title.isEmpty ? String((host + path).prefix(160)) : record.title,
                detail: String((host + path).prefix(100)) + " · " + formatter.string(from: date),
                url: url,
                source: .safari,
                icon: "safari",
                keywords: [host, url.absoluteString]
            )
        }
    }

    struct Record {
        let url: URL
        let title: String
        let lastVisitMicroseconds: Int64
    }
}
