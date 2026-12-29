import Foundation

/// Compiled into the iPhone test runner and the Mac benchmark only. Keep this
/// independent of the app's database, network clients and user preferences.
enum SearchReliability {
    struct Sample: Decodable {
        let source: SearchSource
        let title: String
    }

    enum Failure: Error { case incomplete, unexpected, duplicate, stale, input }
    private static let sources: [SearchSource] = [.drive, .mail, .files, .calendar, .contacts, .reminders]

    private static func row(_ id: String, _ title: String, _ source: SearchSource = .drive) -> SearchItem {
        SearchItem(id: id, title: title, detail: "", url: nil, source: source, icon: "doc")
    }

    private static func catalog(_ count: Int) -> [SearchItem] {
        let stems = ["Quarterly Budget", "Field Notes", "Annual Report", "Minutes", "Budget Forecast",
                     "Project Schedule", "Meeting Recap", "Survey", "Contract", "Invoice"]
        let tail: [SearchSource] = [.mail, .files, .calendar, .contacts, .reminders]
        return (0..<count).map { i in
            let source: SearchSource = i % 100 < 93 ? .drive : tail[i % tail.count]
            let name = i % 100 == 95 ? "Re: Budget" : "\(stems[i % stems.count]) \(i)"
            return row("fixture-\(i)", name, source)
        }
    }

    /// Include an unindexed shared file, repeated subjects, collisions across
    /// sources, an offline title, a rename and a keyword-only body match.
    static func verify(size: Int = 100_000) throws -> String {
        let drive = row("drive:test:1", "Juniper Ledger")
        let mail = row("fastmail:test:1", "Juniper Ledger", .mail)
        let file = row("file:1", "Résumé Orchard.pdf", .files)
        let calendar = row("calendar:1", "Cedar Review", .calendar)
        let person = row("contact:1", "Zoë Marlow", .contacts)
        let task = row("reminder:server:1", "Renew passport", .reminders)
        let symbol = row("drive:test:3", "Revenue + Expenses")
        var body = row("file:2", "Unrelated Notes.txt", .files)
        body.keywords = ["Thistledown"]
        let shared = row("drive:test:2", "Juniper Ledger Archive")
        let older = row("fastmail:test:2", "Juniper Ledger", .mail)
        let rename = row(drive.id, "Juniper Ledger Final")
        let fixtures = [drive, mail, file, calendar, person, task, symbol, body]
        let data = catalog(size - fixtures.count) + fixtures
        let start = DispatchTime.now().uptimeNanoseconds
        let index = SearchIndex(items: data)
        let buildTime = elapsed(start)
        var ranking = LauncherRanking()
        ranking.index = index
        var timings: [Double] = []
        var checked = 0, expected = 0
        func check(_ query: String, _ filter: SearchSource?, _ wanted: [SearchItem],
                   live: [SearchItem] = [], fullText: Bool = false) throws {
            let before = DispatchTime.now().uptimeNanoseconds
            let result = ranking.search(query, source: filter, fullText: fullText,
                                        contentMatches: fullText ? live : [], indexedTitleMatches: fullText ? [] : live)
            timings.append(elapsed(before))
            let ids = Set(result.map(\.id))
            guard ids.count == result.count else { throw Failure.duplicate }
            guard Set(wanted.map(\.id)).isSubset(of: ids) else { throw Failure.incomplete }
            guard result.count == wanted.count else { throw Failure.unexpected }
            guard Set(wanted) == Set(result) else { throw Failure.stale }
            checked += 1
            expected += wanted.count
        }
        try check("juniper ledger", nil, [drive, mail])
        try check("juniper ledger", .drive, [drive])
        try check("juniper ledger", .mail, [mail])
        try check("juniper ledger", nil, [drive, mail, shared, older], live: [shared, drive, older, mail])
        try check("juniper ledger", .mail, [mail, older], live: [older, mail, older])
        try check("juniper ledger", .drive, [rename, shared], live: [rename, shared])
        try check("juniper ledger", .drive, [drive])
        try check("resume orchard", .files, [file])
        try check("cedar review", .calendar, [calendar])
        try check("zoe marlow", .contacts, [person])
        try check("renew pass", .reminders, [task])
        try check("+", nil, [symbol])
        try check("thistledown", nil, [])
        try check("thistledown", .files, [body], fullText: true)
        try check("thistledown", .mail, [older], live: [older], fullText: true)
        try check("thistledown", nil, [])
        try check("cedar review", .mail, [])
        let summary = "Keyline reliability | \(size) titles | \(checked) checks | \(expected) expected hits | 0 missing, extra or duplicate"
        return summary + String(format: " | build %.1f ms | p95 %.3f ms", buildTime, p95(timings))
    }

    private static func elapsed(_ start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    private static func p95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.sorted()[Int(ceil(Double(values.count) * 0.95)) - 1]
    }

    #if KEYLINE_REPLAY
    // JSON lines arrive over stdin. Only aggregate counts and timings leave
    // this process, even for malformed input. Never use provider IDs.
    static func replay() throws {
        var rows = [SearchItem]()
        let decoder = JSONDecoder()
        while let line = readLine(), !line.isEmpty {
            guard rows.count < 10_000, line.utf8.count <= 16_384,
                  let sample = try? decoder.decode(Sample.self, from: Data(line.utf8)),
                  sources.contains(sample.source) else { throw Failure.input }
            let title = sample.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { rows.append(row("sample-\(rows.count)", title, sample.source)) }
        }
        guard !rows.isEmpty else { throw Failure.input }
        let index = SearchIndex(items: catalog(100_000 - rows.count) + rows)
        for source in sources {
            let group = rows.filter { $0.source == source }
            if group.isEmpty { continue }
            var seen = Set<String>()
            let unique = group.filter { seen.insert($0.title).inserted }
            var times: [Double] = []
            var found = 0, first = 0
            for item in unique {
                let start = DispatchTime.now().uptimeNanoseconds
                let results = index.search(item.title, source: source)
                times.append(elapsed(start))
                if results.contains(where: { $0.title == item.title }) { found += 1 }
                if results.first?.title == item.title { first += 1 }
            }
            let counts = "\(source.rawValue) rows=\(group.count) distinct=\(unique.count) top1=\(first) top32=\(found)"
            print(counts + String(format: " p95_ms=%.3f", p95(times)))
        }
    }
    #endif
}

#if KEYLINE_REPLAY
@main
struct LocalReplay {
    static func main() {
        do {
            if CommandLine.arguments.contains("--samples") { try SearchReliability.replay() }
            else { print(try SearchReliability.verify()) }
        } catch {
            print("Search verification failed: \(error)")
            exit(1)
        }
    }
}
#endif
