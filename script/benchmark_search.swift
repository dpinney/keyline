import Foundation

// A repeatable, optimized-build check of the in-memory path. No network,
// provider, Spotlight or UI time is included. Timing is diagnostic only.
@main
struct Benchmark {
    static func main() {
        let names = ["Quarterly Budget", "Annual Report", "Engineering Notes", "Project Schedule",
                     "Photos", "Contracts", "Meeting Minutes", "Study Results", "Deployment Plan", "Invoice"]
        let rows = (0..<50_000).map { n in
            SearchItem(id: "drive:sample:\(n)", title: "\(names[n % names.count]) \(n).pdf",
                       detail: "Folder \(n % 100)", url: nil, source: .drive, icon: "doc")
        }
        let start = Date()
        let index = SearchIndex(items: rows)
        let build = -start.timeIntervalSinceNow
        let keys = ["a", "ar", "ann", "ann rep", "pr", "i", "mm", "ps", "dn", "2048", "zz", "qb", "qbu", "mr"]
        var usage = SearchUsage()
        usage.recordOpen(rows[49_999], query: "ar")
        precondition(index.search("ar", usage: usage).first == rows[49_999])
        var times = [Double]()
        var matches = 0
        var timed = [String: [Double]]()
        for _ in 0..<12 {
            for key in keys {
                let before = DispatchTime.now().uptimeNanoseconds
                let result = index.search(key, usage: usage)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1_000_000)
                timed[key, default: []].append(times.last!)
                matches += result.count
            }
        }
        times.sort()
        for k in keys { print("Timing", k, timed[k]!.sorted()[6]) }
        print(String(format: "Keyline benchmark | %d titles | build %.2f s | %d queries | median %.2f ms | p95 %.2f ms | %d matches",
                     rows.count, build, times.count, times[times.count / 2], times[times.count * 95 / 100], matches))
    }
}
