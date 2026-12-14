import Foundation

/// Safari exports Netscape bookmark HTML with unclosed DT and P elements.
/// Read just the folder and link tokens, without rendering or loading resources.
enum SafariBookmarkHTML {
    private typealias Bytes = ArraySlice<UInt8>
    private enum Capture {
        case folder(readingList: Bool)
        case link(String)
    }

    private enum Failure: LocalizedError {
        case invalid, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalid: "Choose a Safari export that contains bookmarks."
            case .tooLarge: "This bookmarks file is too large or deeply nested to import."
            }
        }
    }

    static func parse(_ data: Data) throws -> [SafariBookmarkSource.Entry] {
        try Task.checkCancellation()
        guard data.count <= 24 * 1024 * 1024 else { throw Failure.tooLarge }
        guard !data.contains(0), let html = String(data: data, encoding: .utf8) else { throw Failure.invalid }
        var input = ArraySlice(html.utf8)
        var entries: [SafariBookmarkSource.Entry] = []
        // Share each immutable path across its links. The root and menu
        // lists may not contribute a visible folder name.
        var folders: [String] = []
        var parentCounts: [Int] = []
        var pending = ""
        var ignoring: Int?
        var capture: Capture?
        var label: [UInt8] = []
        var netscape = false
        var sawList = false
        var sawItem = false
        var tags = 0
        var skip: String?

        func finish() throws {
            guard let current = capture else { return }
            capture = nil
            let title = decode(String(decoding: label, as: UTF8.self))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            label.removeAll(keepingCapacity: true)
            switch current {
            case .folder(let readingList):
                pending = readingList ? "com.apple.ReadingList" : String(title.unicodeScalars.prefix(160))
            case .link(let href):
                guard ignoring == nil, !href.isEmpty else { return }
                guard entries.count < 100_000 else { throw Failure.tooLarge }
                entries.append(.init(title: String(title.unicodeScalars.prefix(512)), url: href, folders: folders))
            }
        }

        while let start = input.firstIndex(of: 60) { // <
            tags += 1
            guard tags <= 1_000_000 else { throw Failure.tooLarge }
            if tags.isMultiple(of: 256) { try Task.checkCancellation() }
            if capture != nil, skip == nil, label.count < 8192 {
                label.append(contentsOf: input[..<start].prefix(8192 - label.count))
            }
            input = input[(start + 1)...]
            if input.starts(with: "!--".utf8) {
                guard let end = input.indices.first(where: { input[$0...].starts(with: "-->".utf8) }) else {
                    throw Failure.invalid
                }
                input = input[(end + 3)...]
                continue
            }
            // A quoted attribute may itself contain '>', e.g. an icon or a URL.
            var quote: UInt8?
            guard let end = input.firstIndex(where: { byte in
                if let active = quote {
                    if byte == active { quote = nil }
                } else if byte == 34 || byte == 39 {
                    quote = byte
                } else if byte == 62 {
                    return true
                }
                return false
            }) else { throw Failure.invalid }
            let tag = input[..<end]
            input = input[(end + 1)...]
            let key = tag.prefix { $0 > 32 }
            guard key.count <= 64 else { continue }
            let name = String(decoding: key, as: UTF8.self).lowercased()
            let attrs = tag.dropFirst(key.count)
            if let closing = skip {
                if name == closing { skip = nil }
                continue
            }
            switch name {
            case "!doctype":
                let type = attrs.drop(while: { $0 <= 32 }).prefix(while: { $0 > 32 })
                netscape = String(decoding: type.prefix(64), as: UTF8.self).lowercased() == "netscape-bookmark-file-1"
            case "script", "style": skip = "/" + name
            case "dt":
                try finish()
                sawItem = true
                pending = ""
            case "h3":
                try finish()
                capture = .folder(readingList: String(decoding: attrs, as: UTF8.self)
                    .localizedCaseInsensitiveContains("com.apple.ReadingList"))
            case "a":
                try finish()
                if let href = href(in: attrs) { capture = .link(href) }
            case "/h3", "/a", "/dt", "dd":
                try finish()
            case "dl":
                try finish()
                sawList = true
                guard parentCounts.count < 64 else { throw Failure.tooLarge }
                if ignoring == nil && pending.lowercased() == "com.apple.readinglist" { ignoring = parentCounts.count }
                parentCounts.append(folders.count)
                if folders.isEmpty {
                    switch pending.lowercased() {
                    case "bookmarksbar": pending = "Favorites"
                    case "bookmarksmenu": pending = ""
                    default: break
                    }
                }
                if !pending.isEmpty { folders.append(pending) }
                pending = ""
            case "/dl":
                try finish()
                guard let parentCount = parentCounts.popLast() else { throw Failure.invalid }
                if folders.count > parentCount { folders.removeLast() }
                if ignoring == parentCounts.count { ignoring = nil }
                pending = ""
            default: break
            }
        }
        guard capture == nil, parentCounts.isEmpty, skip == nil,
              (netscape && (sawList || sawItem)) || (sawList && sawItem && !entries.isEmpty)
        else { throw Failure.invalid }
        return entries
    }

    // Match a real HREF attribute, not data-href or text within a quoted value.
    private static func href(in attributes: Bytes) -> String? {
        var rest = attributes
        while !rest.isEmpty {
            rest = rest.drop(while: { $0 <= 32 })
            let name = rest.prefix { $0 > 32 && $0 != 61 }
            rest = rest.dropFirst(name.count).drop(while: { $0 <= 32 })
            guard rest.first == 61 else { continue } // =
            rest = rest.dropFirst().drop(while: { $0 <= 32 })
            let value: Bytes
            if let quote = rest.first, quote == 34 || quote == 39 {
                rest = rest.dropFirst()
                value = rest.prefix { $0 != quote }
                rest = rest.dropFirst(value.count + 1)
            } else {
                value = rest.prefix { $0 > 32 }
                rest = rest.dropFirst(value.count)
            }
            if name.count == 4 && String(decoding: name, as: UTF8.self).lowercased() == "href" {
                guard value.count <= 16_384 else { return nil }
                return decode(String(decoding: value, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static let entities = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "hellip": "…", "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’",
        "ldquo": "“", "rdquo": "”", "bull": "•", "copy": "©", "reg": "®", "trade": "™"
    ]

    private static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var rest = text[...]
        var output = ""
        while let amp = rest.firstIndex(of: "&") {
            output += rest[..<amp]
            rest = rest[rest.index(after: amp)...]
            guard let end = rest.prefix(16).firstIndex(of: ";") else { output += "&"; continue }
            let name = rest[..<end]
            if let replacement = entities[name.lowercased()] {
                output += replacement
            } else if name.hasPrefix("#") {
                let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
                guard let number = UInt32(name.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
                      number > 0, let scalar = Unicode.Scalar(number) else { output += "&"; continue }
                output.unicodeScalars.append(scalar)
            } else {
                output += "&"
                continue
            }
            rest = rest[rest.index(after: end)...]
        }
        output += rest
        return output
    }
}
