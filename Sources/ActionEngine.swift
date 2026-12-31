import Foundation

/// Capture the selected text once. A refresh or a new copy cannot silently
/// replace the input between selecting a verb and confirming an action.
struct ActionSubject: Identifiable, Sendable {
    let id = UUID()
    let input: ActionInput
    let text: String
    let url: URL?
    var title: String { input.title }

    init(item: SearchItem, text: String? = nil) {
        let action = ActionInput(item)
        self.input = action
        // In particular, never infer input from keywords, private meeting
        // URLs, contact details, local file URLs or a record's deep link.
        self.text = text.flatMap { $0.isEmpty ? nil : $0 } ?? action.text
        self.url = item.source.isLibrary ? Self.webLink(in: text ?? "") : action.link
    }

    init(text: String, title: String? = nil, url: URL? = nil) {
        let proposed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = proposed.isEmpty ? text : proposed
        let firstLine = label.prefix(120).split(whereSeparator: \.isNewline).first
        let heading = firstLine.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let item = SearchItem(id: "clipboard:action", title: heading.isEmpty ? "Clipboard" : heading,
                              detail: "", url: nil, source: .clipboard, icon: "clipboard")
        self.input = ActionInput(item)
        self.text = text
        self.url = Self.webLink(in: text, explicit: url)
    }

    private static func webLink(in text: String, explicit: URL? = nil) -> URL? {
        let candidate = explicit ?? (text.utf8.count <= 16_384 && !text.contains(where: \.isWhitespace)
                                     ? URL(string: text) : nil)
        guard let candidate, candidate.isWebLink, candidate.user == nil, candidate.password == nil
        else { return nil }
        return candidate
    }

    var planNotes: String {
        text == input.text || text == title ? "" : text
    }

    func mailURL() throws -> URL {
        let heading = String(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(180))
        return try ActionLink.make(base: "mailto:", fields: [("subject", heading), ("body", text)])
    }

    func shortcutURL(named name: String) throws -> URL {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ActionRecipe.validLabel(target, maxBytes: 256) else { throw ActionFailure.shortcutName }
        return try ActionLink.make(base: "shortcuts://run-shortcut",
                                   fields: [("name", target), ("input", "text"), ("text", text)])
    }
}

enum ActionFailure: LocalizedError, Equatable {
    case oversizeLink, shortcutName, templateTooLarge, missingLink, summaryTooLarge
    case fileType, fileSize, fileChanged, fileAccess, emptyText

    var errorDescription: String? {
        switch self {
        case .oversizeLink: "Too much text for an app link. Copy the text and paste it in the other app."
        case .shortcutName: "Enter the exact name of a shortcut on this device."
        case .templateTooLarge: "The formatted text is larger than 1 MB. Use a shorter template or selection."
        case .missingLink: "This selection has no shareable web link."
        case .summaryTooLarge: "Select less than 256 KB of text for a local summary."
        case .fileType: "Choose an existing UTF-8 text (.txt, .text, .log) or Markdown (.md, .markdown) file."
        case .fileSize: "The resulting file must fit in 8 MB."
        case .fileChanged: "The file changed. Check it and choose the file again."
        case .fileAccess: "Couldn’t append to the file. Check its contents, availability and write access before retrying."
        case .emptyText: "Choose a selection with text."
        }
    }
}

private enum ActionLink {
    /// Percent-encode the fields, including plus, ampersand, query/fragment
    /// markers and percent itself. An item can never insert another field.
    static func make(base: String, fields: [(String, String)]) throws -> URL {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let parts = try fields.map { key, value in
            guard value.utf8.count <= 16_384, let safe = value.addingPercentEncoding(withAllowedCharacters: allowed)
            else { throw ActionFailure.oversizeLink }
            return key + "=" + safe
        }
        let raw = base + "?" + parts.joined(separator: "&")
        guard raw.utf8.count <= 16_384, let result = URL(string: raw) else { throw ActionFailure.oversizeLink }
        return result
    }
}

enum ActionVerb: String, CaseIterable, Sendable {
    case copy, summarize, translate, email, event, reminder, append, shortcut
    case upper, lower, titleCase, compact, unique, sort, customize

    var info: (title: String, symbol: String, terms: String) {
        switch self {
        case .copy: ("Copy plain text", "doc.on.doc", "paste clipboard")
        case .summarize: ("Summarize", "text.alignleft", "summary extract sentences shorten condense summarise")
        case .translate: ("Translate", "character.bubble", "language translation")
        case .email: ("Draft email", "envelope", "compose send mail")
        case .event: ("Schedule event", "calendar.badge.plus", "appointment meeting calendar")
        case .reminder: ("Create reminder", "checklist", "remind task todo")
        case .append: ("Append to file", "doc.badge.plus", "save write log text markdown")
        case .shortcut: ("Run shortcut", "square.on.square", "shortcuts automation workflow")
        case .upper: ("Uppercase", "textformat.size.larger", "transform capitals all caps")
        case .lower: ("Lowercase", "textformat.size.smaller", "transform lowercase")
        case .titleCase: ("Title case", "textformat", "transform capitalize")
        case .compact: ("Collapse whitespace", "arrow.right.and.line.vertical.and.arrow.left", "transform trim clean spaces single line")
        case .unique: ("Remove duplicate lines", "line.3.horizontal.decrease", "transform unique deduplicate")
        case .sort: ("Sort lines", "arrow.up.arrow.down", "transform alphabetize order")
        case .customize: ("Manage actions", "slider.horizontal.3", "new create edit delete template custom shortcut")
        }
    }

    func transform(_ text: String) throws -> String {
        switch self {
        case .upper: return text.uppercased()
        case .lower: return text.lowercased()
        case .titleCase: return text.capitalized
        case .compact: return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        case .summarize: return try ActionSummary.extract(text)
        case .unique, .sort:
            let newline = text.first(where: \.isNewline).map(String.init) ?? "\n"
            let hasEnd = text.last?.isNewline == true
            var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if hasEnd { lines.removeLast() }
            if self == .sort {
                lines.sort()
            } else {
                var seen = Set<Substring>()
                lines = lines.filter { seen.insert($0).inserted }
            }
            return lines.joined(separator: newline) + (hasEnd ? newline : "")
        default: return text
        }
    }
}

struct ActionRecipe: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case template, shortcut }
    var id = UUID()
    var name = ""
    var kind = Kind.template
    var pattern = "{text}"

    static func validLabel(_ value: String, maxBytes: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maxBytes &&
        value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    var valid: Bool {
        guard Self.validLabel(name, maxBytes: 80) else { return false }
        switch kind {
        case .template: return !pattern.isEmpty && pattern.utf8.count <= 4096
        case .shortcut: return Self.validLabel(pattern, maxBytes: 256)
        }
    }

    static func decode(_ data: Data) -> [Self] {
        guard data.count <= 1_000_000, let values = try? JSONDecoder().decode([Self].self, from: data),
              values.count <= 64, Set(values.map(\.id)).count == values.count,
              values.allSatisfy(\.valid) else { return [] }
        return values
    }

    /// Walk the template only once. Braces in a clip remain literal, and a
    /// repeated field cannot allocate an unbounded result.
    func render(_ subject: ActionSubject) throws -> String {
        var result = ""
        var remaining = pattern[...]
        var bytes = 0
        while !remaining.isEmpty {
            let next: String
            if remaining.hasPrefix("{text}") {
                next = subject.text
                remaining.removeFirst(6)
            } else if remaining.hasPrefix("{title}") {
                next = subject.title
                remaining.removeFirst(7)
            } else if remaining.hasPrefix("{url}") {
                guard let url = subject.url else { throw ActionFailure.missingLink }
                next = url.absoluteString
                remaining.removeFirst(5)
            } else {
                next = String(remaining.removeFirst())
            }
            bytes += next.utf8.count
            guard bytes <= 1_000_000 else { throw ActionFailure.templateTooLarge }
            result += next
        }
        return result
    }
}

enum ActionChoice: Identifiable, Equatable, Sendable {
    case builtIn(ActionVerb)
    case recipe(ActionRecipe)
    case timed(PlanningKind, Date)

    var id: String {
        switch self {
        case .builtIn(let verb): verb.rawValue
        case .recipe(let saved): saved.id.uuidString
        case .timed(let kind, _): kind.rawValue
        }
    }

    var info: (title: String, symbol: String, terms: String) {
        switch self {
        case .builtIn(let verb): verb.info
        case .recipe(let saved):
            saved.kind == .shortcut ? (saved.name, "square.on.square", "custom shortcut " + saved.pattern)
                                    : (saved.name, "text.badge.plus", "custom template")
        case .timed(let kind, let date):
            (kind.title + " · " + date.formatted(date: .abbreviated, time: .shortened), kind.symbol, "")
        }
    }

    static func results(_ query: String, recipes: [ActionRecipe], now: Date = .now, calendar: Calendar = .current) -> [Self] {
        let choices = recipes.map(Self.recipe) + ActionVerb.allCases.map(Self.builtIn)
        let request = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if request.isEmpty { return choices }
        guard request.utf8.count <= 512 else { return [] }
        let terms = request.split(whereSeparator: \.isWhitespace)
        // Reuse the launcher's strict date parser. Show the resolved time and
        // pass that exact value to the editable draft, even across midnight.
        if terms.count >= 3, let first = terms.first {
            let kind: PlanningKind?
            switch first {
            case "remind", "reminder", "task": kind = .reminder
            case "event", "schedule", "meeting": kind = .event
            default: kind = nil
            }
            let skip = (first == "remind" && terms[1] == "me") || (first == "schedule" && terms[1] == "event")
            if let kind, let start = PlanTime.parse(terms.dropFirst(skip ? 2 : 1).joined(separator: " "),
                                                   now: now, calendar: calendar) {
                return [.timed(kind, start)]
            }
        }
        return choices.compactMap { choice -> (Self, Int)? in
            let info = choice.info
            let title = info.title.lowercased()
            let haystack = title + " " + info.terms.lowercased()
            guard terms.allSatisfy({ haystack.contains($0) }) else { return nil }
            let rank = title == request ? 0 : title.hasPrefix(request) ? 1 :
                title.split(whereSeparator: \.isWhitespace).contains { $0.hasPrefix(request) } ? 2 : 3
            return (choice, rank)
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

private enum ActionSummary {
    /// Extractive, deterministic and offline. Keep the opening context, then
    /// pick sentences with recurring topics and return them in source order.
    static func extract(_ text: String) throws -> String {
        guard text.utf8.count < 256_000 else { throw ActionFailure.summaryTooLarge }
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        var seen = Set<String>()
        var start = input.startIndex
        for index in input.indices {
            let ch = input[index]
            let next = input.index(after: index)
            if next == input.endIndex || ch.isNewline || "。！？".contains(ch) ||
                (".!?".contains(ch) && input[next].isWhitespace) {
                let part = input[start..<next].trimmingCharacters(in: .whitespacesAndNewlines)
                if !part.isEmpty, seen.insert(part).inserted { parts.append(part) }
                start = next
            }
        }
        if parts.count < 3 { return parts.joined(separator: " ") }
        let words: [Set<Substring>] = parts.map { sentence in
            Set(sentence.lowercased().split { !$0.isLetter && !$0.isNumber }
                .filter { $0.count > 3 || $0.contains(where: \.isNumber) })
        }
        var frequency: [Substring: Int] = [:]
        for bag in words { for word in bag { frequency[word, default: 0] += 1 } }
        let scores: [Int] = words.map { bag in
            bag.reduce(0) { $0 + min(8, (frequency[$1] ?? 1) - 1) }
        }
        let best = parts.indices.dropFirst().sorted {
            scores[$0] == scores[$1] ? $0 < $1 : scores[$0] > scores[$1]
        }.prefix(parts.count < 7 ? 1 : 2)
        return ([0] + best.sorted()).map { parts[$0] }.joined(separator: " ")
    }
}

/// Keep all existing bytes, including UTF-8 BOM and line endings. A malformed
/// file never gets decoded with replacement characters and rewritten.
enum ActionTextFile {
    static let limit = 8_000_000
    static let extensions = ["txt", "text", "log", "md", "markdown"]

    static func appending(_ text: String, to original: Data) throws -> Data {
        guard !text.isEmpty, !text.utf8.contains(0) else { throw ActionFailure.emptyText }
        guard original.count <= limit, text.utf8.count <= limit - original.count else { throw ActionFailure.fileSize }
        guard !original.contains(0), let body = String(data: original, encoding: .utf8) else { throw ActionFailure.fileType }
        let separator = body.first(where: \.isNewline).map(String.init) ?? "\n"
        var updated = original
        if !body.isEmpty, body != "\u{FEFF}", body.last?.isNewline != true {
            updated.append(contentsOf: separator.utf8)
        }
        updated.append(contentsOf: text.utf8)
        if text.last?.isNewline != true { updated.append(contentsOf: separator.utf8) }
        guard updated.count <= limit else { throw ActionFailure.fileSize }
        return updated
    }

    #if os(macOS) || os(iOS)
    static func append(_ text: String, to url: URL) throws {
        guard url.isFileURL, extensions.contains(url.pathExtension.lowercased()) else { throw ActionFailure.fileType }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var outcome: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { target in
            outcome = Result {
                guard target.isFileURL, target.standardizedFileURL == url.standardizedFileURL,
                      NSFileVersion.unresolvedConflictVersionsOfItem(at: target)?.isEmpty != false
                else { throw ActionFailure.fileChanged }
                try appendCoordinated(text, to: target)
            }
        }
        guard coordinationError == nil, let outcome else { throw ActionFailure.fileAccess }
        try outcome.get()
    }

    /// Called only inside the coordinated write. Keep reads bounded even if
    /// another process grows the file after we check its size.
    static func appendCoordinated(_ text: String, to target: URL) throws {
        func read() throws -> Data {
            let handle = try FileHandle(forReadingFrom: target)
            defer { try? handle.close() }
            return try handle.read(upToCount: limit + 1) ?? Data()
        }
        // A picker URL can cache the previous size across atomic replacements.
        let file = try FileManager.default.attributesOfItem(atPath: target.path)
        guard file[.type] as? FileAttributeType == .typeRegular else { throw ActionFailure.fileType }
        guard let size = file[.size] as? Int, size <= limit else { throw ActionFailure.fileSize }
        let original = try read()
        guard original.count == size else { throw ActionFailure.fileChanged }
        let updated = try appending(text, to: original)
        guard try read() == original else { throw ActionFailure.fileChanged }
        try updated.write(to: target, options: .atomic)
    }
    #endif
}
