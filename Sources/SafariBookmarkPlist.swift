import Foundation

/// Safari keeps bookmarks, the Reading List and special menu entries in one tree.
enum SafariBookmarkPlist {
    private enum Failure: LocalizedError {
        case invalid, tooLarge

        var errorDescription: String? {
            switch self {
            case .invalid: "Choose a valid Safari Bookmarks.plist file."
            case .tooLarge: "The Safari bookmark library is too large or deeply nested."
            }
        }
    }

    static func parse(_ data: Data) throws -> [SafariBookmarkSource.Entry] {
        try Task.checkCancellation()
        guard data.count <= 32 * 1_024 * 1_024 else { throw Failure.tooLarge }
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let root = plist as? [String: Any],
              root["WebBookmarkType"] as? String == "WebBookmarkTypeList" ||
                (root["WebBookmarkType"] == nil && root["WebBookmarkFileVersion"] is NSNumber),
              let children = root["Children"] as? [Any] else { throw Failure.invalid }

        var remaining = 100_000
        var entries: [SafariBookmarkSource.Entry] = []
        func visit(_ nodes: [Any], depth: Int, folders: [String]) throws {
            guard depth < 64, nodes.count <= remaining else { throw Failure.tooLarge }
            remaining -= nodes.count
            for (index, value) in nodes.enumerated() {
                if index.isMultiple(of: 128) { try Task.checkCancellation() }
                guard let node = value as? [String: Any],
                      let type = node["WebBookmarkType"] as? String else { throw Failure.invalid }
                // ReadingListNonSync also appears on ordinary bookmarks.
                let identifier = label(node["WebBookmarkIdentifier"]).lowercased()
                guard node["ReadingList"] == nil, identifier != "com.apple.readinglist",
                      identifier != "history", identifier != "com.apple.history" else { continue }
                let title = label(node["Title"])
                switch type {
                case "WebBookmarkTypeList":
                    let key = title.lowercased()
                    guard key != "com.apple.readinglist", key != "com.apple.history" else { continue }
                    // Empty Safari folders can omit Children entirely.
                    guard let raw = node["Children"] else { continue }
                    guard let nested = raw as? [Any] else { throw Failure.invalid }
                    var folder = title
                    if depth == 0 {
                        if key == "bookmarksbar" || identifier == "bookmarksbar" { folder = "Favorites" }
                        if key == "bookmarksmenu" || identifier == "bookmarksmenu" { folder = "" }
                    }
                    let path = folder.isEmpty ? folders : folders + [folder]
                    try visit(nested, depth: depth + 1, folders: path)
                case "WebBookmarkTypeLeaf":
                    guard let url = node["URLString"] as? String, !url.isEmpty, url.utf8.count <= 8_192 else { continue }
                    let uri = node["URIDictionary"] as? [String: Any]
                    let name = title.isEmpty ? label(uri?["title"]) : title
                    entries.append(.init(title: name, url: url, folders: folders))
                default:
                    // History and other proxy entries are not saved page links.
                    continue
                }
            }
        }

        try visit(children, depth: 0, folders: [])
        return entries
    }

    private static func label(_ value: Any?) -> String {
        guard let text = value as? String else { return "" }
        return String(text.unicodeScalars.prefix(512)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
