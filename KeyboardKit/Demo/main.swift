// Synthetic terminal host. No clipboard, network or OS keyboard access.
import Foundation

var search = try Engine(data: Data(contentsOf: URL(fileURLWithPath: "Shared/fixtures.json")))
var draft = Array("AB")
var caret = 1
func insert(_ value: String) {
    draft.insert(contentsOf: value, at: caret)
    caret += value.count
    search.reset()
}

print("Local demo. Use synthetic text only. | marks the caret.")
print("Type a query, then #1 to insert result 1. Empty input clears the query.")
print("/save TEXT   /delete N   /clear   /left   /right   /date   /reset   /quit")
while true {
    let rows = search.results()
    print("Draft [\(String(draft.prefix(caret)))|\(String(draft.dropFirst(caret)))]")
    for (i, row) in rows.enumerated() {
        let preview = row.value.prefix(100).replacingOccurrences(of: "\n", with: " ↵ ")
        print("#\(i+1) \(row.kind.rawValue) · \(row.title) · \(preview)")
    }
    guard let line = readLine(), line != "/quit" else { break }
    if line.hasPrefix("#") || line.hasPrefix("/delete ") {
        let isDelete = line.hasPrefix("/delete ")
        guard let n = Int(line.dropFirst(isDelete ? 8 : 1)), n > 0, n <= rows.count else { continue }
        let item = rows[n-1]
        if isDelete { search.delete(item.id) }
        else if let value = search.take(item.id) { insert(value) }
    } else if line.hasPrefix("/save ") {
        do { try search.save(String(line.dropFirst(6))) }
        catch { print("Invalid clip.") }
    } else {
        switch line {
        case "/left": caret = max(0, caret - 1)
        case "/right": caret = min(draft.count, caret + 1)
        case "/date": insert(Engine.day())
        case "/clear": search.clearClips(); search.reset()
        case "/reset": search.reset(); draft = Array("AB"); caret = 1
        default: search.reset(); search.type(line)
        }
    }
}
