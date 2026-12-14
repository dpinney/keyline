import Foundation
@main enum Check {
    static func main() {
        let names = ["Annual Report", "A Research File", "A R", "Alpha Atlas", "A-B-C-D", "REoptModel", "Zoom",
                     "Project Schedule", "M Report", "Monthly Report", "Study Results", "Energy Model Δ",
                     "My Report Backup", "MicroGridNotes", "Café Étude", "東京 電力", "İstanbul", "X+Y",
                     "FY2026 Q1", "📌", "REopt Plan", "1 Test", "99 Bottles", "A-R-B-C", "대만", "Résumé", "#maybee"]
        var rows = [SearchItem]()
        for n in 0..<3000 {
            let source: SearchSource = n % 5 == 0 ? .files : .drive
            let title = "\(names[n % names.count]) \(n) \(names[(n * 31 + 7) % names.count]).pdf"
            rows.append(SearchItem(id: "drive:\(n)", title: title, detail: "detail", url: nil,
                                   source: source, icon: "doc", keywords: n % 8 == 0 ? ["signature", "東京"] : nil))
        }
        var usage = SearchUsage()
        for n in stride(from: 1, to: rows.count, by: 19) {
            usage.recordOpen(rows[n], query: "\(n)")
            if n % 3 == 0 { usage.recordOpen(rows[n], query: "x\(n)") }
        }
        usage.setPreferred(rows[12], for: "mr")
        usage.setPreferred(rows[444], for: "mr", source: .drive)
        let remote = SearchItem(id:"remote", title:"Monthly Reading", detail:"", url:nil,source:.files, icon:"doc")
        let index = SearchIndex(items: rows)
        let keys = ["", "a", "ar", "a r", "a r b", "arb", "ad", "art", "aa", "ab", "abc", "abcd", "ann", "ann rep", "annr", "b", "bc", "ps", "pr", "d", "z", "1", "19", "FY2", "2026", "99b", "mr", "m r", "m2", "rs", "sr", "mg", "mg n", "mgn", "mi", "MIG", "rr", "reop", "Istanbul", "cafe", "東京", "東電", "Δ", "É", "대만", "📌", "#maybee", "#", "zz", "sig", "x y", "xa", "p", "ym", "a1", "mq", "ea"]
        for query in keys {
            for source in [nil, SearchSource.drive, .files] {
                for full in [false,true] {
                    for limit in [1, 32, 128, 3000] {
                        let matches = index.search(query, usage: usage, source: source, limit: limit, fullText: full, contentMatches: [rows[2301],remote], indexedTitleMatches: [rows[181], remote])
                        print(matches.map(\.id).joined(separator: ","))
                    }
                }
            }
        }
    }
}