import Foundation

// A repeatable, optimized-build check of the in-memory path. No network,
// provider, Spotlight or UI time is included. Timing is diagnostic only.
@main
struct Benchmark {
    static func main() throws {
        print(try SearchReliability.verify())
        let names = ["Quarterly Budget", "Annual Report", "Engineering Notes", "Project Schedule",
                     "Photos", "Contracts", "Meeting Minutes", "Study Results", "Deployment Plan", "Invoice"]
        let rows = (0..<50_000).map { n in
            SearchItem(id: "drive:sample:\(n)", title: "\(names[n % names.count]) \(n).pdf",
                       detail: "Folder \(n % 100)", url: nil, source: .drive, icon: "doc")
        }
        let start = Date()
        let index = SearchIndex(items: rows)
        let build = -start.timeIntervalSinceNow
        let keys = ["a", "ar", "ann", "ann rep", "pr", "i", "mm", "ps", "dn", "2048", "zz", "qb", "qbu", "mr",
                    "budget", "budegt", "deplyment", "schxdule", "engigneering", "contracts", "missing",
                    "quar budegt", "proejct sche", "meting minutes", "proj schxdule", "ann repotr"]
        var usage = SearchUsage()
        usage.recordOpen(rows[49_999], query: "ar")
        usage.setFavorite(true, for: rows[49_990])
        precondition(index.search("budegt", usage: usage).first == rows[49_990])
        precondition(index.search("ar", usage: usage).first == rows[49_999])
        var times = [Double]()
        var matches = 0
        for _ in 0..<12 {
            for key in keys {
                let before = DispatchTime.now().uptimeNanoseconds
                let result = index.search(key, usage: usage)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1_000_000)
                matches += result.count
            }
        }
        times.sort()
        print(String(format: "Keyline benchmark | %d titles | build %.2f s | %d queries | median %.2f ms | p95 %.2f ms | %d matches",
                     rows.count, build, times.count, times[times.count / 2], times[times.count * 95 / 100], matches))

        // Reusing uneven source indexes is the common refresh path. Keep
        // preparation outside the measurement, and check against a fresh build.
        let ranges = [0..<30_000, 30_000..<32_000, 32_000..<40_000, 40_000..<42_000,
                      42_000..<47_000, 47_000..<47_500, 47_500..<48_500]
        let prepared = ranges.map { SearchIndex(items: Array(rows[$0])) }
        let local = Array(rows[48_500...])
        var refresh: [Double] = []
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            let rebuilt = SearchIndex(items: local, reusing: prepared)
            refresh.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            precondition(rebuilt.count == index.count)
            for key in ["", "ann rep", "mm", "invoice 2049", "budegt"] {
                precondition(rebuilt.search(key, usage: usage) == index.search(key, usage: usage))
            }
        }
        print(String(format: "Keyline index refresh | 7 prepared sources + local titles | median %.2f ms",
                     refresh.sorted()[refresh.count / 2]))

        // Exercise the same cache and merge path as the two native launchers.
        // Compare every ID with a fresh scan before measuring the faster path.
        var ranking = LauncherRanking()
        ranking.index = index
        ranking.usage = usage
        let late = (0..<64).map { n in
            SearchItem(id: "spotlight:sample:\(n)", title: "\(names[n % names.count]) \(n).txt",
                       detail: "Example", url: nil, source: .files, icon: "doc")
        }
        for key in keys {
            let expected = index.search(key, usage: usage, limit: rows.count)
            precondition(ranking.search(key) == Array(expected.prefix(32)))
            let merged = index.search(key, usage: usage, limit: rows.count, indexedTitleMatches: late)
            precondition(ranking.search(key, indexedTitleMatches: late) == Array(merged.prefix(32)))
        }
        // The full corpus exceeds the launcher's 24-query cache. Measure
        // backspacing and late arrivals in an active search independently
        // from cycling through a set too large to retain.
        let active = Array(keys.prefix(14))
        for key in active { _ = ranking.search(key) }
        for (label, queries, arrivals) in [("repeat", active, [SearchItem]()),
                                           ("merge 64 arriving hits", active, late),
                                           ("cycle beyond cache", keys, [SearchItem]())] {
            var samples: [Double] = []
            var hits = 0
            for _ in 0..<12 {
                for key in queries {
                    let before = DispatchTime.now().uptimeNanoseconds
                    let result = ranking.search(key, indexedTitleMatches: arrivals)
                    samples.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1_000_000)
                    hits += result.count
                }
            }
            samples.sort()
            let median = samples[samples.count / 2]
            let p95 = samples[samples.count * 95 / 100]
            print(String(format: "Keyline \(label) benchmark | median %.5f ms | p95 %.5f ms | %d matches", median, p95, hits))
        }

        // Clearing the field should cost about the same after years of use.
        let learned = 10_000
        var history = SearchUsage()
        for n in 0..<learned { history.recordOpen(rows[n], query: "File \(n)") }
        history.setFavorite(true, for: rows[3])
        ranking.usage = history
        var homeTimes: [Double] = []
        for _ in 0..<31 {
            let before = DispatchTime.now().uptimeNanoseconds
            let home = ranking.home()
            homeTimes.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1_000_000)
            precondition(home.first == rows[3] && home.count == 32)
        }
        homeTimes.sort()
        print(String(format: "Keyline home | %d learned queries | median %.4f ms | p95 %.4f ms",
                     learned, homeTimes[15], homeTimes[29]))
    }
}
