import Foundation
@main enum Stress {
    static func main() {
        let corpus = ["Current", "FY2027", "Open", "Quarterly", "Project", "Seasonal", "Final", "Revision", "Café", "Grid", "Solar", "Load",
                      "Annual", "Report", "Distribution", "Study", "Memo", "Model", "Contract", "Plan", "Notes", "THTZ", "Launch", "Hosting", "Microgrid"]
        var rows = [SearchItem]()
        for i in 0..<100_000 {
            let left = corpus[i % 25]
            let center = corpus[(i / 25) % 25]
            let right = corpus[(i / 625) % 25]
            let suffix = ["xlsx", "docx", "pdf", "md", "txt", "png", "swift"][i % 7]
            let item = SearchItem(id: "drive:sample:\(i)", title: "\(left) \(center) \(right) \(i).\(suffix)", detail: "Folders / \(i / 100)", url: nil, source: i % 3 == 0 ? .files : .drive, icon: "doc")
            rows.append(item)
        }
        var usage = SearchUsage()
        for n in stride(from: 0, to: rows.count, by: 11) {
            usage.recordOpen(rows[n], query: "alias\(n)")
        }
        let index = SearchIndex(items: rows)
        var samples = [Double]()
        for key in ["q", "qu", "qua", "quart", "quar rep", "ar", "mr", "mg", "fy", "fy 2", "gm", "ls", "lsm", "mgs", "xx", "doc", "gr", "cg", "THTZ", "000", "mh", "420", "Load", "ov", "abc", "ZZZ", "z", "xyx", "ma", "alpha"] {
            for _ in 0..<3 {
                let start = DispatchTime.now().uptimeNanoseconds
                let results = index.search(key, usage: usage)
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                print(results.map(\.id).joined(separator: ","))
            }
        }
        samples.sort()
        let line = String(format:"Stress benchmark | %d titles | %d learned | median %.2f ms | p95 %.2f ms\n", rows.count, 9091, samples[samples.count/2], samples[samples.count*95/100])
        FileHandle.standardError.write(Data(line.utf8))
    }
}